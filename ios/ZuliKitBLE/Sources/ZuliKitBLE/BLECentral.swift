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

/// Async/await wrapper around a single `CBCentralManager`.
///
/// CoreBluetooth delivers callbacks on the manager's queue; this class
/// converts them into resumptions of checked continuations. Operations are
/// serialized upstream (one BLE connection at a time), so one pending
/// continuation per operation kind is enough.
///
/// Timeouts are implemented as delayed tasks that atomically *take* the
/// operation's slot: whoever gets there first (the CB callback or the timer)
/// resumes the continuation exactly once, so a fired timer after a
/// successful operation is a harmless no-op.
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
    private var activeProfilePID: UUID?
    private var profileAttempts: Int = 0
    private var notificationStreams: [String: AsyncStream<Data>.Continuation] = [:]

    // One continuation slot per operation kind.
    private var readyCont: CheckedContinuation<Void, Error>?
    private var scanCont: CheckedContinuation<ScannedAdvertisement, Error>?
    private var connectCont: CheckedContinuation<Void, Error>?
    private var profileCont: CheckedContinuation<Void, Error>?
    private var writeCont: CheckedContinuation<Void, Error>?
    private var readCont: CheckedContinuation<Data, Error>?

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
        guard currentManagerState() != .poweredOn else { return }
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            self.withLock {
                self.readyCont = cont
            }
            self.scheduleTimeout(seconds: timeout) {
                self.takeReady()
            }
        }
        if let fatal = fatalStateError(currentManagerState()) { throw fatal }
        guard currentManagerState() == .poweredOn else {
            throw ZuliBLEError.bluetoothUnavailable("adapter state: \(describe(currentManagerState()))")
        }
    }

    private func takeReady() {
        withLock {
            let c = readyCont
            readyCont = nil
            c?.resume(throwing: ZuliBLEError.operationTimeout)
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

    private func describe(_ state: CBManagerState) -> String {
        switch state {
        case .unknown: "unknown"
        case .resetting: "resetting"
        case .unsupported: "unsupported"
        case .unauthorized: "unauthorized"
        case .poweredOff: "powered off"
        case .poweredOn: "powered on"
        @unknown default: "unknown (\(state.rawValue))"
        }
    }

    /// Runs `fire` after `seconds`. Late fires are harmless: the slot has
    /// already been taken by whoever finished the operation.
    private func scheduleTimeout(seconds: TimeInterval, _ fire: @escaping @Sendable () -> Void) {
        let ns = UInt64(seconds * 1_000_000_000)
        Task {
            try? await Task.sleep(nanoseconds: ns)
            fire()
        }
    }

    // MARK: Scan

    /// Scans until one peripheral advertising `name` (exact match on the
    /// advertised local name) is found; stops scanning on the hit.
    func discoverOne(name: String?, timeout: TimeInterval) async throws -> ScannedAdvertisement {
        do {
            return try await withCheckedThrowingContinuation { (cont: CheckedContinuation<ScannedAdvertisement, Error>) in
                self.withLock {
                    self.scanCont = cont
                    self.scanNameFilter = name
                }
                self.manager?.scanForPeripherals(withServices: nil, options: [
                    CBCentralManagerScanOptionAllowDuplicatesKey: true,
                ])
                self.scheduleTimeout(seconds: timeout) {
                    self.withLock {
                        let c = self.scanCont
                        self.scanCont = nil
                        c?.resume(throwing: ZuliBLEError.operationTimeout)
                    }
                }
            }
        } catch {
            stopScan() // don't leave the radio scanning after a timeout/cancel
            throw error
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
        var peripheral: CBPeripheral?
        withLock { peripheral = peripherals[pid] }
        guard let peripheral else { throw ZuliBLEError.peripheralNotFound }
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            self.withLock {
                self.connectCont = cont
                self.manager?.connect(peripheral, options: nil)
            }
            self.scheduleTimeout(seconds: timeout) {
                self.withLock {
                    let c = self.connectCont
                    self.connectCont = nil
                    c?.resume(throwing: ZuliBLEError.operationTimeout)
                }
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

    /// Discovers the Zuli service and all of its characteristics for `pid`.
    /// Like the Go client, we discover the *full* profile (unfiltered) and
    /// match UUIDs client-side — some firmwares mishandle a filtered
    /// discoverServices — and retry, because discovery right after connect is
    /// intermittently flaky.
    func discoverProfile(_ pid: UUID, timeout: TimeInterval = 10) async throws {
        withLock {
            activeProfilePID = pid
            profileAttempts = 0
        }
        do {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                self.withLock {
                    self.profileCont = cont
                }
                var peripheral: CBPeripheral?
                self.withLock { peripheral = self.peripherals[pid] }
                if let peripheral {
                    peripheral.discoverServices(nil)
                } else {
                    self.withLock {
                        let c = self.profileCont
                        self.profileCont = nil
                        c?.resume(throwing: ZuliBLEError.notConnected)
                    }
                }
                self.scheduleTimeout(seconds: timeout) {
                    self.withLock {
                        let c = self.profileCont
                        self.profileCont = nil
                        c?.resume(throwing: ZuliBLEError.operationTimeout)
                    }
                }
            }
        } catch {
            withLock { activeProfilePID = nil }
            throw error
        }
    }

    /// Keys of the characteristics discovered on `pid`.
    func characteristicKeys(_ pid: UUID) -> [String] {
        withLock { characteristics[pid].map { Array($0.keys) } ?? [] }
    }

    /// Whether the plug dropped a connection for `pid` since the last check.
    func consumeDisconnect(_ pid: UUID) -> Bool {
        withLock { disconnectTimes.removeValue(forKey: pid) != nil }
    }

    // MARK: GATT I/O

    /// Writes a value. `.withoutResponse` returns as soon as the stack accepts
    /// the write — matching the Go client, which never waits for the write
    /// response (the plug's answer arrives via the poll-read loop instead).
    func write(_ pid: UUID, characteristicKey: String, value: Data,
               type: CBCharacteristicWriteType) async throws {
        var peripheral: CBPeripheral?
        var characteristic: CBCharacteristic?
        withLock {
            characteristic = characteristics[pid]?[characteristicKey]
            peripheral = peripherals[pid]
        }
        guard let peripheral, let characteristic else {
            throw ZuliBLEError.characteristicNotFound(characteristicKey)
        }
        if type == .withoutResponse {
            peripheral.writeValue(value, for: characteristic, type: .withoutResponse)
            return
        }
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            self.withLock {
                self.writeCont = cont
            }
            peripheral.writeValue(value, for: characteristic, type: .withResponse)
            self.scheduleTimeout(seconds: 5) {
                self.withLock {
                    let c = self.writeCont
                    self.writeCont = nil
                    c?.resume(throwing: ZuliBLEError.operationTimeout)
                }
            }
        }
    }

    /// Reads a characteristic value.
    func read(_ pid: UUID, characteristicKey: String, timeout: TimeInterval = 5) async throws -> Data {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Data, Error>) in
            self.withLock {
                self.readCont = cont
            }
            let peripheral = self.peripherals[pid]
            let characteristic = self.characteristics[pid]?[characteristicKey]
            if let peripheral, let characteristic {
                peripheral.readValue(for: characteristic)
            } else {
                self.withLock {
                    let c = self.readCont
                    self.readCont = nil
                    c?.resume(throwing: ZuliBLEError.notConnected)
                }
            }
            self.scheduleTimeout(seconds: timeout) {
                self.withLock {
                    let c = self.readCont
                    self.readCont = nil
                    c?.resume(throwing: ZuliBLEError.operationTimeout)
                }
            }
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
    /// while a poll-read is pending go to the read instead.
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

    /// Resumes pending I/O continuations with a connection error.
    private func failPending(_ error: Error?) {
        let message = error?.localizedDescription ?? "connection lost"
        withLock {
            if let cont = connectCont { connectCont = nil; cont.resume(throwing: ZuliBLEError.connectionFailed(message)) }
            if let cont = profileCont { profileCont = nil; cont.resume(throwing: ZuliBLEError.discoveryFailed(message)) }
            if let cont = writeCont { writeCont = nil; cont.resume(throwing: ZuliBLEError.writeFailed(message)) }
            if let cont = readCont { readCont = nil; cont.resume(throwing: ZuliBLEError.readFailed(message)) }
            for (_, stream) in notificationStreams { stream.finish() }
            notificationStreams.removeAll()
        }
    }

    private static func charKey(_ uuid: CBUUID) -> String { uuid.uuidString.lowercased() }
}

// MARK: - CBCentralManagerDelegate

extension BLECentral {
    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        withLock {
            let cont = readyCont
            readyCont = nil
            cont?.resume()
        }
    }

    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                        advertisementData: [String: Any], rssi RSSI: NSNumber) {
        let localName = advertisementData[CBAdvertisementDataLocalNameKey] as? String
        let cont: CheckedContinuation<ScannedAdvertisement, Error>? = withLock {
            peripheral.delegate = self
            peripherals[peripheral.identifier] = peripheral
            let matches: Bool
            if let wanted = scanNameFilter {
                matches = localName == wanted
            } else {
                matches = true
            }
            guard matches, let c = scanCont else { return nil }
            scanCont = nil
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
        withLock {
            let cont = connectCont
            connectCont = nil
            cont?.resume()
        }
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        failPending(error)
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        let handler = withLock {
            disconnectTimes[peripheral.identifier] = Date()
            failPending(error)
            return onDisconnect
        }
        handler?(peripheral.identifier)
    }
}

// MARK: - CBPeripheralDelegate

extension BLECentral {
    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        var cont: CheckedContinuation<Void, Error>?
        withLock {
            guard activeProfilePID != nil else { return }
            cont = profileCont
            profileCont = nil
        }
        guard let cont else { return }
        let services = peripheral.services ?? []
        if error == nil,
           let service = services.first(where: {
               Self.charKey($0.uuid) == ZuliUUID.service.lowercased()
           }) {
            peripheral.discoverCharacteristics(nil, for: service)
            return
        }
        // Zuli service not (yet) in the list: discovery right after connect
        // is flaky (the Go client retries too), so retry a couple of times
        // before giving up.
        withLock { profileAttempts += 1 }
        let attempt = withLock { profileAttempts }
        if error == nil, attempt <= 2 {
            self.scheduleTimeout(seconds: 0.3) { [weak self] in
                guard let self else { return }
                var p: CBPeripheral?
                self.withLock {
                    if self.activeProfilePID != nil { p = self.peripherals[self.activeProfilePID!] }
                }
                p?.discoverServices(nil)
            }
            return
        }
        let found = services.map { Self.charKey($0.uuid) }.joined(separator: ", ")
        let detail: String
        if let error {
            detail = error.localizedDescription
        } else if found.isEmpty {
            detail = "device returned no services"
        } else {
            detail = "Zuli service not found on device (saw: \(found))"
        }
        withLock { activeProfilePID = nil }
        cont.resume(throwing: ZuliBLEError.discoveryFailed(detail))
    }

    func peripheral(_ peripheral: CBPeripheral,
                    didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        var cont: CheckedContinuation<Void, Error>?
        withLock {
            guard let pid = activeProfilePID else { return }
            var map = characteristics[pid] ?? [:]
            if error == nil {
                for c in service.characteristics ?? [] {
                    map[Self.charKey(c.uuid)] = c
                }
                characteristics[pid] = map
            }
            cont = profileCont
            profileCont = nil
            activeProfilePID = nil
        }
        if let error {
            cont?.resume(throwing: ZuliBLEError.discoveryFailed(error.localizedDescription))
        } else {
            cont?.resume()
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: Error?) {
        withLock {
            let cont = writeCont
            writeCont = nil
            if let error {
                cont?.resume(throwing: ZuliBLEError.writeFailed(error.localizedDescription))
            } else {
                cont?.resume()
            }
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        if let error {
            withLock {
                let c = readCont
                readCont = nil
                c?.resume(throwing: ZuliBLEError.readFailed(error.localizedDescription))
            }
            return
        }
        guard let value = characteristic.value else { return }
        var readC: CheckedContinuation<Data, Error>?
        var stream: AsyncStream<Data>.Continuation?
        withLock {
            // A pending poll-read wins; otherwise it's a notification.
            readC = readCont
            readCont = nil
            if readC == nil {
                let key = Self.charKey(characteristic.uuid)
                for (pid, map) in characteristics where map[key] != nil {
                    stream = notificationStreams["\(pid)|\(key)"]
                }
            }
        }
        if let readC {
            readC.resume(returning: value)
        } else {
            stream?.yield(value)
        }
    }
}