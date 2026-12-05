import SwiftUI

@main
struct ImmichHubApp: App {
    @StateObject private var settings = HubSettings()

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(settings)
        }
    }
}
