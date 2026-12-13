import SwiftUI
import ZuliKitBLE

struct ContentView: View {
    @Environment(PlugHub.self) private var hub
    @State private var path: [UUID] = []
    @State private var showingHelp = false

    var body: some View {
        NavigationStack(path: $path) {
            content
                .navigationTitle("Zuli")
                .toolbar {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button("How it works", systemImage: "info.circle") {
                            showingHelp = true
                        }
                    }
                }
                .sheet(isPresented: $showingHelp) {
                    HelpView()
                }
                .navigationDestination(for: UUID.self) { id in
                    if let plug = hub.plug(id) {
                        PlugDetailView(plug: plug)
                    }
                }
        }
    }

    @ViewBuilder
    private var content: some View {
        if hub.plugs.isEmpty {
            emptyState
        } else {
            List {
                Section {
                    ForEach(hub.plugs) { plug in
                        PlugRow(plug: plug) {
                            path.append(plug.id)
                        }
                        .swipeActions {
                            if !plug.isConnected {
                                Button("Forget", role: .destructive) {
                                    Task { await hub.forget(plug) }
                                }
                            }
                        }
                    }
                    // Long-press a row and drag to reorder.
                    .onMove { hub.move(from: $0, to: $1) }
                } footer: {
                    footer
                }
            }
        }
    }

    @ViewBuilder
    private var footer: some View {
        switch hub.scannerState {
        case .poweredOff: Text("Bluetooth is off.")
        case .unauthorized: Text("Bluetooth access is off for ZuliiOS in Settings.")
        default: EmptyView()
        }
    }

    @ViewBuilder
    private var emptyState: some View {
        switch hub.scannerState {
        case .unauthorized:
            ContentUnavailableView {
                Label("Bluetooth access needed", systemImage: "lock.shield")
            } description: {
                Text("Allow Bluetooth for ZuliiOS in Settings to find your plugs.")
            } actions: {
                Button("Open Settings") {
                    if let url = URL(string: UIApplication.openSettingsURLString) {
                        UIApplication.shared.open(url)
                    }
                }
            }
        case .poweredOff:
            ContentUnavailableView("Bluetooth is off",
                                   systemImage: "antenna.radiowaves.left.and.right.slash",
                                   description: Text("Turn on Bluetooth to find your plugs."))
        case .unsupported:
            ContentUnavailableView("Bluetooth unavailable",
                                   systemImage: "exclamationmark.triangle",
                                   description: Text("This device can't use Bluetooth LE. (The simulator has no Bluetooth.)"))
        default:
            ContentUnavailableView {
                Label("Looking for plugs…", systemImage: "magnifyingglass")
            } description: {
                Text("Plugs only advertise while nothing else is connected to them. Stop zuliserver or other BLE clients if a plug is missing.")
            }
        }
    }
}

/// One plug: tap the row to open it, flip the switch to toggle it in place.
private struct PlugRow: View {
    let plug: PlugModel
    let open: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            Button(action: open) {
                HStack(spacing: 12) {
                    PlugIconView(symbol: plug.icon, isOn: plug.isOn)
                        .font(.title2)
                        .frame(width: 32)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(plug.name)
                            .foregroundStyle(.primary)
                        HStack(spacing: 4) {
                            linkDot
                            Text(plug.statusText)
                            if let watts = plug.wattsText {
                                Text("·")
                                Text(watts)
                                    .monospacedDigit()
                                    .contentTransition(.numericText())
                            }
                            Spacer(minLength: 4)
                            if !plug.isOutOfRange {
                                SignalBars(rssi: plug.rssi, height: 12)
                            }
                        }
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Toggle("Power", isOn: Binding(
                get: { plug.isOn },
                set: { on in Task { await plug.setOn(on) } }))
                .labelsHidden()
                .disabled(!plug.isConnected)
                .opacity(plug.isOutOfRange ? 0 : 1)
        }
        .opacity(plug.isOutOfRange ? 0.55 : 1)
        .sensoryFeedback(.selection, trigger: plug.commandTick)
    }

    @ViewBuilder
    private var linkDot: some View {
        switch plug.link {
        case .connected:
            Circle().fill(.green).frame(width: 6, height: 6)
        case .connecting:
            ProgressView().controlSize(.mini)
        case .lost, .idle:
            Circle().fill(.secondary.opacity(0.5)).frame(width: 6, height: 6)
        }
    }
}
