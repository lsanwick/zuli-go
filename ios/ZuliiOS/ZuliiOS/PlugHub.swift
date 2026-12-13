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
/// - One dial at a time (connects compete for the radio); the plug the user
///   is looking at goes first. Dropped links redial with backoff once the
///   plug advertises again.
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
    @ObservationIgnored private let store: DesiredStore = UserDefaultsDesiredStore()
    @ObservationIgnored private let names = PlugNameStore()

    var connectedCount: Int { plugs.filter(\.isConnected).count }

    func plug(_ id: UUID) -> PlugModel? { byID[id] }

    // MARK: Lifecycle

    /// App became active: scan and (re)connect everything in range.
    func activate() {
        guard !isActive else { return }
        isActive = true
        scanner.start()
        scanTask = Task { [weak self] in
            guard let self else { return }
            for await snap in self.scanner.snapshots() {
                if Task.isCancelled { break }
                self.ingest(snap)
            }
        }
        dialTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                if let next = self.nextToDial() {
                    await next.connect()
                } else {
                    try? await Task.sleep(for: .milliseconds(300))
                }
            }
        }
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
        for p in plugs { await p.disconnect() }
    }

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
            plugs.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        }
    }

    private func nextToDial() -> PlugModel? {
        let candidates = plugs.filter(\.wantsConnect)
        return candidates.first(where: \.isFocused) ?? candidates.first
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

/// User-given plug names, keyed by serial (stable across reinstalls), plus
/// the peripheral-identifier → serial mapping learned on connect so the
/// list can show names before a plug is connected.
struct PlugNameStore: Sendable {
    private let namesKey = "zuli.names"
    private let serialsKey = "zuli.peripheralSerials"
    private var defaults: UserDefaults { .standard }

    func name(for serial: String) -> String? {
        let n = (defaults.dictionary(forKey: namesKey) as? [String: String])?[serial]
        return (n?.isEmpty ?? true) ? nil : n
    }

    func setName(_ name: String, for serial: String) {
        var all = defaults.dictionary(forKey: namesKey) as? [String: String] ?? [:]
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        all[serial] = trimmed.isEmpty ? nil : trimmed
        defaults.set(all, forKey: namesKey)
    }

    func serial(for peripheral: UUID) -> String? {
        (defaults.dictionary(forKey: serialsKey) as? [String: String])?[peripheral.uuidString]
    }

    func remember(peripheral: UUID, serial: String) {
        var all = defaults.dictionary(forKey: serialsKey) as? [String: String] ?? [:]
        all[peripheral.uuidString] = serial
        defaults.set(all, forKey: serialsKey)
    }
}
