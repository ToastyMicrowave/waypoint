import SwiftUI

@main
struct WaypointApp: App {
    @State private var model = AppModel(service: RustLocationService(endpoint: AppFiles.endpoint))

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environment(model)
        }
    }
}
