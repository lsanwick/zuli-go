import SwiftUI
import ZuliKit
import ZuliKitBLE

/// Desired-state editor: schedules + configured brightness + clock policy.
/// Saving stores per-serial and syncs to the connected plug.
struct SettingsView: View {
    let plug: PlugModel
    @Environment(\.dismiss) private var dismiss

    @State private var editing: EditableSchedule?
    @State private var showingAdd = false
    @State private var saveError: String?
    @State private var saved = false

    var body: some View {
        settingsList
            .navigationTitle("Schedules & settings")
            .navigationBarBackButtonHidden(plug.hasUnsavedChanges)
            .toolbar {
                if plug.hasUnsavedChanges {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Discard") {
                            plug.discardDesiredEdits()
                            dismiss()
                        }
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Save") { save() }
                            .fontWeight(.semibold)
                    }
                }
            }
            .sheet(item: $editing) { editable in
                editSheet(for: editable)
            }
            .sheet(isPresented: $showingAdd) {
                addSheet
            }
            .alert("Could not save", isPresented: saveErrorAlert, presenting: saveError) { _ in
                Button("OK", role: .cancel) { }
            } message: { message in
                Text(message)
            }
            .onDisappear {
                // Leaving without saving (e.g. swipe back) drops the edits.
                if !saved { plug.discardDesiredEdits() }
            }
    }

    /// Saves on the phone and returns immediately; the plug syncs in the
    /// background (status shows on the plug screen).
    private func save() {
        do {
            try plug.saveDesired()
            saved = true
            dismiss()
        } catch {
            saveError = PlugHub.describe(error)
        }
    }

    private var settingsList: some View {
        List {
            schedulesSection
            Section {
                Stepper("Brightness when turned on: \(plug.desired.brightness)%",
                        value: brightnessBinding, in: 1...100, step: 5)
            } header: {
                Text("Power")
            }
            Section {
                Toggle("Set plug clock from phone", isOn: clockSyncBinding)
            } header: {
                Text("Clock")
            } footer: {
                Text("The plug forgets the time when it loses power; schedules need a correct clock.")
            }
        }
    }

    private var brightnessBinding: Binding<Int> {
        Binding(get: { plug.desired.brightness },
                set: { plug.setConfiguredBrightness($0) })
    }

    private var clockSyncBinding: Binding<Bool> {
        Binding(get: { plug.desired.clockSync },
                set: { plug.setClockSync($0) })
    }

    @ViewBuilder
    private var schedulesSection: some View {
        if let group = plug.groupSchedules {
            groupSchedulesSection(group)
        } else {
            ownSchedulesSection
        }
    }

    /// Read-only: the group's schedules are what the plug runs.
    private func groupSchedulesSection(_ group: GroupSchedules) -> some View {
        let state = DesiredState(schedules: group.schedules, brightness: 100, clockSync: true)
        return Section {
            ForEach(Array(state.scheduleItems.enumerated()), id: \.offset) { _, item in
                ScheduleItemRow(records: item.indices.map { state.schedules[$0] })
            }
        } header: {
            Text("Schedules from \(group.groupName)")
        } footer: {
            let own = plug.ownScheduleCount
            Text("Set on the group, and they replace this plug's own schedules. "
                 + (own > 0 ? "Its own \(own == 1 ? "schedule comes" : "\(own) schedules come") back if it leaves the group."
                            : "Edit them on the group."))
        }
    }

    @ViewBuilder
    private var ownSchedulesSection: some View {
        Section {
            ForEach(Array(plug.scheduleItems.enumerated()), id: \.offset) { _, item in
                Button {
                    editing = EditableSchedule(item: item, records: item.indices.map { plug.desired.schedules[$0] })
                } label: {
                    ScheduleItemRow(records: item.indices.map { plug.desired.schedules[$0] })
                }
                .tint(.primary)
                .swipeActions {
                    Button("Delete", role: .destructive) {
                        plug.replaceSchedule(item, with: [])
                    }
                }
            }
            Button {
                showingAdd = true
            } label: {
                Label("Add schedule", systemImage: "plus")
            }
            .disabled(plug.freeScheduleSlots == 0)
        } header: {
            Text("Schedules")
        } footer: {
            Text("The plug holds \(zuliMaxSchedules) timers; an on/off schedule uses two. \(plug.freeScheduleSlots) free.")
        }
    }

    private func editSheet(for editable: EditableSchedule) -> some View {
        ScheduleEditorView(records: editable.records,
                           availableSlots: plug.freeScheduleSlots + editable.records.count,
                           isNew: false) { records in
            plug.replaceSchedule(editable.item, with: records)
        }
    }

    private var addSheet: some View {
        ScheduleEditorView(records: DesiredSchedule.pair(startHour: 18, startMinute: 0,
                                                         endHour: 22, endMinute: 0,
                                                         days: Array(repeating: true, count: 7),
                                                         enabled: true),
                           availableSlots: plug.freeScheduleSlots,
                           isNew: true) { records in
            plug.replaceSchedule(nil, with: records)
        }
    }

    private var saveErrorAlert: Binding<Bool> {
        Binding(get: { saveError != nil }, set: { if !$0 { saveError = nil } })
    }
}

