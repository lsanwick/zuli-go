import SwiftUI
import ZuliKitBLE

struct ContentView: View {
    @Environment(PlugController.self) private var controller
    @State private var selected: DiscoveredPlug?

    var body: some View {
        NavigationStack {
            list
                .navigationTitle("Zuli")
                .toolbar {
                    ToolbarItem(placement: .topBarTrailing) {
                        scanToggle
                    }
                }
                .navigationDestination(item: $selected) { plug in
                    PlugDetailView(plug: plug)
                }
                .alert("Bluetooth error", isPresented: .constant(controller.lastError != nil),
                       presenting: controller.lastError) { _ in
                    Button("OK") { controller.clearError() }
                } message: { message in
                    Text(message)
                }
        }
        .onAppear { controller.startScanning() }
        .onDisappear { controller.stopScanning() }
    }

    private var list: some View {
        Group {
            if controller.snapshot.isEmptyScanning {
                ContentUnavailableView.search(text: "Zuli Smartplug")
            } else {
                scanList
            }
        }
    }

    private var scanList: some View {
        List(controller.snapshot.plugs) { plug in
            Button {
                Task { await controller.connect(plug) }
                selected = plug
            } label: {
                PlugRow(plug: plug)
            }
            .disabled(controller.connectionState != .idle)
        }
    }

    private var scanToggle: some View {
        Button {
            if controller.isScanning {
                controller.stopScanning()
            } else {
                controller.startScanning()
            }
        } label: {
            Label(controller.isScanning ? "Stop scanning" : "Scan",
                  systemImage: controller.isScanning ? "stop.circle" : "antenna.radiowaves.left.and.right")
        }
        .disabled(controller.connectionState != .idle)
    }
}

private struct PlugRow: View {
    let plug: DiscoveredPlug

    var body: some View {
        HStack {
            Image(systemName: plug.isOn ? "lightbulb.fill" : "lightbulb")
                .foregroundStyle(plug.isOn ? .yellow : .secondary)
                .font(.title2)
            VStack(alignment: .leading) {
                Text(plug.advertisement.name.isEmpty ? "Zuli Smartplug" : plug.advertisement.name)
                Text("RSSI \(plug.advertisement.rssi) dBm")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            if plug.advertisement.available {
                Text(plug.isOn ? "On · \(plug.brightness)%" : "Off")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                Text("No advert data")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
            }
        }
    }
}