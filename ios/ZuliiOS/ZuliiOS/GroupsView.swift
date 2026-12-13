import SwiftUI
import ZuliKitBLE

private enum GroupRoute: Hashable {
    case group(UUID)
    case plug(UUID)
}

/// Groups tab: a grid of cards. Tap a card to switch the whole group,
/// long-press it to open and edit the group.
struct GroupsView: View {
    @Environment(PlugHub.self) private var hub
    @Environment(GroupStore.self) private var store
    @State private var path: [GroupRoute] = []
    @State private var creating: PlugGroup?

    private let columns = [GridItem(.adaptive(minimum: 160), spacing: 14)]

    private var header: some View {
        ScreenHeader(title: "Groups") {
            Button("New group", systemImage: "plus") {
                creating = PlugGroup(name: "")
            }
        }
    }

    var body: some View {
        NavigationStack(path: $path) {
            Group {
                if store.groups.isEmpty {
                    VStack(spacing: 0) {
                    header.padding(.horizontal, 20)
                    ContentUnavailableView {
                        Label("No groups yet", systemImage: "square.grid.2x2")
                    } description: {
                        Text("Put plugs in a group to switch them together and see their total power.")
                    } actions: {
                        Button("New group") { creating = PlugGroup(name: "") }
                            .buttonStyle(.borderedProminent)
                        if hub.plugs.isEmpty {
                            Button("Try demo plugs") { hub.demoMode = true }
                                .buttonStyle(.bordered)
                        }
                    }
                    }
                    .background(Color(.systemGroupedBackground))
                } else {
                    ScrollView {
                        header
                            .padding(.horizontal, 20)
                        LazyVGrid(columns: columns, spacing: 14) {
                            ForEach(store.groups) { group in
                                GroupCard(group: group) {
                                    path.append(.group(group.id))
                                }
                            }
                        }
                        .padding(16)
                        Text("Tap a group to switch it. Touch and hold to open it.")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .padding(.bottom, 16)
                    }
                    .background(Color(.systemGroupedBackground))
                }
            }
            .navigationTitle("Groups")
            .toolbar(.hidden, for: .navigationBar)
            .navigationDestination(for: GroupRoute.self) { route in
                switch route {
                case .group(let id):
                    GroupDetailView(groupID: id) { path.append(.plug($0)) }
                case .plug(let id):
                    if let plug = hub.plug(id) { PlugDetailView(plug: plug) }
                }
            }
            .sheet(item: $creating) { group in
                GroupEditor(group: group, isNew: true)
            }
        }
    }
}

/// A group tile: icon, name, how many devices and how many are on, total
/// power. Lit while any plug in it is on.
private struct GroupCard: View {
    @Environment(PlugHub.self) private var hub
    let group: PlugGroup
    let open: () -> Void

    @State private var tick = 0

    var body: some View {
        let status = GroupStatus(group, hub: hub)
        let lit = status.anyOn
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top) {
                Image(systemName: PlugIcon.symbol(group.icon, on: lit))
                    .font(.title2)
                    .foregroundStyle(lit ? .yellow : .secondary)
                    .contentTransition(.symbolEffect(.replace))
                    .frame(width: 44, height: 44)
                    .background(lit ? Color.yellow.opacity(0.18) : Color(.tertiarySystemFill), in: Circle())
                Spacer()
                if let watts = status.wattsText {
                    Text(watts)
                        .font(.subheadline.weight(.semibold))
                        .monospacedDigit()
                        .contentTransition(.numericText())
                        .foregroundStyle(lit ? .primary : .secondary)
                }
            }
            Spacer(minLength: 0)
            VStack(alignment: .leading, spacing: 2) {
                Text(group.name.isEmpty ? "Untitled" : group.name)
                    .font(.headline)
                    .lineLimit(1)
                Text(status.count == 0 ? status.stateText : status.devicesText + " · " + status.stateText)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                OnDots(status: status)
                    .padding(.top, 4)
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, minHeight: 150, alignment: .leading)
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .stroke(lit ? Color.yellow.opacity(0.6) : .clear, lineWidth: 1.5)
        }
        .contentShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
        .onTapGesture {
            tick += 1
            Task { await status.toggle() }
        }
        .onLongPressGesture(minimumDuration: 0.4) {
            open()
        }
        .sensoryFeedback(.selection, trigger: tick)
        .opacity(status.count > 0 && status.reachable.isEmpty ? 0.6 : 1)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
        .accessibilityHint("Switches the group. Touch and hold to open it.")
        .accessibilityAction(named: "Open group", open)
    }
}

