import Foundation
import Observation
import ZuliKit
import ZuliKitBLE

/// Keeps a live link to every Zuli plug in range (like the Go hub's
/// simultaneous links), so the user never waits on a connect cycle.
///
/// - The scanner runs while the app is active. Each new plug becomes a
///   `PlugModel` and stays in the list — connected plugs stop advertising,
///   so the scan alone can't be the list.
/// - All plugs are dialed in parallel as soon as they're seen. Dropped links
///   redial with backoff once the plug advertises again.
/// - In the background every link is released: the plugs run their own
///   schedules, and other clients (e.g. zuliserver) can use them.
@MainActor
@Observable
final class PlugHub {
    let scanner = ZuliScanner()
    private(set) var plugs: [PlugModel] = []
    private(set) var scannerState: ZuliScanner.State = .unknown
    private(set) var isActive = false

    @ObservationIgnored private var byID: [UUID: PlugModel] = [:]
    @ObservationIgnored private var scanTask: Task<Void, Never>?
    @ObservationIgnored private var dialTask: Task<Void, Never>?
    /// Plugs with a connect in flight.
    @ObservationIgnored private var dialing: Set<UUID> = []
    @ObservationIgnored private let store: DesiredStore = UserDefaultsDesiredStore()
    @ObservationIgnored private let names = PlugLabelStore()

    var connectedCount: Int { plugs.filter(\.isConnected).count }

    func plug(_ id: UUID) -> PlugModel? { byID[id] }

    // MARK: Lifecycle