/// One row: "18:00 – 22:00" for a pair, "On at 07:00" for a single.
struct ScheduleItemRow: View {
    let records: [DesiredSchedule]

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: symbol)
                .foregroundStyle(enabled ? Color.accentColor : .secondary)
                .frame(width: 24)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .fontWeight(.medium)
                    .monospacedDigit()
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            if !enabled {
                Text("Paused")
                    .font(.caption2)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(.quaternary, in: Capsule())
            }
        }
        .opacity(enabled ? 1 : 0.6)
    }

    private var first: DesiredSchedule { records[0] }
    private var enabled: Bool { records.allSatisfy(\.enabled) }
    private var isPair: Bool { records.count == 2 }

    private var symbol: String {
        if isPair { return "clock" }
        return first.action == .on ? "power.circle.fill" : "power.circle"
    }

    private var title: String {
        if isPair {
            return "\(hhmm(first)) – \(hhmm(records[1]))"
        }
        return (first.action == .on ? "On at " : "Off at ") + hhmm(first)
    }

    private var subtitle: String {
        let kind: String
        if isPair {
            kind = first.endsNextDay(records[1]) ? "Overnight" : "On, then off"
        } else {
            kind = first.action == .on ? "Only turns on" : "Only turns off"
        }
        return kind + " · " + daysLabel(first.weekdays)
    }
}

/// Time of day in the phone's format (e.g. "6:00 PM" or "18:00").
func hhmm(_ s: DesiredSchedule) -> String {
    let d = Calendar.current.date(bySettingHour: s.hour, minute: s.minute, second: 0, of: .now) ?? .now
    return d.formatted(date: .omitted, time: .shortened)
}

/// "Every day", "Weekdays", "Weekends" or "Mon Wed Fri".
func daysLabel(_ days: [Bool]) -> String {
    let weekdays = [true, true, true, true, true, false, false]
    let weekends = [false, false, false, false, false, true, true]
    if days.allSatisfy(\.self) { return "Every day" }
    if days == weekdays { return "Weekdays" }
    if days == weekends { return "Weekends" }
    let names = ["Mon", "Tue", "Wed", "Thu", "Fri", "Sat", "Sun"]
    let picked = days.enumerated().compactMap { $0.element ? names[$0.offset] : nil }
    return picked.isEmpty ? "No days" : picked.joined(separator: " ")
}

/// Add/edit a schedule: an on/off window by default, or a lone on or off
/// timer. Days stay Monday-first (index 0 = Monday) and are the *start*
/// days; an overnight window's off timer moves to the following days.
struct ScheduleEditorView: View {
    enum Kind: String, CaseIterable, Identifiable {
        case window = "On & off"
        case onOnly = "Only on"
        case offOnly = "Only off"
        var id: String { rawValue }
    }

    @Environment(\.dismiss) private var dismiss
    let availableSlots: Int
    let isNew: Bool
    let onSave: ([DesiredSchedule]) -> Void

    @State private var kind: Kind
    @State private var start: Date
    @State private var end: Date
    @State private var days: [Bool]
    @State private var enabled: Bool

    init(records: [DesiredSchedule], availableSlots: Int, isNew: Bool,
         onSave: @escaping ([DesiredSchedule]) -> Void) {
        self.availableSlots = availableSlots
        self.isNew = isNew
        self.onSave = onSave
        let first = records.first ?? DesiredSchedule(action: .on, hour: 18, minute: 0)
        let kind: Kind = records.count == 2 ? .window : (first.action == .on ? .onOnly : .offOnly)
        _kind = State(initialValue: kind)
        _start = State(initialValue: Self.date(first))
        // A lone timer gets a sensible end if it's switched to a window.
        _end = State(initialValue: records.count == 2
                     ? Self.date(records[1])
                     : Self.date(first).addingTimeInterval(4 * 3600))
        _days = State(initialValue: first.weekdays)
        _enabled = State(initialValue: records.allSatisfy(\.enabled))
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Picker("Type", selection: $kind) {
                        ForEach(Kind.allCases) { k in
                            Text(k.rawValue).tag(k)
                                .disabled(k == .window && availableSlots < 2)
                        }
                    }
                    .pickerStyle(.segmented)
                    .listRowBackground(Color.clear)
                    .listRowInsets(EdgeInsets())
                }