/// One dot per device: yellow on, grey off, hollow out of range.
private struct OnDots: View {
    let status: GroupStatus

    var body: some View {
        HStack(spacing: 4) {
            ForEach(status.plugs.prefix(12)) { p in
                if !p.isConnected {
                    Circle().stroke(.secondary.opacity(0.5), lineWidth: 1).frame(width: 7, height: 7)
                } else {
                    Circle().fill(p.isOn ? Color.yellow : Color.secondary.opacity(0.35)).frame(width: 7, height: 7)
                }
            }
        }
        .accessibilityHidden(true)
    }
}

/// Inside a group: switch all, its devices (same rows as the Devices tab),
/// and Edit.
struct GroupDetailView: View {
    @Environment(PlugHub.self) private var hub
    @Environment(GroupStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    let groupID: UUID
    let openPlug: (UUID) -> Void
    @State private var editing = false
    @State private var editingSchedule: EditableSchedule?
    @State private var addingSchedule = false

    var body: some View {
        if let group = store.group(groupID) {
            let status = GroupStatus(group, hub: hub)
            List {
                Section {
                    HStack(spacing: 14) {
                        Image(systemName: PlugIcon.symbol(group.icon, on: status.anyOn))
                            .font(.title)
                            .foregroundStyle(status.anyOn ? .yellow : .secondary)
                            .frame(width: 56, height: 56)
                            .background(Color(.tertiarySystemFill), in: RoundedRectangle(cornerRadius: 14))
                        VStack(alignment: .leading, spacing: 2) {
                            Text(status.stateText).font(.headline)
                            Text([status.devicesText, status.wattsText].compactMap { $0 }.joined(separator: " · "))
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                                .monospacedDigit()
                        }
                    }
                    HStack {
                        Button {
                            Task { await status.setAll(true) }
                        } label: {
                            Label("All on", systemImage: "power")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(.yellow)
                        .foregroundStyle(.black)
                        Button {
                            Task { await status.setAll(false) }
                        } label: {
                            Label("All off", systemImage: "poweroff")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.bordered)
                    }
                    .disabled(status.reachable.isEmpty)
                    .controlSize(.large)
                }

                schedulesSection(group)

                Section("Devices") {
                    if status.plugs.isEmpty {
                        Button("Add devices") { editing = true }
                    }
                    ForEach(status.plugs) { plug in
                        PlugRow(plug: plug) { openPlug(plug.id) }
                    }
                }
            }
            .navigationTitle(group.name.isEmpty ? "Untitled" : group.name)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Edit") { editing = true }
                }
            }
            .sheet(isPresented: $editing) {
                GroupEditor(group: group, isNew: false) { dismiss() }
            }
            .sheet(item: $editingSchedule) { editable in
                ScheduleEditorView(records: editable.records,
                                   availableSlots: group.scheduleState.freeScheduleSlots + editable.records.count,
                                   isNew: false) { records in
                    store.replaceSchedule(in: groupID, editable.item, with: records)
                }
            }
            .sheet(isPresented: $addingSchedule) {
                ScheduleEditorView(records: DesiredSchedule.pair(startHour: 18, startMinute: 0,
                                                                 endHour: 22, endMinute: 0,
                                                                 days: Array(repeating: true, count: 7),
                                                                 enabled: true),
                                   availableSlots: group.scheduleState.freeScheduleSlots,
                                   isNew: true) { records in
                    store.replaceSchedule(in: groupID, nil, with: records)
                }
            }
        } else {
            ContentUnavailableView("Group deleted", systemImage: "trash")
        }
    }
}

