import SwiftUI

@main
struct HermesApp: App {
    var body: some Scene {
        WindowGroup {
            Group {
                if DictationPrototypeLaunch.isRequested {
                    DictationPrototypeView()
                } else {
                    ContentView()
                }
            }
                // The app is designed for a dark background (the icon and accent colour are tuned for it).
                .preferredColorScheme(.dark)
                // macOS: a `hermes://` link (the widget) goes to the open window instead of opening a new one.
                .handlesExternalEvents(preferring: ["*"], allowing: ["*"])
        }
        .handlesExternalEvents(matching: ["*"])
        .commands {
            NewConversationCommand()
        }
    }
}
