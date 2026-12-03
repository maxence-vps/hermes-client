import SwiftUI

@main
struct HermesApp: App {
    // Receives the push token and the notifications, and owns what every window shares: the link router and
    // the push registration.
    #if os(iOS)
        @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    #else
        @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    #endif

    var body: some Scene {
        WindowGroup {
            Group {
                if ApprovalPrototypeLaunch.isRequested {
                    ApprovalPrototypeView()
                } else {
                    ContentView()
                }
            }
                .environment(appDelegate.router)
                .environment(\.pushRegistration, appDelegate.push)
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
