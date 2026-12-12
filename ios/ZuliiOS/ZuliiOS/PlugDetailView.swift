import SwiftUI
import ZuliKit
import ZuliKitBLE

struct PlugDetailView: View {
    @Environment(PlugController.self) private var controller
    let plug: DiscoveredPlug

    var body: some View {
        List {
            errorSection
            statusSection
            controlSection
            powerSection
            syncSection
        }
        .navigationTitle(serialTitle)
        .task(id: plug.id) {
            // connect() is idempotent-ish; only connect when idle.
            if controller.connectionState == .idle {
                await controller.connect(plug)
            }
        }
        .onDisappear {
            Task { await controller.disconnect() }
        }
    }

    private var serialTitle: String {
        if let serial = controller.serial { return serial }
        if controller.lastError != nil { return "Not connected" }
        return controller.connectPhase ?? "Connecting…"
    }

    // MARK: Sections

    @ViewBuilder
    private var errorSection: some View {
        if let error = controller.lastError {
            Section {
                Label(error, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.red)
                Button("Retry") {
                    Task { await controller.connect(plug) }
                }
                Button("Done", role: .cancel) {
                    controller.clearError()
                }
            }
        }
    }

    private var statusSection: some View {
        Section("Status") {
            switch controller.connectionState {
            case .idle:
                Label("Disconnected", systemImage: "circle")
            case .connecting:
                Label(controller.connectPhase ?? "Connecting…",
                      systemImage: "antenna.radiowaves.left.and.right")
            case .syncing:
                Label(controller.connectPhase ?? "Syncing…",
                      systemImage: "arrow.triangle.2.circlepath")
            case .connected:
                if let r = controller.reading {
                    LabeledContent("Plug", value: r.on ? "On" : "Off")
                    LabeledContent("Brightness", value: "\(r.currentBrightness)%")
                } else {
                    ProgressView("Waiting for reading…")
                }
            case .lost(let reason):
                Label("Connection lost: \(reason)", systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.red)
            }
        }
    }

    private var controlSection: some View {
        Section("Control") {
            let isOn = controller.reading?.on ?? false
            Toggle("Power", isOn: Binding(
                get: { isOn },
                set: { newValue in Task { await controller.setOn(newValue) } }
            ))
            .disabled(!connectedReady)

            if controller.reading != nil {
                VStack(alignment: .leading) {
                    Text("Configured brightness: \(controller.desired.brightness)%")
                    Slider(
                        value: Binding(
                            get: { Double(controller.desired.brightness) },
                            set: { controller.setConfiguredBrightness(Int($0)) }
                        ),
                        in: 1...100, step: 1
                    ) {
                        Text("Brightness")
                    } minimumValueLabel: {
                        Image(systemName: "lightbulb")
                    } maximumValueLabel: {
                        Image(systemName: "lightbulb.max")
                    }
                    .disabled(!connectedReady)
                }
            }
        }
    }

    @ViewBuilder
    private var powerSection: some View {
        if let p = controller.power {
            Section("Power") {
                LabeledContent("Current", value: String(format: "%.2f A", Double(p.currentMA) / 1000))
                LabeledContent("Power", value: String(format: "%.1f W", Double(p.powerMW) / 1000))
                LabeledContent("Power factor", value: String(format: "%.2f", Double(p.pfMilli) / 1000))
            }
        }
    }

    private var syncSection: some View {
        Section("Sync") {
            Button("Sync now") {
                Task { await controller.syncNow() }
            }
            .disabled(!connectedReady)

            if let report = controller.lastSync {
                if report.isEmpty {
                    Label("In sync", systemImage: "checkmark.circle")
                } else {
                    if !report.schedulesAdded.isEmpty {
                        Text("Added \(report.schedulesAdded.count) schedule(s)")
                    }
                    if !report.schedulesRemoved.isEmpty {
                        Text("Removed \(report.schedulesRemoved.count) schedule(s)")
                    }
                    if report.clockSet {
                        Text("Clock set")
                    }
                    if report.brightnessSet >= 0 {
                        Text("Brightness set to \(report.brightnessSet)%")
                    }
                }
            }

            NavigationLink("Schedules & settings") {
                SettingsView()
            }
            .disabled(!connectedReady)
        }
    }

    private var connectedReady: Bool {
        controller.connectionState == .connected
    }
}