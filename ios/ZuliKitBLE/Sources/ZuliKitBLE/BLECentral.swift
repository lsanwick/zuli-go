import CoreBluetooth
import Foundation
import ZuliKit

/// Result of one successful scan hit: the peripheral plus whatever we could
/// decode from its advertisement.
struct ScannedAdvertisement: Sendable {
    var peripheralID: UUID
    var advert: AdvertData?
}

/// Characteristic lookup keys (lowercased canonical UUID strings).
/// `CBUUID` is not Sendable, so everything crossing the actor boundary uses
/// these string keys instead.
enum ZuliCharKeys {
    static let commandPipe = ZuliUUID.commandPipe.lowercased()
    static let state = ZuliUUID.state.lowercased()
    static let serial = ZuliUUID.serial.lowercased()
}

/// One in-flight operation: its continuation plus a token that identifies
/// this particular operation. Timeout timers carry the token, so a timer
/// left over from an *earlier* operation of the same kind can never fail a
/// later one (it finds a different token in the slot and does nothing).
private struct Pending<T> {
    let token: UInt64
    let cont: CheckedContinuation<T, Error>
}

/// Async/await wrapper around a single `CBCentralManager`.
///
/// CoreBluetooth delivers callbacks on the manager's queue; this class
/// converts them into resumptions of checked continuations. Operations are
/// serialized upstream (one BLE connection, one command in flight), so one
/// pending continuation per operation kind is enough.
///
/// Every continuation is resumed exactly once: whoever *takes* it out of its
/// slot first (the CB callback, a token-matched timeout, or a connection
/// failure) resumes it.
///
/// All CB object references (`CBPeripheral`, `CBCharacteristic`, …) stay
/// inside this class, keyed by `UUID`/`String`, so nothing non-Sendable
/// crosses an isolation boundary.
final class BLECentral: NSObject, CBCentralManagerDelegate, CBPeripheralDelegate, @unchecked Sendable {
    // MARK: Locked state

    private let lock = NSLock()
    private var manager: CBCentralManager?
    private var peripherals: [UUID: CBPeripheral] = [:]
    /// pid → characteristic key → characteristic.
    private var characteristics: [UUID: [String: CBCharacteristic]] = [:]
    private var disconnectTimes: [UUID: Date] = [:]
    private var scanNameFilter: String?
    private var notificationStreams: [String: AsyncStream<Data>.Continuation] = [:]
    private var nextToken: UInt64 = 0

    // Profile discovery bookkeeping.
    private var activeProfilePID: UUID?
    private var profileAttempts = 0
    /// Services whose characteristics are still being discovered.
    private var pendingServiceDiscoveries = 0

    // One continuation slot per operation kind.
    private var readyOp: Pending<Void>?
    private var scanOp: Pending<ScannedAdvertisement>?
    private var connectOp: Pending<Void>?
    private var profileOp: Pending<Void>?
    private var writeOp: Pending<Void>?
    private var readOp: Pending<Data>?
    private var rssiOp: Pending<Int>?

    /// Notified (on the CB queue) when a connection we hold drops, for any
    /// reason. The session uses this to notice unexpected disconnects.
    var onDisconnect: (@Sendable (UUID) -> Void)?

