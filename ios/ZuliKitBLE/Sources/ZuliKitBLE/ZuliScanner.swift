import CoreBluetooth
import Foundation
import ZuliKit

/// Streaming scan for Zuli Smartplugs (port of the Go `internal/hub` scan
/// loop, name-filtered).
///
/// The plug does not advertise the Zuli service UUID, so the filter is the
/// advertised local name ("Zuli Smartplug"); duplicate advertisements are
/// requested so RSSI and brightness stay fresh.
///
/// This scanner owns its own `CBCentralManager` — stop it before creating a
/// `ZuliPlugSession` connection (one BLE client at a time is a device-level
/// rule, and iOS does its best work with one scanning client at a time).
public final class ZuliScanner: NSObject, CBCentralManagerDelegate, @unchecked Sendable {
    /// Scanner lifecycle state, surfaced to the UI.
    public enum State: String, Equatable, Sendable {
        case unknown
        case resetting
        case unsupported
        case unauthorized
        case poweredOff
        /// Scanning (started, waiting for advertisements).
        case scanning
        /// Stopped by the app.
        case stopped
    }

    /// A snapshot of everything seen so far, newest first.
    public struct Snapshot: Equatable, Sendable {
        public var plugs: [DiscoveredPlug]
        public var state: State

        public init(plugs: [DiscoveredPlug], state: State) {
            self.plugs = plugs
            self.state = state
        }

        /// True when no plugs have been seen and the scanner is actively
        /// scanning — the UI's "searching…" empty state.
        public var isEmptyScanning: Bool { plugs.isEmpty && state == .scanning }
    }

    private let lock = NSLock()
    private var manager: CBCentralManager?
    private var plugs: [UUID: DiscoveredPlug] = [:]
    private var state: State = .unknown
    /// One continuation per `snapshots()` subscriber, keyed by token.
    private var listeners: [UUID: AsyncStream<Snapshot>.Continuation] = [:]

    /// Current snapshot (thread-safe read).
    public var currentSnapshot: Snapshot {
        lock.lock()
        defer { lock.unlock() }
        return Self.snapshot(plugs: plugs, state: state)
    }

    /// A stream of snapshots: one immediately (current state), one on
    /// state changes, and one per new or refreshed advertisement. Multiple
    /// subscribers are supported; each stream ends when its task cancels.
    public func snapshots() -> AsyncStream<Snapshot> {
        let token = UUID()
        return AsyncStream(bufferingPolicy: .unbounded) { continuation in
            lock.lock()
            listeners[token] = continuation
            let snap = Self.snapshot(plugs: plugs, state: state)
            lock.unlock()
            continuation.onTermination = { _ in
                self.lock.lock()
                self.listeners[token] = nil
                self.lock.unlock()
            }
            continuation.yield(snap)
        }
    }

    /// Starts (or restarts) scanning. Safe to call repeatedly.
    public func start() {
        lock.lock()
        if manager == nil {
            manager = CBCentralManager(delegate: self, queue: DispatchQueue(label: "dev.zuli.scanner"))
            lock.unlock()
            return // the delegate reports poweredOn and starts the scan
        }
        let mgr = manager!
        let poweredOn = mgr.state == .poweredOn
        let resuming = state != .scanning
        lock.unlock()
        if poweredOn && resuming {
            setState(.scanning)
            mgr.scanForPeripherals(withServices: nil, options: Self.scanOptions())
        }
    }

    private static func scanOptions() -> [String: Any] {
        [CBCentralManagerScanOptionAllowDuplicatesKey: true]
    }

    /// Stops scanning and clears the remembered plugs.
    public func stop() {
        lock.lock()
        state = .stopped
        plugs.removeAll()
        let mgr = manager
        lock.unlock()
        mgr?.stopScan()
        broadcast()
    }

    private static func snapshot(plugs: [UUID: DiscoveredPlug], state: State) -> Snapshot {
        Snapshot(plugs: plugs.values.sorted { $0.advertisement.rssi > $1.advertisement.rssi },
                 state: state)
    }

    private func setState(_ s: State) {
        lock.lock()
        state = s
        if s == .scanning || s == .stopped || s == .unauthorized || s == .poweredOff {
            plugs.removeAll()
        }
        lock.unlock()
        broadcast()
    }

    private func broadcast() {
        lock.lock()
        let snap = Self.snapshot(plugs: plugs, state: state)
        let conts = Array(listeners.values)
        lock.unlock()
        for cont in conts { cont.yield(snap) }
    }

    // MARK: CBCentralManagerDelegate

    public func centralManagerDidUpdateState(_ central: CBCentralManager) {
        switch central.state {
        case .poweredOn:
            setState(.scanning)
            central.scanForPeripherals(withServices: nil, options: Self.scanOptions())
        case .poweredOff:
            setState(.poweredOff)
        case .unauthorized:
            setState(.unauthorized)
        case .unsupported:
            setState(.unsupported)
        case .resetting:
            setState(.resetting)
        case .unknown:
            setState(.unknown)
        @unknown default:
            setState(.unknown)
        }
    }

    public func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                                advertisementData: [String: Any], rssi RSSI: NSNumber) {
        guard let localName = advertisementData[CBAdvertisementDataLocalNameKey] as? String,
              localName == zuliAdvertisedName else { return }
        let mfg = advertisementData[CBAdvertisementDataManufacturerDataKey] as? Data ?? Data()
        var advert = decodeAdvertisement(manufacturerData: mfg, rssi: RSSI.intValue)
        advert.name = localName

        lock.lock()
        plugs[peripheral.identifier] = DiscoveredPlug(
            peripheralID: peripheral.identifier,
            advertisement: advert,
            lastSeen: .now)
        lock.unlock()
        broadcast()
    }
}