extension GroupDetailView {
    /// The group's schedules. Once it has any, they replace each device's
    /// own schedules when the devices sync.
    private func schedulesSection(_ group: PlugGroup) -> some View {
        let state = group.scheduleState
        let ownCount = GroupStatus(group, hub: hub).plugs.filter { $0.ownScheduleCount > 0 }.count
        return Section {
            ForEach(Array(state.scheduleItems.enumerated()), id: \.offset) { _, item in
                let records = item.indices.map { state.schedules[$0] }
                Button {
                    editingSchedule = EditableSchedule(item: item, records: records)
                } label: {
                    ScheduleItemRow(records: records)
                }
                .tint(.primary)
                .swipeActions {
                    Button("Delete", role: .destructive) {
                        store.replaceSchedule(in: group.id, item, with: [])
                    }
                }
            }
            Button {
                addingSchedule = true
            } label: {
                Label("Add schedule", systemImage: "plus")
            }
            .disabled(state.freeScheduleSlots == 0)
        } header: {
            Text("Schedules")
        } footer: {
            if group.hasSchedules {
                Text("These replace each device's own schedules when it syncs. A device that leaves the group goes back to its own.")
            } else if ownCount > 0 {
                Text("Devices use their own schedules for now. Adding one here replaces them on every device in the group.")
            } else {
                Text("Schedules added here run on every device in the group.")
            }
        }
    }
}

/// Create or edit a group: name, icon, members, delete.
struct GroupEditor: View {
    @Environment(PlugHub.self) private var hub
    @Environment(GroupStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State var group: PlugGroup
    let isNew: Bool
    var onDelete: () -> Void = {}

    @State private var pickingIcon = false
    @State private var confirmingDelete = false

    /// The saved group (other than this one) the plug is in now.
    private func otherGroup(of plug: UUID) -> PlugGroup? {
        guard let g = store.group(containing: plug), g.id != group.id else { return nil }
        return g
    }
    @FocusState private var nameFocused: Bool

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    HStack(spacing: 14) {
                        Button {
                            pickingIcon = true
                        } label: {
                            Image(systemName: group.icon)
                                .font(.title2)
                                .frame(width: 48, height: 48)
                                .background(Color(.tertiarySystemFill), in: RoundedRectangle(cornerRadius: 12))
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Icon")
                        TextField("Group name", text: $group.name)
                            .font(.title3)
                            .focused($nameFocused)
                            .submitLabel(.done)
                    }
                }

                Section {
                    if hub.plugs.isEmpty {
                        Text("No devices found yet.").foregroundStyle(.secondary)
                    }
                    ForEach(hub.plugs) { plug in
                        let member = group.members.contains(plug.id)
                        Button {
                            if member {
                                group.members.removeAll { $0 == plug.id }
                            } else {
                                group.members.append(plug.id)
                            }
                        } label: {
                            HStack(spacing: 12) {
                                PlugIconView(symbol: plug.icon, isOn: plug.isOn)
                                    .frame(width: 28)
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(plug.name).foregroundStyle(.primary)
                                    if let other = otherGroup(of: plug.id) {
                                        Text(member ? "Moves from \(other.name)" : "In \(other.name)")
                                            .font(.caption)
                                            .foregroundStyle(member ? Color.orange : Color.secondary)
                                    } else {
                                        Text(plug.statusText).font(.caption).foregroundStyle(.secondary)
                                    }
                                }
                                Spacer()
                                Image(systemName: member ? "checkmark.circle.fill" : "circle")
                                    .font(.title3)
                                    .foregroundStyle(member ? Color.accentColor : Color.secondary.opacity(0.5))
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(member ? .isSelected : [])
                    }
                } header: {
                    Text("Devices")
                } footer: {
                    Text("A device is in one group at a time. Adding one that's in another group moves it here.")
                }

                if !isNew {
                    Section {
                        Button("Delete group", role: .destructive) { confirmingDelete = true }
                    }
                }
            }
            .navigationTitle(isNew ? "New group" : "Edit group")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(isNew ? "Add" : "Save") {
                        group.name = group.name.trimmingCharacters(in: .whitespaces)
                        store.save(group)
                        dismiss()
                    }
                    .disabled(group.name.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
            .sheet(isPresented: $pickingIcon) {
                PlugIconPicker(selected: group.icon, choices: PlugIcon.groupChoices) { group.icon = $0 }
            }
            .confirmationDialog("Delete \(group.name)?", isPresented: $confirmingDelete, titleVisibility: .visible) {
                Button("Delete group", role: .destructive) {
                    store.delete(group.id)
                    dismiss()
                    onDelete()
                }
            } message: {
                Text("The devices aren't changed.")
            }
            .onAppear { if isNew { nameFocused = true } }
        }
    }
}
