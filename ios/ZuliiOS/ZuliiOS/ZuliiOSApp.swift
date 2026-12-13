import SwiftUI

@main
struct ZuliiOSApp: App {
    @State private var hub = PlugHub()
    @State private var groups = GroupStore()
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environment(hub)
                .environment(groups)
                .onChange(of: hub.demoMode, initial: true) { _, on in
                    if on { groups.addDemoGroups() } else { groups.removeDemoGroups() }
                }
        }
        .onChange(of: scenePhase, initial: true) { _, phase in
            switch phase {
            case .active:
                hub.activate()
            case .background:
                // Release the plugs: they keep running their own schedules,
                // and other BLE clients can reach them.
                Task { await hub.deactivate() }
            default:
                break // .inactive (app switcher, alerts): keep links up
            }
        }
    }
}
