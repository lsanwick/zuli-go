import SwiftUI
import ZuliKit
import ZuliKitBLE

/// Desired-state editor: schedules + configured brightness + clock policy.
/// Saving stores per-serial and syncs to the connected plug.
struct SettingsView: View {
    @Environment(PlugController.self) private var controller
    @Environment(\.dismiss) private var dismiss

    @State private var editing: EditableSchedule?
    @State private var showingAdd = false
    @State private var saveError: String?

    var body: some View {
        settingsList
            .navigationTitle("Settings")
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
    }

    private var settingsList: some View {
        List {
            schedulesSection
            Section("Power") {
                Stepper("Configured brightness: \(controller.desired.brightness)%",
                        value: brightnessBinding, in: 0...100)
            }
            Section("Clock") {
                Toggle("Set plug clock from phone on sync", isOn: clockSyncBinding)
            }
            Section {
                Button("Save & sync") {
                    Task {
                        do {
                            try await controller.saveDesired()
                            dismiss()
                        } catch {
                            saveError = PlugController.describe(error)
                        }
                    }
                }
            }
        }
    }

    private var brightnessBinding: Binding<Int> {
        Binding(get: { controller.desired.brightness },
                set: { controller.setConfiguredBrightness($0) })
    }

    private var clockSyncBinding: Binding<Bool> {
        Binding(get: { controller.desired.clockSync },
                set: { controller.setClockSync($0) })
    }

    @ViewBuilder
    private var schedulesSection: some View {
        Section("Schedules (\(controller.desired.schedules.count)/\(zuliMaxSchedules))") {
            ForEach(Array(controller.desired.schedules.enumerated()), id: \.offset) { _, schedule in
                ScheduleRow(schedule: schedule)
                    .contentShape(Rectangle())
                    .onTapGesture { editing = EditableSchedule(schedule: schedule) }
                    .swipeActions {
                        Button("Delete", role: .destructive) {
                            controller.removeSchedule(schedule)
                        }
                    }
            }
            Button {
                showingAdd = true
            } label: {
                Label("Add schedule", systemImage: "plus")
            }
            .disabled(!controller.canAddSchedule)
        }
    }

    private func editSheet(for editable: EditableSchedule) -> some View {
        ScheduleEditorView(schedule: editable.schedule) { updated in
            controller.updateSchedule(editable.schedule, with: updated)
        }
    }

    private var addSheet: some View {
        ScheduleEditorView(schedule: DesiredSchedule(action: .off, hour: 8, minute: 0)) { added in
            controller.addSchedule(added)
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
            .navigationTitle(schedule.action == .on ? "Edit — on" : "Edit — off")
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
            .alert("Invalid schedule", isPresented: .constant(validationError != nil),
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
    let schedule: DesiredSchedule
}