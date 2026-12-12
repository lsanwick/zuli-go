import SwiftUI

@main
struct ZuliiOSApp: App {
    @State private var controller = PlugController()

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environment(controller)
        }
    }
}