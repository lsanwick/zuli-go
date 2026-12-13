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
        Section("Schedules (\(plug.desired.schedules.count)/\(zuliMaxSchedules))") {
            ForEach(Array(plug.desired.schedules.enumerated()), id: \.offset) { index, schedule in
                ScheduleRow(schedule: schedule)
                    .contentShape(Rectangle())
                    .onTapGesture { editing = EditableSchedule(index: index, schedule: schedule) }
                    .swipeActions {
                        Button("Delete", role: .destructive) {
                            plug.removeSchedule(at: index)
                        }
                    }
            }
            Button {
                showingAdd = true
            } label: {
                Label("Add schedule", systemImage: "plus")
            }
            .disabled(!plug.canAddSchedule)
        }
    }

    private func editSheet(for editable: EditableSchedule) -> some View {
        ScheduleEditorView(schedule: editable.schedule) { updated in
            plug.updateSchedule(at: editable.index, with: updated)
        }
    }

    private var addSheet: some View {
        ScheduleEditorView(schedule: DesiredSchedule(action: .off, hour: 8, minute: 0)) { added in
            plug.addSchedule(added)
        }
    }

    private var saveErrorAlert: Binding<Bool> {
        Binding(get: { saveError != nil }, set: { if !$0 { saveError = nil } })
    }
}

private struct ScheduleRow: View {
    let schedule: DesiredSchedule

    var body: some View {
        HStack {
            VStack(alignment: .leading) {
                Text(schedule.action == .on ? "On" : "Off")
                    .fontWeight(.medium)
                Text(String(format: "%02d:%02d", schedule.hour, schedule.minute))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Text(weekdaysLabel)
                .font(.caption)
                .foregroundStyle(.secondary)
            if !schedule.enabled {
                Text("Off")
                    .font(.caption2)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(.quaternary, in: Capsule())
            }
        }
    }

    private var weekdaysLabel: String {
        if schedule.allWeekdays { return "Every day" }
        let names = ["M", "T", "W", "T", "F", "S", "S"]
        let picked = schedule.weekdays.enumerated().compactMap { $0.element ? names[$0.offset] : nil }
        return picked.isEmpty ? "—" : picked.joined(separator: " ")
    }
}

/// Add/edit one schedule. `weekdays` stays Monday-first (index 0 = Monday).
private struct ScheduleEditorView: View {
    @Environment(\.dismiss) private var dismiss
    let schedule: DesiredSchedule
    let onSave: (DesiredSchedule) -> Void

    @State private var action: DesiredAction
    @State private var date: Date
    @State private var weekdays: [Bool]
    @State private var enabled: Bool
    @State private var validationError: String?

    init(schedule: DesiredSchedule, onSave: @escaping (DesiredSchedule) -> Void) {
        self.schedule = schedule
        self.onSave = onSave
        _action = State(initialValue: schedule.action)
        _date = State(initialValue: Self.date(from: schedule))
        _weekdays = State(initialValue: schedule.weekdays)
        _enabled = State(initialValue: schedule.enabled)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Action") {
                    Picker("When triggered", selection: $action) {
                        Text("Turn on").tag(DesiredAction.on)
                        Text("Turn off").tag(DesiredAction.off)
                    }
                    .pickerStyle(.segmented)
                }

                Section("Time") {
                    DatePicker("At", selection: $date, displayedComponents: .hourAndMinute)
                        .datePickerStyle(.wheel)
                        .labelsHidden()
                }

                Section("Days") {
                    HStack {
                        ForEach(0..<7, id: \.self) { i in
                            Button {
                                weekdays[i].toggle()
                            } label: {
                                Text(dayName(i))
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 8)
                                    .background(weekdays[i] ? Color.accentColor : Color(.systemGray5),
                                                in: RoundedRectangle(cornerRadius: 8))
                                    .foregroundStyle(weekdays[i] ? .white : .primary)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    Button(weekdays.allSatisfy(\.self) ? "Clear all" : "Select all") {
                        let all = weekdays.allSatisfy(\.self)
                        weekdays = Array(repeating: !all, count: 7)
                    }
                }

                Section {
                    Toggle("Enabled", isOn: $enabled)
                }
            }
            .navigationTitle("Schedule")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        let candidate = DesiredSchedule(
                            action: action,
                            hour: Calendar.current.component(.hour, from: date),
                            minute: Calendar.current.component(.minute, from: date),
                            second: 0,
                            weekdays: weekdays,
                            enabled: enabled)
                        do {
                            try candidate.validate()
                            onSave(candidate)
                            dismiss()
                        } catch {
                            validationError = (error as? LocalizedError)?.errorDescription
                                ?? String(describing: error)
                        }
                    }
                }
            }
            .alert("Invalid schedule", isPresented: Binding(
                get: { validationError != nil },
                set: { if !$0 { validationError = nil } }),
                   presenting: validationError) { _ in
                Button("OK", role: .cancel) { }
            } message: { message in
                Text(message)
            }
        }
    }

    private func dayName(_ index: Int) -> String {
        ["Mon", "Tue", "Wed", "Thu", "Fri", "Sat", "Sun"][index]
    }

    private static func date(from schedule: DesiredSchedule) -> Date {
        var comps = DateComponents()
        comps.hour = schedule.hour
        comps.minute = schedule.minute
        return Calendar.current.date(from: comps) ?? .now
    }
}

// Wrapper so a schedule being edited is a distinct sheet item (two identical
// schedules must still be separately editable).
private struct EditableSchedule: Identifiable {
    let id = UUID()
    let index: Int
    let schedule: DesiredSchedule
}