    /// App became active: scan and (re)connect everything in range.
    func activate() {
        guard !isActive else { return }
        isActive = true
        if demoMode { loadDemoPlugs() }
        restoreKnownPlugs()
        scanner.start()
        scanTask = Task { [weak self] in
            guard let self else { return }
            for await snap in self.scanner.snapshots() {
                if Task.isCancelled { break }
                self.ingest(snap)
            }
        }
        // Dial every plug that wants a link at once: each plug has its own
        // session (and CBCentralManager), and CoreBluetooth runs the
        // connects in parallel.
        dialTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                let now = Date.now
                for p in self.plugs { p.updateReachability(now: now) }
                if now.timeIntervalSince(self.lastKnownSave) > 60 { self.saveKnownPlugs() }
                for p in self.plugs where p.wantsConnect && !self.dialing.contains(p.id) {
                    self.dialing.insert(p.id)
                    Task {
                        await p.connect()
                        self.dialing.remove(p.id)
                    }
                }
                try? await Task.sleep(for: .milliseconds(250))
            }
        }
    }

    // MARK: Demo mode

    /// Made-up plugs for trying the app without one (and for App Review).
    /// Saved across launches; the `-demoPlugs` launch argument turns it on
    /// for one run (simulator UI work).
    var demoMode: Bool = UserDefaults.standard.bool(forKey: "zuli.demoMode")
        || ProcessInfo.processInfo.arguments.contains("-demoPlugs") {
        didSet {
            guard demoMode != oldValue else { return }
            UserDefaults.standard.set(demoMode, forKey: "zuli.demoMode")
            if demoMode { loadDemoPlugs() } else { removeDemoPlugs() }
        }
    }

    private func loadDemoPlugs() {
        guard !plugs.contains(where: { Self.isDemoID($0.id) }) else { return }
        let weekdays = [true, true, true, true, true, false, false]
        let demos: [(String, String, Bool, Int, Double, Int, [DesiredSchedule])] = [
            ("Living room lamp", "lamp.floor", true, 80, 42.3, -58,
             DesiredSchedule.pair(startHour: 18, startMinute: 0, endHour: 23, endMinute: 30,
                                  days: Array(repeating: true, count: 7), enabled: true)
             + [DesiredSchedule(action: .off, hour: 2, minute: 0)]),
            ("Desk", "lamp.desk", false, 100, 0, -74,
             DesiredSchedule.pair(startHour: 7, startMinute: 30, endHour: 9, endMinute: 0,
                                  days: weekdays, enabled: true)),
            ("Porch lights", "sparkles", true, 100, 6.4, -88,
             DesiredSchedule.pair(startHour: 21, startMinute: 0, endHour: 6, endMinute: 0,
                                  days: Array(repeating: true, count: 7), enabled: false)),
        ]
        for (i, d) in demos.enumerated() {
            var advert = AdvertData(name: zuliAdvertisedName, brightness: d.2 ? d.3 : 0, available: true, rssi: d.5)
            advert.raw = Data()
            let id = UUID(uuidString: "00000000-0000-0000-0000-00000000000\(i)") ?? UUID()
            let p = PlugModel(plug: DiscoveredPlug(peripheralID: id, advertisement: advert),
                              store: store, names: names)
            p.populateDemo(serial: "ZSPDEMO\(i)", name: d.0, icon: d.1, on: d.2, brightness: d.3,
                            watts: d.4, rssi: d.5,
                            desired: DesiredState(schedules: d.6, brightness: d.3, clockSync: true))
            byID[p.id] = p
            plugs.append(p)
        }
        let garage = PlugModel(plug: DiscoveredPlug(peripheralID: UUID(uuidString: "00000000-0000-0000-0000-000000000009")!,
                                                    advertisement: AdvertData()),
                               store: store, names: names)
        garage.populateDemoOffline(serial: "ZSPDEMO9", name: "Garage heater", icon: "heater.vertical",
                                    lastSeen: .now.addingTimeInterval(-2 * 86_400))
        byID[garage.id] = garage
        plugs.append(garage)
        applySavedOrder()
    }

    private func removeDemoPlugs() {
        plugs.removeAll { Self.isDemoID($0.id) }
        byID = byID.filter { !Self.isDemoID($0.key) }
    }

    /// App went to the background: release every plug.
    func deactivate() async {
        guard isActive else { return }
        isActive = false
        scanTask?.cancel()
        dialTask?.cancel()
        scanTask = nil
        dialTask = nil
        scanner.stop()
        saveKnownPlugs()
        for p in plugs { await p.disconnect() }
    }

    // MARK: Known plugs

    /// Every plug seen on this phone, so unreachable ones stay listed (as
    /// out of range) instead of vanishing. Peripheral id → last seen.
    @ObservationIgnored private let knownKey = "zuli.knownPlugs"
    @ObservationIgnored private var lastKnownSave = Date.distantPast
    @ObservationIgnored private var restored = false

    private func restoreKnownPlugs() {
        guard !restored else { return }
        restored = true
        let known = UserDefaults.standard.dictionary(forKey: knownKey) as? [String: Double] ?? [:]
        for (key, seen) in known {
            guard let id = UUID(uuidString: key), byID[id] == nil else { continue }
            let p = PlugModel(plug: DiscoveredPlug(peripheralID: id, advertisement: AdvertData(),
                                                   lastSeen: Date(timeIntervalSince1970: seen)),
                              store: store, names: names)
            p.markRestored()
            byID[id] = p
            plugs.append(p)
        }
        applySavedOrder()
    }

    private func saveKnownPlugs() {
        lastKnownSave = .now
        var known = UserDefaults.standard.dictionary(forKey: knownKey) as? [String: Double] ?? [:]
        for p in plugs where p.lastSeen != .distantPast && !Self.isDemoID(p.id) {
            known[p.id.uuidString] = p.lastSeen.timeIntervalSince1970
        }
        UserDefaults.standard.set(known, forKey: knownKey)
    }

    /// Demo plugs use fixed all-zero-prefix IDs and are never remembered.
    static func isDemoID(_ id: UUID) -> Bool {
        id.uuidString.hasPrefix("00000000-0000-0000-0000-")
    }

    /// Removes a plug from the list and the phone's memory. Its name, icon
    /// and schedules (keyed by serial) are kept, so if it turns up again it
    /// comes back as it was.
    func forget(_ plug: PlugModel) async {
        await plug.disconnect()
        plugs.removeAll { $0.id == plug.id }
        byID[plug.id] = nil
        var known = UserDefaults.standard.dictionary(forKey: knownKey) as? [String: Double] ?? [:]
        known[plug.id.uuidString] = nil
        UserDefaults.standard.set(known, forKey: knownKey)
        let order = (UserDefaults.standard.stringArray(forKey: orderKey) ?? []).filter { $0 != plug.id.uuidString }
        UserDefaults.standard.set(order, forKey: orderKey)
    }

    // MARK: Order

    /// Moves plugs in the list (drag to reorder) and remembers the order.
    func move(from source: IndexSet, to destination: Int) {
        plugs.move(fromOffsets: source, toOffset: destination)
        saveOrder()
    }

    /// Plugs the user has ordered keep their place; new ones go after them,
    /// alphabetically. Keyed by peripheral identifier (stable per phone).
    private func applySavedOrder() {
        let saved = UserDefaults.standard.stringArray(forKey: orderKey) ?? []
        let rank = Dictionary(saved.enumerated().map { ($1, $0) }, uniquingKeysWith: { a, _ in a })
        plugs.sort { a, b in
            switch (rank[a.id.uuidString], rank[b.id.uuidString]) {
            case let (x?, y?): return x < y
            case (_?, nil): return true
            case (nil, _?): return false
            case (nil, nil): return a.name.localizedStandardCompare(b.name) == .orderedAscending
            }
        }
    }

    private func saveOrder() {
        // Keep entries for plugs not seen this session so they don't lose
        // their place, after the ones on screen.
        let visible = plugs.map(\.id.uuidString)
        let old = UserDefaults.standard.stringArray(forKey: orderKey) ?? []
        let rest = old.filter { !visible.contains($0) }
        UserDefaults.standard.set(visible + rest, forKey: orderKey)
    }

    @ObservationIgnored private let orderKey = "zuli.plugOrder"

    /// Redial a plug now (user tapped Reconnect).
    func reconnect(_ plug: PlugModel) {
        plug.clearBackoff()
    }

    // MARK: Internals

    private func ingest(_ snap: ZuliScanner.Snapshot) {
        if scannerState != snap.state { scannerState = snap.state }
        var added = false
        for d in snap.plugs {
            if let p = byID[d.id] {
                // Advertisements stream in several times a second; only
                // touch observed state when something visible changed.
                if p.advertisement.brightness != d.advertisement.brightness ||
                    p.advertisement.available != d.advertisement.available ||
                    abs(p.advertisement.rssi - d.advertisement.rssi) >= 5 {
                    p.advertisement = d.advertisement
                }
                if d.lastSeen.timeIntervalSince(p.lastSeen) > 1 { p.lastSeen = d.lastSeen }
            } else {
                let p = PlugModel(plug: d, store: store, names: names)
                byID[d.id] = p
                plugs.append(p)
                added = true
            }
        }
        if added {
            applySavedOrder()
            saveKnownPlugs()
        }
    }

    // MARK: Errors

    static func describe(_ error: Error) -> String {
        if let e = error as? any LocalizedError, let d = e.errorDescription { return d }
        return String(describing: error)
    }

    static func isLinkFailure(_ error: Error) -> Bool {
        guard let e = error as? ZuliBLEError else { return false }
        switch e {
        case .notConnected, .connectionFailed, .readFailed, .writeFailed, .operationTimeout,
             .bluetoothUnavailable, .bluetoothUnauthorized, .discoveryFailed, .peripheralNotFound:
            return true
        default:
            return false
        }
    }
}