    /// NSLock is `noasync`, so all locking goes through this synchronous
    /// helper.
    private func withLock<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }

    // MARK: Continuation slots

    /// Stores `cont` in `slot` and returns its token. A stale occupant (which
    /// upstream serialization should make impossible) is failed rather than
    /// leaked.
    private func install<T>(_ slot: ReferenceWritableKeyPath<BLECentral, Pending<T>?>,
                            _ cont: CheckedContinuation<T, Error>) -> UInt64 {
        let (token, stale): (UInt64, CheckedContinuation<T, Error>?) = withLock {
            nextToken &+= 1
            let stale = self[keyPath: slot]?.cont
            self[keyPath: slot] = Pending(token: nextToken, cont: cont)
            return (nextToken, stale)
        }
        stale?.resume(throwing: ZuliBLEError.operationTimeout)
        return token
    }

    /// Removes and returns the continuation in `slot`; with `token`, only if
    /// it still belongs to that operation.
    private func take<T>(_ slot: ReferenceWritableKeyPath<BLECentral, Pending<T>?>,
                         token: UInt64? = nil) -> CheckedContinuation<T, Error>? {
        withLock { takeLocked(slot, token: token) }
    }

    private func takeLocked<T>(_ slot: ReferenceWritableKeyPath<BLECentral, Pending<T>?>,
                               token: UInt64? = nil) -> CheckedContinuation<T, Error>? {
        guard let p = self[keyPath: slot], token == nil || p.token == token else { return nil }
        self[keyPath: slot] = nil
        return p.cont
    }

    /// Fails the operation identified by `token` after `seconds`, unless it
    /// finished first. `onFire` runs only when the timeout actually fired.
    private func armTimeout<T>(_ slot: ReferenceWritableKeyPath<BLECentral, Pending<T>?>,
                               token: UInt64, seconds: TimeInterval,
                               onFire: (@Sendable () -> Void)? = nil) {
        let ns = UInt64(max(0, seconds) * 1_000_000_000)
        // Key paths aren't Sendable; this one is only used under `lock`.
        nonisolated(unsafe) let slot = slot
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: ns)
            guard let self, let cont = self.take(slot, token: token) else { return }
            onFire?()
            cont.resume(throwing: ZuliBLEError.operationTimeout)
        }
    }

    // MARK: Lifecycle

    /// Creates the central manager if needed. The Bluetooth permission prompt
    /// (if required) fires when the manager initializes.
    func start() {
        withLock {
            if manager == nil {
                manager = CBCentralManager(delegate: self, queue: DispatchQueue(label: "dev.zuli.blecentral"))
            }
        }
    }

    private func currentManagerState() -> CBManagerState {
        withLock { manager?.state ?? .unknown }
    }

    /// Waits until the adapter is powered on; throws for fatal states.
    func waitForPoweredOn(timeout: TimeInterval = 10) async throws {
        if let fatal = fatalStateError(currentManagerState()) { throw fatal }
        // `.unknown`/`.resetting` are transient; anything else is final for
        // the purpose of this wait.
        while currentManagerState() != .poweredOn {
            let state = currentManagerState()
            if let fatal = fatalStateError(state) { throw fatal }
            if state == .poweredOff {
                throw ZuliBLEError.bluetoothUnavailable("Bluetooth is turned off")
            }
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                let token = self.install(\.readyOp, cont)
                // The state may have changed between the check and install.
                if self.currentManagerState() != state, let c = self.take(\.readyOp, token: token) {
                    c.resume()
                    return
                }
                self.armTimeout(\.readyOp, token: token, seconds: timeout)
            }
        }
    }

    private func fatalStateError(_ state: CBManagerState) -> ZuliBLEError? {
        switch state {
        case .unsupported:
            return .bluetoothUnavailable("CoreBluetooth is not supported on this device")
        case .unauthorized:
            return .bluetoothUnauthorized
        default:
            return nil
        }
    }

    // MARK: Scan

    /// Scans until one peripheral advertising `name` (exact match on the
    /// advertised local name) is found; stops scanning on the hit.
    func discoverOne(name: String?, timeout: TimeInterval) async throws -> ScannedAdvertisement {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<ScannedAdvertisement, Error>) in
            let token = self.install(\.scanOp, cont)
            self.withLock {
                self.scanNameFilter = name
                self.manager?.scanForPeripherals(withServices: nil, options: [
                    CBCentralManagerScanOptionAllowDuplicatesKey: true,
                ])
            }
            // Don't leave the radio scanning after a timeout.
            self.armTimeout(\.scanOp, token: token, seconds: timeout) { [weak self] in
                self?.stopScan()
            }
        }
    }

    func stopScan() {
        withLock { manager?.stopScan() }
    }

    /// Re-fetches a previously seen peripheral by identifier. Identifiers
    /// are stable per physical peripheral within one app, so a `UUID` from
    /// a scan snapshot can be resolved on a fresh central without scanning.
    /// Returns false when the identifier is unknown to the stack (yet).
    func retrieve(_ pid: UUID) -> Bool {
        withLock {
            guard let manager else { return false }
            if let p = manager.retrievePeripherals(withIdentifiers: [pid]).first {
                p.delegate = self
                peripherals[pid] = p
                return true
            }
            return false
        }
    }

    // MARK: Connect / profile

    func connect(_ pid: UUID, timeout: TimeInterval) async throws {
        guard let peripheral = withLock({ peripherals[pid] }) else {
            throw ZuliBLEError.peripheralNotFound
        }
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            let token = self.install(\.connectOp, cont)
            self.withLock {
                // Drop any notion of an earlier drop; this is a new link.
                self.disconnectTimes[pid] = nil
                self.manager?.connect(peripheral, options: nil)
            }
            // CoreBluetooth never times out a connect on its own: cancel the
            // pending attempt so the next one starts clean.
            self.armTimeout(\.connectOp, token: token, seconds: timeout) { [weak self] in
                self?.cancelConnection(pid)
            }
        }
    }

    func cancelConnection(_ pid: UUID) {
        withLock {
            if let peripheral = peripherals[pid] {
                manager?.cancelPeripheralConnection(peripheral)
            }
        }
    }

    /// Discovers every service and every characteristic of `pid`, like the
    /// Go client's `DiscoverProfile(true)` + per-service
    /// `DiscoverCharacteristics(nil, …)`. Characteristics are matched by
    /// UUID client-side, so the actual service UUID doesn't matter.
    ///
    /// Discovery right after connect is intermittently flaky (no services
    /// returned), so an empty result is retried a couple of times.
    func discoverProfile(_ pid: UUID, timeout: TimeInterval = 10) async throws {
        guard let peripheral = withLock({ peripherals[pid] }) else {
            throw ZuliBLEError.notConnected
        }
        do {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                let token = self.install(\.profileOp, cont)
                self.withLock {
                    self.activeProfilePID = pid
                    self.profileAttempts = 0
                    self.pendingServiceDiscoveries = 0
                    // CBCharacteristic objects from an earlier link are dead.
                    self.characteristics[pid] = [:]
                }
                peripheral.discoverServices(nil)
                self.armTimeout(\.profileOp, token: token, seconds: timeout)
            }
            withLock { activeProfilePID = nil }
        } catch {
            withLock { activeProfilePID = nil }
            throw error
        }
    }

    /// Keys of the characteristics discovered on `pid`.
    func characteristicKeys(_ pid: UUID) -> [String] {
        withLock { characteristics[pid].map { Array($0.keys) } ?? [] }
    }

    /// Whether the characteristic supports notifications/indications.
    func supportsNotify(_ pid: UUID, characteristicKey: String) -> Bool {
        withLock {
            guard let c = characteristics[pid]?[characteristicKey] else { return false }
            return c.properties.contains(.notify) || c.properties.contains(.indicate)
        }
    }

    /// Whether the plug dropped a connection for `pid` since the last check.
    func consumeDisconnect(_ pid: UUID) -> Bool {
        withLock { disconnectTimes.removeValue(forKey: pid) != nil }
    }

    // MARK: GATT I/O

    /// Writes a value and waits for the write response.
    ///
    /// The Zuli characteristics only declare `write` + `read` (no
    /// write-without-response). CoreBluetooth silently *drops* a
    /// `.withoutResponse` write to such a characteristic, so we always use
    /// `.withResponse` when it is supported — which is also what the Go
    /// client does (`WriteCharacteristic(c, b, noRsp=false)`).
    func write(_ pid: UUID, characteristicKey: String, value: Data, timeout: TimeInterval = 5) async throws {
        let (peripheral, characteristic) = withLock {
            (peripherals[pid], characteristics[pid]?[characteristicKey])
        }
        guard let peripheral, let characteristic else {
            throw ZuliBLEError.characteristicNotFound(characteristicKey)
        }
        guard peripheral.state == .connected else { throw ZuliBLEError.notConnected }
        let props = characteristic.properties
        if !props.contains(.write), props.contains(.writeWithoutResponse) {
            peripheral.writeValue(value, for: characteristic, type: .withoutResponse)
            return
        }
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            let token = self.install(\.writeOp, cont)
            peripheral.writeValue(value, for: characteristic, type: .withResponse)
            self.armTimeout(\.writeOp, token: token, seconds: timeout)
        }
    }

    /// Reads a characteristic value.
    func read(_ pid: UUID, characteristicKey: String, timeout: TimeInterval = 5) async throws -> Data {
        let (peripheral, characteristic) = withLock {
            (peripherals[pid], characteristics[pid]?[characteristicKey])
        }
        guard let peripheral, let characteristic else {
            throw ZuliBLEError.characteristicNotFound(characteristicKey)
        }
        guard peripheral.state == .connected else { throw ZuliBLEError.notConnected }
        return try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Data, Error>) in
            let token = self.install(\.readOp, cont)
            peripheral.readValue(for: characteristic)
            self.armTimeout(\.readOp, token: token, seconds: timeout)
        }
    }

    /// Reads the live signal strength (dBm) of a connected peripheral.
    func readRSSI(_ pid: UUID, timeout: TimeInterval = 3) async throws -> Int {
        guard let peripheral = withLock({ peripherals[pid] }), peripheral.state == .connected else {
            throw ZuliBLEError.notConnected
        }
        return try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Int, Error>) in
            let token = self.install(\.rssiOp, cont)
            peripheral.readRSSI()
            self.armTimeout(\.rssiOp, token: token, seconds: timeout)
        }
    }

    /// Subscribes (or unsubscribes) to notifications on a characteristic.
    /// Fire-and-forget: CoreBluetooth's permission callback is not awaited.
    func setNotify(_ pid: UUID, characteristicKey: String, enable: Bool) {
        withLock {
            guard let characteristic = characteristics[pid]?[characteristicKey],
                  let peripheral = peripherals[pid] else { return }
            peripheral.setNotifyValue(enable, for: characteristic)
        }
    }

    /// Stream of notification values for a characteristic. Values that arrive
    /// while a read is pending go to the read instead.
    func notificationStream(_ pid: UUID, characteristicKey: String) -> AsyncStream<Data> {
        let key = "\(pid)|\(characteristicKey)"
        return AsyncStream { continuation in
            self.withLock {
                self.notificationStreams[key]?.finish()
                self.notificationStreams[key] = continuation
            }
            continuation.onTermination = { [weak self] _ in
                guard let self else { return }
                self.withLock { self.notificationStreams[key] = nil }
            }
        }
    }

    /// Resumes every pending operation with a connection error.
    private func failPending(_ error: Error?) {
        let message = error?.localizedDescription ?? "connection lost"
        let rssi = take(\.rssiOp)
        rssi?.resume(throwing: ZuliBLEError.readFailed(message))
        let (connect, profile, write, read, streams) = withLock {
            activeProfilePID = nil
            pendingServiceDiscoveries = 0
            let streams = Array(notificationStreams.values)
            notificationStreams.removeAll()
            return (takeLocked(\.connectOp), takeLocked(\.profileOp),
                    takeLocked(\.writeOp), takeLocked(\.readOp), streams)
        }
        connect?.resume(throwing: ZuliBLEError.connectionFailed(message))
        profile?.resume(throwing: ZuliBLEError.discoveryFailed(message))
        write?.resume(throwing: ZuliBLEError.writeFailed(message))
        read?.resume(throwing: ZuliBLEError.readFailed(message))
        for s in streams { s.finish() }
    }

    private func failProfile(_ detail: String) {
        let cont = withLock {
            activeProfilePID = nil
            pendingServiceDiscoveries = 0
            return takeLocked(\.profileOp)
        }
        cont?.resume(throwing: ZuliBLEError.discoveryFailed(detail))
    }

    static func charKey(_ uuid: CBUUID) -> String { uuid.uuidString.lowercased() }
}

