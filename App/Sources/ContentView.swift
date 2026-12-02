import HermesChat
import SwiftUI

/// Root view. First launch shows the settings alone. Once configured, the conversations, with the settings
/// one button away in the conversation list's toolbar.
struct ContentView: View {
    @State private var appState = AppState()
    @State private var voice = VoiceService()
    /// This window, for the link router.
    @State private var windowID = UUID()
    @Environment(AppLinkRouter.self) private var router

    var body: some View {
        Group {
            if let browser = appState.browser {
                ConversationsView(browser: browser, appState: appState)
            } else {
                SettingsView(appState: appState)
            }
        }
        .themed()
        .environment(\.voiceService, voice)
        // Tells the router which conversation this window shows, so that no banner announces it.
        .onAppear(perform: registerWindow)
        .onDisappear { router.unregisterWindow(windowID) }
    }

    private func registerWindow() {
        let appState = appState
        router.registerWindow(windowID) { appState.browser?.isOpen($0) == true }
    }
}
