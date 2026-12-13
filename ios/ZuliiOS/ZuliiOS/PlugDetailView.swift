import SwiftUI
import ZuliKit
import ZuliKitBLE

/// A plug's live controls. The hub keeps the plug connected, so this screen
/// opens instantly; it only raises the polling rate while visible.
struct PlugDetailView: View {
    @Environment(PlugHub.self) private var hub
    @Environment(\.dismiss) private var dismiss
    let plug: PlugModel
    @State private var confirmingForget = false

    /// Slider position while dragging; committed on release.
    @State private var sliderValue: Double?
    @State private var editingName = false
    @State private var draftName = ""
    @State private var choosingIcon = false
    @FocusState private var nameFieldFocused: Bool

    var body: some View {
        List {
            headerSection
            errorSection
            linkSection
            if !plug.isOutOfRange {
                controlSection
            }
            syncSection
            powerSection
            deviceSection
        }
        .navigationTitle(plug.name)
        .navigationBarTitleDisplayMode(.inline)
        .sheet(isPresented: $choosingIcon) {
            PlugIconPicker(selected: plug.icon) { plug.setIcon($0) }
        }
        .refreshable { await plug.refresh() }
        .sensoryFeedback(.success, trigger: plug.commandTick)
        .onAppear { plug.isFocused = true }
        .onDisappear { plug.isFocused = false }
    }

    private var connected: Bool { plug.isConnected }

    // MARK: Sections

