import SwiftUI

@main
struct SkydeckApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        MenuBarExtra("Skydeck", systemImage: "sparkles") {
            MenuBarContent(state: appDelegate.state)
        }
        .menuBarExtraStyle(.window)

    }
}
