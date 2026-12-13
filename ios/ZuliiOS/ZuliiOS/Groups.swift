import Foundation
import ZuliKit
import Observation

/// A named set of plugs that can be switched together. Members are plug
/// ids (CoreBluetooth peripheral identifiers, stable per phone).
struct PlugGroup: Identifiable, Codable, Hashable {
    var id = UUID()
    var name: String
    var icon: String = "square.grid.2x2"
    var members: [UUID] = []
}

/// Groups, saved on the phone. Plugs that the hub no longer knows (forgotten)
/// are skipped when shown, and come back if the plug does.
@MainActor
@Observable
final class GroupStore {
    private(set) var groups: [PlugGroup] = []

    @ObservationIgnored private let key = "zuli.groups"

    init() {
        if let data = UserDefaults.standard.data(forKey: key),
           let saved = try? JSONDecoder().decode([PlugGroup].self, from: data) {
            groups = saved
        }
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("-demoPlugs"), groups.isEmpty {
            func demo(_ i: Int) -> UUID { UUID(uuidString: "00000000-0000-0000-0000-00000000000\(i)")! }
            groups = [
                PlugGroup(name: "Downstairs", icon: "house", members: [demo(0), demo(2)]),
                PlugGroup(name: "Office", icon: "desktopcomputer", members: [demo(1)]),
                PlugGroup(name: "Garage", icon: "car", members: [demo(9)]),
            ]
        }
        #endif
    }

    func group(_ id: UUID) -> PlugGroup? { groups.first { $0.id == id } }

    /// Adds or replaces a group.
    func save(_ group: PlugGroup) {
        if let i = groups.firstIndex(where: { $0.id == group.id }) {
            groups[i] = group
        } else {
            groups.append(group)
        }
        persist()
    }

    func delete(_ id: UUID) {
        groups.removeAll { $0.id == id }
        persist()
    }

    func move(from source: IndexSet, to destination: Int) {
        groups.move(fromOffsets: source, toOffset: destination)
        persist()
    }

    private func persist() {
        if let data = try? JSONEncoder().encode(groups) {
            UserDefaults.standard.set(data, forKey: key)
        }
    }
}

/// Live state of a group's plugs, for the card and the group screen.
@MainActor
struct GroupStatus {
    let plugs: [PlugModel]

    init(_ group: PlugGroup, hub: PlugHub) {
        plugs = group.members.compactMap { hub.plug($0) }
    }

    var count: Int { plugs.count }
    var reachable: [PlugModel] { plugs.filter(\.isConnected) }
    var onCount: Int { reachable.filter(\.isOn).count }
    var unreachableCount: Int { count - reachable.count }
    var anyOn: Bool { onCount > 0 }

    /// Total draw of the connected plugs, if any reported power.
    var milliwatts: UInt64? {
        let readings = reachable.compactMap(\.power)
        guard !readings.isEmpty else { return nil }
        return readings.reduce(0) { $0 + UInt64($1.powerMW) }
    }

    var wattsText: String? { milliwatts.map { formatPower(milliwatts: $0) } }

    var devicesText: String { count == 1 ? "1 device" : "\(count) devices" }

    /// "All on", "2 of 3 on", "All off", "Out of range"
    var stateText: String {
        let n = reachable.count
        if count == 0 { return "No devices" }
        if n == 0 { return "Out of range" }
        if onCount == n { return n == 1 && count == 1 ? "On" : "All on" }
        if onCount == 0 { return n == 1 && count == 1 ? "Off" : "All off" }
        return "\(onCount) of \(n) on"
    }

    /// Tap behaviour: anything on turns everything off, otherwise all on.
    func toggle() async {
        let target = !anyOn
        await withTaskGroup(of: Void.self) { tasks in
            for p in reachable where p.isOn != target {
                tasks.addTask { await p.setOn(target) }
            }
        }
    }

    func setAll(_ on: Bool) async {
        await withTaskGroup(of: Void.self) { tasks in
            for p in reachable where p.isOn != on {
                tasks.addTask { await p.setOn(on) }
            }
        }
    }
}