    /// Icon (tap to change) and name with a pencil to edit it in place.
    private var headerSection: some View {
        Section {
            HStack(spacing: 14) {
                Button { choosingIcon = true } label: {
                    PlugIconView(symbol: plug.icon, isOn: plug.isOn)
                        .font(.system(size: 30))
                        .frame(width: 56, height: 56)
                        .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 14))
                        .overlay(alignment: .bottomTrailing) {
                            if plug.canEditLabels {
                                Image(systemName: "pencil.circle.fill")
                                    .font(.footnote)
                                    .foregroundStyle(.white, Color.accentColor)
                                    .offset(x: 4, y: 4)
                            }
                        }
                }
                .buttonStyle(.plain)
                .disabled(!plug.canEditLabels)
                .accessibilityLabel("Change icon")

                VStack(alignment: .leading, spacing: 2) {
                    if editingName {
                        TextField(plug.advertisement.name.isEmpty ? "Name" : plug.advertisement.name,
                                  text: $draftName)
                            .font(.title3.weight(.semibold))
                            .textInputAutocapitalization(.words)
                            .submitLabel(.done)
                            .focused($nameFieldFocused)
                            .onSubmit(commitName)
                    } else {
                        Text(plug.name)
                            .font(.title3.weight(.semibold))
                    }
                    HStack(spacing: 6) {
                        Text(plug.statusText)
                        if let watts = plug.wattsText {
                            Text("·")
                            Text(watts).monospacedDigit()
                        }
                    }
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                }

                Spacer(minLength: 0)

                Button {
                    if editingName {
                        commitName()
                    } else {
                        draftName = plug.customName
                        editingName = true
                        nameFieldFocused = true
                    }
                } label: {
                    Image(systemName: editingName ? "checkmark.circle.fill" : "pencil")
                        .font(.title3)
                }
                .buttonStyle(.borderless)
                .disabled(!plug.canEditLabels)
                .accessibilityLabel(editingName ? "Save name" : "Rename")
            }
            .padding(.vertical, 4)
        } footer: {
            if !plug.canEditLabels {
                Text("Name and icon can be set once the plug has connected.")
            }
        }
    }

    private func commitName() {
        plug.rename(to: draftName)
        editingName = false
        nameFieldFocused = false
    }

    @ViewBuilder
    private var errorSection: some View {
        if let error = plug.lastError {
            Section {
                Label(error, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.red)
                Button("Dismiss") { plug.lastError = nil }
            }
        }
    }

    @ViewBuilder
    private var linkSection: some View {
        switch plug.link {
        case .connected:
            EmptyView()
        case .connecting(let phase):
            Section {
                Label {
                    Text(phase)
                } icon: {
                    ProgressView()
                }
            }
        case .idle, .lost:
            Section {
                if plug.isOutOfRange {
                    Label {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Out of range")
                            if plug.lastSeen != .distantPast {
                                Text("Last seen \(plug.lastSeen.formatted(date: .abbreviated, time: .shortened))")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    } icon: {
                        Image(systemName: "wifi.slash")
                    }
                } else if case .lost(let reason) = plug.link {
                    Label(reason, systemImage: "bolt.horizontal.circle")
                        .foregroundStyle(.secondary)
                } else {
                    Label("Not connected", systemImage: "bolt.horizontal.circle")
                        .foregroundStyle(.secondary)
                }
                Button("Try to connect now") { hub.reconnect(plug) }
                Button("Forget this plug", role: .destructive) { confirmingForget = true }
            } footer: {
                Text(plug.isOutOfRange
                     ? "It will reconnect by itself when it's powered, in range, and not connected to another client."
                     : "Reconnects automatically when the plug is in range and not connected to another client.")
            }
            .confirmationDialog("Forget \(plug.name)?", isPresented: $confirmingForget, titleVisibility: .visible) {
                Button("Forget", role: .destructive) {
                    Task {
                        await hub.forget(plug)
                        dismiss()
                    }
                }
            } message: {
                Text("It's removed from the list. If the plug shows up again it's added back with its name, icon and schedules.")
            }
        }
    }

    private var controlSection: some View {
        Section("Control") {
            Toggle(isOn: Binding(
                get: { plug.isOn },
                set: { on in Task { await plug.setOn(on) } }
            )) {
                Label(plug.isOn ? "On" : "Off",
                      systemImage: PlugIcon.symbol(plug.icon, on: plug.isOn))
            }
            .disabled(!connected)

            if let mode = plug.deviceInfo.mode {
                Picker("Mode", selection: Binding(
                    get: { mode },
                    set: { m in Task { await plug.setMode(m) } }
                )) {
                    Text("Dimmable").tag(ZuliMode.dimmable)
                    Text("Appliance").tag(ZuliMode.appliance)
                }
                .disabled(!connected)
            }

            if plug.deviceInfo.mode != .appliance {
                VStack(alignment: .leading) {
                    let shown = Int(sliderValue ?? Double(plug.desired.brightness))
                    Text("Brightness \(shown)%")
                    Slider(
                        value: Binding(
                            get: { sliderValue ?? Double(plug.desired.brightness) },
                            set: { sliderValue = $0 }
                        ),
                        in: 1...100, step: 1
                    ) {
                        Text("Brightness")
                    } minimumValueLabel: {
                        Image(systemName: "sun.min")
                    } maximumValueLabel: {
                        Image(systemName: "sun.max")
                    } onEditingChanged: { editing in
                        guard !editing, let v = sliderValue else { return }
                        Task {
                            await plug.applyBrightness(Int(v))
                            sliderValue = nil
                        }
                    }
                    .disabled(!connected)
                }
            }
        }
    }

    @ViewBuilder
    private var powerSection: some View {
        if let p = plug.power {
            Section("Power") {
                LabeledContent("Power", value: formatPower(milliwatts: p.powerMW))
                LabeledContent("Current", value: String(format: "%.2f A", Double(p.currentMA) / 1000))
                LabeledContent("Power factor", value: String(format: "%.2f", Double(p.pfMilli) / 1000))
            }
        }
    }

    @ViewBuilder
    private var deviceSection: some View {
        Section("Device info") {
            if let serial = plug.serial {
                LabeledContent("Serial", value: serial)
            }
            if let fw = plug.deviceInfo.firmware {
                LabeledContent("Firmware", value: fw)
            }
            if let clock = plug.deviceInfo.clock {
                LabeledContent("Plug clock") {
                    Text(clock, format: .dateTime.weekday().hour().minute())
                }
            }
            if !plug.isOutOfRange {
                LabeledContent("Signal") {
                    SignalLabel(rssi: plug.rssi)
                }
            }
        }
    }

    private var syncSection: some View {
        Section {
            NavigationLink {
                SettingsView(plug: plug)
            } label: {
                let n = plug.groupSchedules == nil ? plug.scheduleItems.count : plug.effectiveScheduleCount
                LabeledContent("Schedules & settings",
                               value: "\(n) schedule\(n == 1 ? "" : "s")"
                                   + (plug.groupSchedules.map { " · \($0.groupName)" } ?? ""))
            }
            .disabled(plug.serial == nil)

            HStack {
                syncStatus
                Spacer()
                Button("Sync now") { Task { await plug.sync() } }
                    .disabled(!connected || plug.isSyncing)
            }
        } header: {
            Text("Schedules")
        } footer: {
            Text("Schedules run on the plug itself. Sync restores them (and the clock) after the plug loses power.")
        }
    }

    @ViewBuilder
    private var syncStatus: some View {
        if plug.isSyncing {
            Label("Syncing…", systemImage: "arrow.triangle.2.circlepath")
        } else if let report = plug.lastSync {
            if report.isEmpty {
                Label("In sync", systemImage: "checkmark.circle")
                    .foregroundStyle(.green)
            } else {
                Label(describe(report), systemImage: "checkmark.circle")
                    .foregroundStyle(.green)
            }
        } else {
            Label("Not synced yet", systemImage: "circle.dashed")
                .foregroundStyle(.secondary)
        }
    }

    private func describe(_ r: SyncReport) -> String {
        var parts: [String] = []
        if !r.schedulesAdded.isEmpty { parts.append("+\(r.schedulesAdded.count) schedule") }
        if !r.schedulesRemoved.isEmpty { parts.append("−\(r.schedulesRemoved.count) schedule") }
        if r.clockSet { parts.append("clock set") }
        if r.brightnessSet >= 0 { parts.append("brightness \(r.brightnessSet)%") }
        return "Synced: " + parts.joined(separator: ", ")
    }
}