/// User-given plug names and icons, keyed by serial (stable across
/// reinstalls), plus the peripheral-identifier → serial mapping learned on
/// connect so the list can show labels before a plug is connected.
struct PlugLabelStore: Sendable {
    private let namesKey = "zuli.names"
    private let iconsKey = "zuli.icons"
    private let serialsKey = "zuli.peripheralSerials"
    private var defaults: UserDefaults { .standard }

    func name(for serial: String) -> String? {
        value(namesKey, serial)
    }

    func setName(_ name: String, for serial: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        set(namesKey, serial, trimmed.isEmpty ? nil : trimmed)
    }

    func icon(for serial: String) -> String? {
        value(iconsKey, serial)
    }

    func setIcon(_ symbol: String, for serial: String) {
        set(iconsKey, serial, symbol)
    }

    func serial(for peripheral: UUID) -> String? {
        value(serialsKey, peripheral.uuidString)
    }

    func remember(peripheral: UUID, serial: String) {
        set(serialsKey, peripheral.uuidString, serial)
    }

    private func value(_ dict: String, _ key: String) -> String? {
        let v = (defaults.dictionary(forKey: dict) as? [String: String])?[key]
        return (v?.isEmpty ?? true) ? nil : v
    }

    private func set(_ dict: String, _ key: String, _ value: String?) {
        var all = defaults.dictionary(forKey: dict) as? [String: String] ?? [:]
        all[key] = value
        defaults.set(all, forKey: dict)
    }
}
