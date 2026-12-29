import SwiftUI

@main
struct PillarMacApp: App {
    var body: some Scene {
        // One window, never a second copy. Closing it quits the app, as macOS does for an app with a single window.
        Window("Pillar", id: "main") {
            MainWindowView()
        }
        .defaultSize(width: 1100, height: 720)
    }
}
