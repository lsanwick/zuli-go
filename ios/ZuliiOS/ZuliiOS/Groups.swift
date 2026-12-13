import Foundation
import ZuliKit
import ZuliKitBLE
import Observation

/// A named set of plugs that can be switched together. Members are plug
/// ids (CoreBluetooth peripheral identifiers, stable per phone). A plug is
/// in at most one group.
struct PlugGroup: Identifiable, Codable, Equatable {
    var id = UUID()
    var name: String
    var icon: String = "square.grid.2x2"
    var members: [UUID] = []
    /// The group's schedules. When there are any, sync puts these on every
    /// member plug in place of the plug's own schedules.
    var schedules: [DesiredSchedule]? = nil

    var hasSchedules: Bool { !(schedules ?? []).isEmpty }

    /// The schedules wrapped in a DesiredState, to reuse its pair/slot
    /// helpers. Brightness and clock are unused.
    var scheduleState: DesiredState {
        DesiredState(schedules: schedules ?? [], brightness: 100, clockSync: true)
    }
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
            groups = Self.dedupe(saved)
        }
    }

    /// Example groups for demo mode, only when there are no groups yet (not
    /// saved until edited).
    func addDemoGroups() {
        guard groups.isEmpty else { return }
        func demo(_ i: Int) -> UUID { UUID(uuidString: "00000000-0000-0000-0000-00000000000\(i)")! }
        groups = [
            PlugGroup(name: "Downstairs", icon: "house", members: [demo(0), demo(2)]),
            PlugGroup(name: "Office", icon: "desktopcomputer", members: [demo(1)]),
            PlugGroup(name: "Garage", icon: "car", members: [demo(9)]),
        ]
    }

    /// Leaving demo mode: takes demo plugs out of groups and drops groups
    /// that only had demo plugs.
    func removeDemoGroups() {
        groups = groups.compactMap { g in
            guard g.members.contains(where: PlugHub.isDemoID) else { return g }
            var g = g
            g.members.removeAll(where: PlugHub.isDemoID)
            return g.members.isEmpty ? nil : g
        }
        persist()
    }

    func group(_ id: UUID) -> PlugGroup? { groups.first { $0.id == id } }

    /// The group a plug is in, if any.
    func group(containing plug: UUID) -> PlugGroup? {
        groups.first { $0.members.contains(plug) }
    }

    /// Adds or replaces a group. Its plugs leave any other group.
    func save(_ group: PlugGroup) {
        let moved = Set(group.members)
        for i in groups.indices where groups[i].id != group.id {
            groups[i].members.removeAll { moved.contains($0) }
        }
        if let i = groups.firstIndex(where: { $0.id == group.id }) {
            groups[i] = group
        } else {
            groups.append(group)
        }
        persist()
    }

    /// Replaces one schedule item (append when `item` is nil, delete with
    /// no records) and saves.
    func replaceSchedule(in groupID: UUID, _ item: ScheduleItem?, with records: [DesiredSchedule]) {
        guard let i = groups.firstIndex(where: { $0.id == groupID }) else { return }
        var state = groups[i].scheduleState
        state.replace(item, with: records)
        groups[i].schedules = state.schedules.isEmpty ? nil : state.schedules
        persist()
    }

    /// Tells every plug which group schedules (if any) replace its own.
    /// Called whenever groups or the plug list change.
    func applySchedules(to hub: PlugHub) {
        for plug in hub.plugs {
            if let g = group(containing: plug.id), let schedules = g.schedules, !schedules.isEmpty {
                plug.setGroupSchedules(GroupSchedules(groupName: g.name, schedules: schedules))
            } else {
                plug.setGroupSchedules(nil)
            }
        }
    }

    func delete(_ id: UUID) {
        groups.removeAll { $0.id == id }
        persist()
    }

    func move(from source: IndexSet, to destination: Int) {
        groups.move(fromOffsets: source, toOffset: destination)
        persist()
    }

    /// Older saves allowed a plug in several groups: keep the first.
    private static func dedupe(_ groups: [PlugGroup]) -> [PlugGroup] {
        var seen = Set<UUID>()
        return groups.map { g in
            var g = g
            g.members = g.members.filter { seen.insert($0).inserted }
            return g
        }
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
        // Read the observed list (not the hub's id index) so views update
        // as plugs appear after launch.
        let byID = Dictionary(hub.plugs.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        plugs = group.members.compactMap { byID[$0] }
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
