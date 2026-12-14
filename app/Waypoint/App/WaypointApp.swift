import SwiftUI

@main
struct WaypointApp: App {
    // Swap StubLocationService for the Rust-backed implementation in phase 3.
    @State private var model = AppModel(service: StubLocationService())

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environment(model)
        }
    }
}