                Section {
                    switch kind {
                    case .window:
                        DatePicker("Turn on", selection: $start, displayedComponents: .hourAndMinute)
                        DatePicker("Turn off", selection: $end, displayedComponents: .hourAndMinute)
                    case .onOnly:
                        DatePicker("Turn on", selection: $start, displayedComponents: .hourAndMinute)
                    case .offOnly:
                        DatePicker("Turn off", selection: $start, displayedComponents: .hourAndMinute)
                    }
                } footer: {
                    Text(timeFooter)
                }

                Section("Days") {
                    DayPicker(days: $days)
                    HStack {
                        preset("Every day", Array(repeating: true, count: 7))
                        preset("Weekdays", [true, true, true, true, true, false, false])
                        preset("Weekends", [false, false, false, false, false, true, true])
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }

                Section {
                    Toggle("Active", isOn: $enabled)
                } footer: {
                    Text("Paused schedules stay saved but don't run.")
                }
            }
            .navigationTitle(isNew ? "New schedule" : "Edit schedule")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(isNew ? "Add" : "Done") {
                        onSave(records)
                        dismiss()
                    }
                    .disabled(problem != nil)
                }
                if !isNew {
                    ToolbarItem(placement: .bottomBar) {
                        Button("Delete schedule", role: .destructive) {
                            onSave([])
                            dismiss()
                        }
                        .tint(.red)
                    }
                }
            }
        }
    }

    private func preset(_ title: String, _ value: [Bool]) -> some View {
        Button(title) { days = value }
            .frame(maxWidth: .infinity)
    }

    private var startComps: (Int, Int) { Self.hm(start) }
    private var endComps: (Int, Int) { Self.hm(end) }

    private var records: [DesiredSchedule] {
        let (sh, sm) = startComps
        switch kind {
        case .window:
            let (eh, em) = endComps
            return DesiredSchedule.pair(startHour: sh, startMinute: sm, endHour: eh, endMinute: em,
                                        days: days, enabled: enabled)
        case .onOnly, .offOnly:
            return [DesiredSchedule(action: kind == .onOnly ? .on : .off, hour: sh, minute: sm,
                                    second: 0, weekdays: days, enabled: enabled)]
        }
    }

    /// Why the schedule can't be saved, if anything.
    private var problem: String? {
        if !days.contains(true) { return "Pick at least one day." }
        if kind == .window && startComps == endComps { return "On and off times must differ." }
        if kind == .window && availableSlots < 2 { return "Not enough free timers for an on/off schedule." }
        return nil
    }

    private var timeFooter: String {
        if let problem { return problem }
        switch kind {
        case .window:
            let (sh, sm) = startComps, (eh, em) = endComps
            let mins = ((eh * 60 + em) - (sh * 60 + sm) + 1440) % 1440
            let length = mins % 60 == 0 ? "\(mins / 60) h" : "\(mins / 60) h \(mins % 60) min"
            let overnight = (eh * 60 + em) <= (sh * 60 + sm)
            return overnight
                ? "On for \(length), ending the next morning."
                : "On for \(length)."
        case .onOnly: return "Turns the plug on; it stays on until something turns it off."
        case .offOnly: return "Turns the plug off, e.g. as a nightly safety net."
        }
    }

    private static func hm(_ d: Date) -> (Int, Int) {
        let c = Calendar.current.dateComponents([.hour, .minute], from: d)
        return (c.hour ?? 0, c.minute ?? 0)
    }

    private static func date(_ s: DesiredSchedule) -> Date {
        Calendar.current.date(bySettingHour: s.hour, minute: s.minute, second: 0, of: .now) ?? .now
    }
}

/// Seven round day toggles, Monday first.
private struct DayPicker: View {
    @Binding var days: [Bool]

    var body: some View {
        HStack(spacing: 6) {
            ForEach(0..<7, id: \.self) { i in
                Button {
                    days[i].toggle()
                } label: {
                    Text(["M", "T", "W", "T", "F", "S", "S"][i])
                        .font(.subheadline.weight(.semibold))
                        .frame(maxWidth: .infinity, minHeight: 36)
                        .background(days[i] ? Color.accentColor : Color(.systemGray5), in: Circle())
                        .foregroundStyle(days[i] ? .white : .primary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(["Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday", "Sunday"][i])
                .accessibilityAddTraits(days[i] ? .isSelected : [])
            }
        }
        .padding(.vertical, 4)
    }
}

// Sheet item for the schedule being edited.
struct EditableSchedule: Identifiable {
    let id = UUID()
    let item: ScheduleItem
    let records: [DesiredSchedule]
}
