import SwiftUI
import ZuliKit
import ZuliKitBLE

/// A plug's live controls. The hub keeps the plug connected, so this screen
/// opens instantly; it only raises the polling rate while visible.
struct PlugDetailView: View {
    @Environment(PlugHub.self) private var hub
    let plug: PlugModel

    /// Slider position while dragging; committed on release.
    @State private var sliderValue: Double?
    @State private var renaming = false
    @State private var newName = ""

    var body: some View {
        List {
            errorSection
            linkSection
            controlSection
            powerSection
            deviceSection
            syncSection
        }
        .navigationTitle(plug.name)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button("Rename") {
                    newName = plug.customName
                    renaming = true
                }
                .disabled(plug.serial == nil)
            }
        }
        .alert("Rename plug", isPresented: $renaming) {
            TextField("Name", text: $newName)
            Button("Save") { plug.rename(to: newName) }
            Button("Cancel", role: .cancel) { }
        }
        .refreshable { await plug.refresh() }
        .sensoryFeedback(.success, trigger: plug.commandTick)
        .onAppear { plug.isFocused = true }
        .onDisappear { plug.isFocused = false }
    }

    private var connected: Bool { plug.isConnected }

    // MARK: Sections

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
                if case .lost(let reason) = plug.link {
                    Label(reason, systemImage: "bolt.horizontal.circle")
                        .foregroundStyle(.secondary)
                } else {
                    Label("Not connected", systemImage: "bolt.horizontal.circle")
                        .foregroundStyle(.secondary)
                }
                Button("Reconnect now") { hub.reconnect(plug) }
            } footer: {
                Text("Reconnects automatically when the plug is in range and not connected to another client.")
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
                      systemImage: plug.isOn ? "lightbulb.fill" : "lightbulb")
            }
            .disabled(!connected)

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
                LabeledContent("Power", value: String(format: "%.1f W", Double(p.powerMW) / 1000))
                LabeledContent("Current", value: String(format: "%.2f A", Double(p.currentMA) / 1000))
                LabeledContent("Power factor", value: String(format: "%.2f", Double(p.pfMilli) / 1000))
            }
        }
    }

    @ViewBuilder
    private var deviceSection: some View {
        Section("Device") {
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
            LabeledContent("Signal", value: "\(plug.advertisement.rssi) dBm")
        }
    }

    private var syncSection: some View {
        Section {
            NavigationLink {
                SettingsView(plug: plug)
            } label: {
                LabeledContent("Schedules & settings",
                               value: "\(plug.desired.schedules.count) schedule\(plug.desired.schedules.count == 1 ? "" : "s")")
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
