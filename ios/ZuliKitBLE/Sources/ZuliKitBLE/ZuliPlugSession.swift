import CoreBluetooth
import Foundation
import ZuliKit

/// A connected Zuli Smartplug session: connect, exchange commands on the
/// command pipe, read state, control schedules/clock.
///
/// Mirrors the Go `zuli.Device` semantics: serialized command worker
/// (one command in flight — enforced by the actor), write-then-poll-read
/// exchange (25 ms poll / 2 s deadline), and operation-level timeouts.
public actor ZuliPlugSession {
    public enum State: String, Sendable {
        case idle, connecting, connected, disconnected
    }

    public private(set) var state: State = .idle
    /// Advertisement captured at connect time, if the scan decoded one.
    public private(set) var lastAdvertisement: AdvertData?

    private let central = BLECentral()
    private var peripheralID: UUID?

    /// Command-pipe serialization. Actors are reentrant across awaits, so a
    /// mutex keeps one command in flight (mirrors the Go device's worker
    /// channel). Each command is bounded by its 2 s poll deadline plus the
    /// 5 s per-read timeout, so no separate operation timeout is needed.
    private var commandLocked = false
    private var commandWaiters: [CheckedContinuation<Void, Error>] = []

    public init() {
        central.onDisconnect = { [weak self] pid in
            Task { await self?.handleDisconnect(pid) }
        }
    }

    // MARK: Connect / disconnect

    /// Scans for a plug and connects, retrying the whole dial+discover step
    /// up to `retries` times (mirrors Go `zuli.Connect`).
    ///
    /// When `peripheralID` is given (from a scan snapshot), the peripheral
    /// is re-fetched by identifier and connected directly — no rescanning,
    /// and guaranteed to be the plug the user tapped. Scanning is only used
    /// as a fallback when the identifier can't be resolved.
    ///
    /// `onPhase` reports the current stage (scanning / connecting /
    /// discovering services) so callers can show progress or diagnose a
    /// stall; it is invoked synchronously from this actor.
    public func connect(peripheralID: UUID? = nil,
                        onPhase: (@Sendable (String) -> Void)? = nil,
                        scanTimeout: TimeInterval = 10,
                        connectTimeout: TimeInterval = 15,
                        retries: Int = 3,
                        retryDelay: TimeInterval = 0.3) async throws {
        guard state != .connected else { return }
        state = .connecting
        central.start()
        do {
            onPhase?("Waiting for Bluetooth…")
            try await central.waitForPoweredOn()
        } catch {
            state = .idle
            throw error
        }

        var lastError: Error?
        for attempt in 1...max(1, retries) {
            // The peripheral this attempt dialed, so a failure can tear down
            // a half-open link (connected, but discovery failed) before the
            // next attempt — otherwise the retry would "connect" to a link
            // CoreBluetooth already considers up.
            var attempted: UUID?
            do {
                let suffix = attempt > 1 ? " (attempt \(attempt) of \(retries))" : ""
                let pid: UUID
                if let target = peripheralID, central.retrieve(target) {
                    pid = target
                } else {
                    onPhase?("Scanning for the plug…" + suffix)
                    let scanned = try await central.discoverOne(name: zuliAdvertisedName, timeout: scanTimeout)
                    lastAdvertisement = scanned.advert
                    pid = scanned.peripheralID
                }
                attempted = pid
                onPhase?("Connecting…" + suffix)
                try await central.connect(pid, timeout: connectTimeout)
                onPhase?("Discovering services…" + suffix)
                try await central.discoverProfile(pid)
                guard central.characteristicKeys(pid).contains(ZuliCharKeys.commandPipe) else {
                    throw ZuliBLEError.commandPipeMissing
                }
                _ = central.consumeDisconnect(pid) // a drop from a previous attempt
                self.peripheralID = pid
                state = .connected
                return
            } catch {
                lastError = error
                if let attempted { central.cancelConnection(attempted) }
                self.peripheralID = nil
                if error as? ZuliBLEError == .bluetoothUnauthorized { break }
                if attempt < retries {
                    try? await Task.sleep(for: .seconds(retryDelay))
                }
            }
        }
        state = .idle
        throw lastError ?? ZuliBLEError.connectionFailed("unknown error")
    }

    /// Closes the BLE connection.
    public func disconnect() {
        guard let pid = peripheralID else {
            state = .idle
            return
        }
        peripheralID = nil
        state = .disconnected
        central.stopScan()
        central.cancelConnection(pid)
    }

    private func handleDisconnect(_ pid: UUID) {
        guard peripheralID == pid else { return }
        peripheralID = nil
        state = .disconnected
    }

    // MARK: Command exchange

    /// Exchanges one request/response pair on the command pipe:
    /// write `[opcode, payload…]`, then poll-read until the response is
    /// populated (≥2 bytes) or the 2 s deadline passes. Commands are
    /// serialized: only one is in flight at a time.
    public func command(_ req: Data) async throws -> Data {
        guard state == .connected, let pid = peripheralID else {
            throw ZuliBLEError.notConnected
        }
        // Surface an unexpected drop immediately.
        if central.consumeDisconnect(pid) {
            peripheralID = nil
            state = .disconnected
            throw ZuliBLEError.notConnected
        }
        try await lockCommand()
        defer { unlockCommand() }
        return try await sendCommand(pid, req)
    }

    private func lockCommand() async throws {
        if commandLocked {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                commandWaiters.append(cont)
            }
        }
        commandLocked = true
    }

    private func unlockCommand() {
        if !commandWaiters.isEmpty {
            commandWaiters.removeFirst().resume()
        } else {
            commandLocked = false
        }
    }

    private func sendCommand(_ pid: UUID, _ req: Data) async throws -> Data {
        try await central.write(pid, characteristicKey: ZuliCharKeys.commandPipe, value: req)
        // The plug processes the command asynchronously and fills the pipe
        // value afterwards, so poll briefly until the response is populated.
        let deadline = ContinuousClock().now + .seconds(2)
        while true {
            let resp = try await central.read(pid, characteristicKey: ZuliCharKeys.commandPipe)
            if resp.count >= 2 || ContinuousClock().now >= deadline {
                return resp
            }
            try await Task.sleep(for: .milliseconds(25))
        }
    }

    private func check(_ resp: Data, _ op: String) throws {
        try checkStatus(resp, op)
    }

    /// Live signal strength of the link in dBm (not a plug command, so it
    /// doesn't take the command lock).
    public func signalStrength() async throws -> Int {
        guard state == .connected, let pid = peripheralID else { throw ZuliBLEError.notConnected }
        return try await central.readRSSI(pid)
    }

    // MARK: Device operations (mirror zuli.Device)

    /// Device serial number (plain GATT read on ffffff09), e.g.
    /// "ZSP10100A15102640272". Used to key stored desired state.
    public func serial() async throws -> String {
        guard state == .connected, let pid = peripheralID else { throw ZuliBLEError.notConnected }
        let raw = try await central.read(pid, characteristicKey: ZuliCharKeys.serial)
        guard let s = String(data: raw, encoding: .utf8) else {
            throw ZuliError.invalidResponse("serial not UTF-8")
        }
        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Firmware version string, formatted like zcs.py:
    /// firmware.major.minor…, plus hardware/other for 7-byte payloads.
    public func version() async throws -> String {
        let resp = try await command(versionPacket())
        try check(resp, "version read")
        guard resp.count >= 3 else {
            throw ZuliError.invalidResponse("version payload missing: \(resp.hex)")
        }
        return versionString(Array(resp.suffix(from: resp.startIndex + 2)))
    }

    public func mode() async throws -> ZuliMode {
        let resp = try await command(modeGetPacket())
        return try parseMode(resp)
    }

    public func setMode(_ mode: ZuliMode) async throws {
        let resp = try await command(modeSetPacket(mode))
        try check(resp, "set mode")
    }

    /// Turns the plug on at a brightness (0…100).
    public func on(brightness: Int) async throws {
        let resp = try await command(onPacket(brightness: brightness))
        try check(resp, "on")
    }

    public func off() async throws {
        let resp = try await command(offPacket())
        try check(resp, "off")
    }

    /// Current on/off + brightness via cmd 0x14.
    public func read() async throws -> PlugReading {
        let resp = try await command(readPacket())
        try check(resp, "read")
        return try parseReadResponse(resp)
    }

    /// Power-meter snapshot.
    public func power() async throws -> PowerReading {
        let resp = try await command(Data([ZuliOpcode.powerRead]))
        return try parsePower(resp)
    }

    // MARK: Schedules

    public func scheduleInfo() async throws -> ScheduleInfo {
        let resp = try await command(scheduleInfoPacket())
        return try parseScheduleInfo(resp)
    }

    /// All schedules stored on the device. Indices are 1-based; the device
    /// returns INVALID_PARAM past the last record.
    public func schedules() async throws -> [ScheduleRecord] {
        let info = try await scheduleInfo()
        guard info.count > 0 else { return [] }
        var out: [ScheduleRecord] = []
        out.reserveCapacity(Int(info.count))
        for i: UInt8 in 1...info.count {
            let resp = try await command(scheduleGetPacket(index: i))
            let st = try parseStatus(resp)
            guard st == .success else {
                throw ZuliError.status("schedule get \(i)", st)
            }
            guard resp.count >= 12 else {
                throw ZuliError.invalidResponse("schedule get \(i): short response: \(resp.hex)")
            }
            out.append(try ScheduleRecord(record: resp.suffix(from: resp.startIndex + 2)))
        }
        return out
    }

    public func addSchedule(_ r: ScheduleRecord) async throws {
        let resp = try await command(scheduleAddPacket(r))
        try check(resp, "schedule add")
    }

    /// Deletes the schedule matching `r`'s content. Throws
    /// `ZuliError.status(.notFound, …)` when no record matches.
    public func removeSchedule(_ r: ScheduleRecord) async throws {
        let resp = try await command(scheduleRemovePacket(r))
        try check(resp, "schedule remove")
    }

    public func removeAllSchedules() async throws {
        let resp = try await command(scheduleRemoveAllPacket())
        try check(resp, "schedule remove all")
    }

    // MARK: Clock & attributes

    /// Device clock. The plug has no timezone; it keeps whatever it was last
    /// set to (or the factory default 2015-06-22 when unset).
    public func clock() async throws -> ClockTime {
        let resp = try await command(clockGetPacket())
        try check(resp, "clock get")
        return try ClockTime(payload: resp.suffix(from: resp.startIndex + 2))
    }

    public func setClock(_ c: ClockTime) async throws {
        let resp = try await command(clockSetPacket(c))
        try check(resp, "clock set")
    }

    /// 7-byte attribute payload (cmd 0x16).
    public func attributes() async throws -> Data {
        let resp = try await command(attrGetPacket())
        try check(resp, "attribute get")
        guard resp.count >= 9 else {
            throw ZuliError.invalidResponse("attribute payload too short: \(resp.hex)")
        }
        return Data(resp.suffix(7))
    }

    /// "Set" brightness (attribute payload byte 0 — the value a plain ON uses).
    public func configuredBrightness() async throws -> Int {
        let attrs = try await attributes()
        return Int(attrs[attrs.startIndex])
    }

    /// Sets the configured brightness, preserving the constant tail bytes the
    /// firmware requires.
    public func setConfiguredBrightness(_ brightness: Int) async throws {
        guard (0...100).contains(brightness) else {
            throw ZuliError.invalidResponse("brightness \(brightness) out of range")
        }
        var attrs = try await attributes()
        attrs[attrs.startIndex] = UInt8(brightness)
        let resp = try await command(attrSetPacket(payload: attrs))
        try check(resp, "attribute set")
    }

    // MARK: State notifications

    /// Subscribes to the state characteristic and returns a stream of its
    /// notification values. The Go client never uses notifications and the
    /// observed firmware doesn't offer them (this throws), so the app polls.
    public func subscribeStateNotifications() async throws -> AsyncStream<Data> {
        guard state == .connected, let pid = peripheralID else { throw ZuliBLEError.notConnected }
        // Observed firmware declares only read/write on the state
        // characteristic; don't send a subscribe it would reject.
        guard central.supportsNotify(pid, characteristicKey: ZuliCharKeys.state) else {
            throw ZuliBLEError.characteristicNotFound(ZuliCharKeys.state)
        }
        central.setNotify(pid, characteristicKey: ZuliCharKeys.state, enable: true)
        return central.notificationStream(pid, characteristicKey: ZuliCharKeys.state)
    }
}