// MARK: - CBCentralManagerDelegate

extension BLECentral {
    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        take(\.readyOp)?.resume()
        if central.state != .poweredOn {
            // Links don't survive the adapter going away.
            failPending(nil)
        }
    }

    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                        advertisementData: [String: Any], rssi RSSI: NSNumber) {
        let localName = advertisementData[CBAdvertisementDataLocalNameKey] as? String
        let cont: CheckedContinuation<ScannedAdvertisement, Error>? = withLock {
            peripheral.delegate = self
            peripherals[peripheral.identifier] = peripheral
            let matches = scanNameFilter.map { localName == $0 } ?? true
            guard matches, let c = takeLocked(\.scanOp) else { return nil }
            manager?.stopScan()
            return c
        }
        guard let cont else { return } // keep scanning until the filter matches
        var advert: AdvertData?
        if let localName, localName == zuliAdvertisedName {
            let mfg = advertisementData[CBAdvertisementDataManufacturerDataKey] as? Data ?? Data()
            var decoded = decodeAdvertisement(manufacturerData: mfg, rssi: RSSI.intValue)
            decoded.name = localName
            advert = decoded
        }
        cont.resume(returning: ScannedAdvertisement(peripheralID: peripheral.identifier, advert: advert))
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        peripheral.delegate = self
        take(\.connectOp)?.resume()
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        failPending(error)
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        let handler = withLock {
            disconnectTimes[peripheral.identifier] = Date()
            return onDisconnect
        }
        failPending(error)
        handler?(peripheral.identifier)
    }
}

