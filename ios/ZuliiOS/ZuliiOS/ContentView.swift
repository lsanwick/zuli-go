import SwiftUI
import ZuliKitBLE

/// The app's two tabs: every device, and groups of them.
struct ContentView: View {
    @Environment(PlugHub.self) private var hub
    @Environment(GroupStore.self) private var groups
    @State private var tab = "groups"

    var body: some View {
        TabView(selection: $tab) {
            GroupsView()
                .tabItem { Label("Groups", systemImage: "square.grid.2x2") }
                .tag("groups")
            DevicesView()
                .tabItem { Label("Devices", systemImage: "powerplug") }
                .tag("devices")
        }
        // Group schedules replace their plugs' own; keep plugs told.
        .onChange(of: groups.groups, initial: true) { groups.applySchedules(to: hub) }
        .onChange(of: hub.plugs.map(\.id)) { groups.applySchedules(to: hub) }
    }
}

struct DevicesView: View {
    @Environment(PlugHub.self) private var hub
    @State private var path: [UUID] = []
    @State private var showingHelp = false

    var body: some View {
        NavigationStack(path: $path) {
            content
                .navigationTitle("Devices")
                .toolbar(.hidden, for: .navigationBar)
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
            VStack(spacing: 0) {
                header.padding(.horizontal, 20)
                emptyState
            }
            .background(Color(.systemGroupedBackground))
        } else {
            List {
                Section {
                    EmptyView()
                } header: {
                    header
                        .textCase(nil)
                        .foregroundStyle(.primary)
                        .listRowInsets(EdgeInsets(top: 0, leading: 4, bottom: 4, trailing: 0))
                }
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

    private var header: some View {
        ScreenHeader(title: "Devices") {
            Button("How it works", systemImage: "info.circle") {
                showingHelp = true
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
                Text("Allow Bluetooth for this app in Settings to find your plugs.")
            } actions: {
                Button("Open Settings") {
                    if let url = URL(string: UIApplication.openSettingsURLString) {
                        UIApplication.shared.open(url)
                    }
                }
                demoButton
            }
        case .poweredOff:
            ContentUnavailableView {
                Label("Bluetooth is off", systemImage: "antenna.radiowaves.left.and.right.slash")
            } description: {
                Text("Turn on Bluetooth to find your plugs.")
            } actions: {
                demoButton
            }
        case .unsupported:
            ContentUnavailableView {
                Label("Bluetooth unavailable", systemImage: "exclamationmark.triangle")
            } description: {
                Text("This device can't use Bluetooth LE.")
            } actions: {
                demoButton
            }
        default:
            ContentUnavailableView {
                Label("Looking for plugs…", systemImage: "magnifyingglass")
            } description: {
                Text("Plugs only advertise while nothing else is connected to them. If a plug is missing, disconnect it from any other app or device.")
            } actions: {
                demoButton
            }
        }
    }

    /// Made-up plugs, for trying the app without one.
    private var demoButton: some View {
        Button("Try demo plugs") { hub.demoMode = true }
            .buttonStyle(.bordered)
    }
}

/// Large screen title with its buttons on the same line (in place of the
/// navigation bar, which puts buttons on a row above a large title).
struct ScreenHeader<Trailing: View>: View {
    let title: String
    @ViewBuilder let trailing: Trailing

    var body: some View {
        HStack(alignment: .center) {
            Text(title)
                .font(.largeTitle.bold())
                .accessibilityAddTraits(.isHeader)
            Spacer()
            trailing
                .labelStyle(.iconOnly)
                .font(.title2)
                .buttonStyle(.borderless)
        }
        .padding(.top, 8)
    }
}

/// One plug: tap the row to open it, flip the switch to toggle it in place.
struct PlugRow: View {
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