// MARK: - CBPeripheralDelegate

extension BLECentral {
    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard withLock({ activeProfilePID == peripheral.identifier }) else { return }
        if let error {
            failProfile(error.localizedDescription)
            return
        }
        let services = peripheral.services ?? []
        if services.isEmpty {
            // Discovery right after connect is flaky (the Go client retries
            // too): try again a couple of times before giving up.
            let attempt = withLock { () -> Int in profileAttempts += 1; return profileAttempts }
            guard attempt <= 2 else {
                failProfile("device returned no services")
                return
            }
            let pid = peripheral.identifier
            DispatchQueue.global().asyncAfter(deadline: .now() + 0.3) { [weak self] in
                guard let self else { return }
                let p = self.withLock { self.activeProfilePID == pid ? self.peripherals[pid] : nil }
                p?.discoverServices(nil)
            }
            return
        }
        withLock { pendingServiceDiscoveries = services.count }
        for service in services {
            peripheral.discoverCharacteristics(nil, for: service)
        }
    }

    func peripheral(_ peripheral: CBPeripheral,
                    didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        let pid = peripheral.identifier
        let done: Bool = withLock {
            guard activeProfilePID == pid, pendingServiceDiscoveries > 0 else { return false }
            // A failing service is skipped (Go does the same); the session
            // checks afterwards that the command pipe was found.
            if error == nil {
                var map = characteristics[pid] ?? [:]
                for c in service.characteristics ?? [] {
                    map[Self.charKey(c.uuid)] = c
                }
                characteristics[pid] = map
            }
            pendingServiceDiscoveries -= 1
            return pendingServiceDiscoveries == 0
        }
        guard done else { return }
        let cont = withLock {
            activeProfilePID = nil
            return takeLocked(\.profileOp)
        }
        cont?.resume()
    }

    func peripheral(_ peripheral: CBPeripheral, didReadRSSI RSSI: NSNumber, error: Error?) {
        guard let cont = take(\.rssiOp) else { return }
        if let error {
            cont.resume(throwing: ZuliBLEError.readFailed(error.localizedDescription))
        } else {
            cont.resume(returning: RSSI.intValue)
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: Error?) {
        guard let cont = take(\.writeOp) else { return }
        if let error {
            cont.resume(throwing: ZuliBLEError.writeFailed(error.localizedDescription))
        } else {
            cont.resume()
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        if let error {
            take(\.readOp)?.resume(throwing: ZuliBLEError.readFailed(error.localizedDescription))
            return
        }
        // An empty value is a valid read result (the command pipe reads
        // empty until the plug has filled in a response).
        let value = characteristic.value ?? Data()
        let key = Self.charKey(characteristic.uuid)
        let (readC, stream) = withLock { () -> (CheckedContinuation<Data, Error>?, AsyncStream<Data>.Continuation?) in
            // A pending read wins; otherwise it's a notification.
            if let c = takeLocked(\.readOp) { return (c, nil) }
            return (nil, notificationStreams["\(peripheral.identifier)|\(key)"])
        }
        if let readC {
            readC.resume(returning: value)
        } else {
            stream?.yield(value)
        }
    }
}
