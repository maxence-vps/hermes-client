import HermesChat
import SwiftUI

/// Connection settings: instance URL, optional sidecar and API key. Shown alone on first launch, and as a sheet from
/// the conversation list, where `canCancel` adds a Cancel button.
struct SettingsView: View {
    let appState: AppState
    let canCancel: Bool
    @Environment(\.dismiss) private var dismiss
    @Environment(\.voiceService) private var voice
    @Environment(\.pushRegistration) private var push

    @State private var baseURL: String
    @State private var sidecarURL: String
    @State private var apiKey: String
    @State private var errorMessage: String?
    @State private var isTesting = false
    @State private var testReport: ConnectionTestReport?

    init(appState: AppState, canCancel: Bool = false) {
        self.appState = appState
        self.canCancel = canCancel
        _baseURL = State(initialValue: appState.settings?.baseURLString ?? "")
        _sidecarURL = State(initialValue: appState.settings?.sidecarURLString ?? "")
        _apiKey = State(initialValue: appState.apiKey ?? "")
    }

    var body: some View {
        NavigationStack {
            Form {
                Group {
                    Section {
                        TextField("https://hermes.example.test", text: $baseURL)
                            .urlEntry()
                            .autocorrectionDisabled()
                    } header: {
                        Text("Instance")
                    } footer: {
                        Text("The base URL of your Hermes instance.")
                    }

                    Section {
                        TextField("/sidecar (optional)", text: $sidecarURL)
                            .urlEntry()
                            .autocorrectionDisabled()
                    } header: {
                        Text("Sidecar")
                    } footer: {
                        Text("Optional. Where hermes-sidecar is served: a path on the instance URL (for example /sidecar) or a full URL. It uses the same API key. Leave empty if you don't run it.")
                    }

                    Section {
                        SecureField("API key", text: $apiKey)
                            .noAutocapitalization()
                            .autocorrectionDisabled()
                    } header: {
                        Text("API key")
                    } footer: {
                        Text("Stored on this device. The key gives shell access to the server: never share it.")
                    }

                    if let voice {
                        Section {
                            NavigationLink {
                                VoiceLanguageView(voice: voice)
                            } label: {
                                LabeledContent("Voice language") { VoiceLanguageSummary(voice: voice) }
                            }
                        } header: {
                            Text("Voice")
                        } footer: {
                            Text("The language you dictate in. It changes at once and is not part of the connection settings above.")
                        }
                    }

                    Section {
                        Button("Test connection", action: testConnection)
                            .disabled(isTesting)
                        if isTesting {
                            ProgressView()
                        }
                        if let testReport {
                            if let message = testReport.hermesMessage {
                                TestResultLabel(message: message, succeeded: testReport.hermes.isSuccess)
                            }
                            if let message = testReport.sidecarMessage {
                                TestResultLabel(message: message, succeeded: testReport.sidecar?.isSuccess == true)
                            }
                        }
                    } footer: {
                        Text("Checks Hermes with the URL and key typed above, and the sidecar when one is filled in. Nothing is saved.")
                    }

                    // Only in a build that can receive pushes, and once a sidecar is saved: it sends them.
                    if let push, appState.settings?.sidecarURL != nil {
                        NotificationsSection(push: push)
                    }

                    if let errorMessage {
                        Section {
                            Text(errorMessage).foregroundStyle(.red)
                        }
                    }
                }
                .listRowBackground(Theme.surface)
            }
            .navigationTitle("Settings")
            .toolbar {
                if canCancel {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Cancel") { dismiss() }
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save", action: save)
                        .disabled(!canSave)
                }
            }
        }
    }

    private var canSave: Bool {
        !apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !baseURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// Runs the check with the values on screen, which may not be saved yet.
    private func testConnection() {
        isTesting = true
        testReport = nil
        Task {
            let report = await ConnectionTester.run(
                baseURLString: baseURL, apiKey: apiKey, sidecarURLString: sidecarURL)
            isTesting = false
            if !report.isCancelled {
                testReport = report
            }
        }
    }

    private func save() {
        let trimmedSidecar = sidecarURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let settings = ConnectionSettings(
            baseURLString: baseURL.trimmingCharacters(in: .whitespacesAndNewlines),
            sidecarURLString: trimmedSidecar.isEmpty ? nil : trimmedSidecar
        )
        guard settings.isValid else {
            errorMessage = settings.hasSidecar && settings.sidecarURL == nil
                && ConnectionSettings.parseBaseURL(settings.baseURLString) != nil
                ? "Enter the sidecar as a path (for example /sidecar) or an http or https URL, or leave it empty."
                : "Enter an http or https URL."
            return
        }
        do {
            try appState.save(
                settings: settings,
                apiKey: apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
            )
            // A new sidecar or key: the device moves to it, or leaves the old one.
            if let push {
                Task { await push.refresh() }
            }
            dismiss()
        } catch {
            errorMessage = "The API key could not be saved on this device."
        }
    }
}

/// Settings > Notifications: a notification when the agent replies, sent by the sidecar through APNs. Applies
/// at once, unlike the connection settings, which wait for Save.
private struct NotificationsSection: View {
    let push: PushRegistration

    var body: some View {
        Section {
            Toggle("Notify me of replies", isOn: Binding(get: { push.isEnabled }, set: setEnabled))
            if let problem = push.problem {
                Text(problem)
                    .foregroundStyle(.red)
            }
        } header: {
            Text("Notifications")
        } footer: {
            Text("A notification when the agent replies to a message sent from this app, or when a scheduled task ends with a message. Sent by the sidecar; the text of the reply is not in it.")
        }
    }

    private func setEnabled(_ enabled: Bool) {
        Task { await push.setEnabled(enabled) }
    }
}

/// One line of the connection test: a green check when the service answered, a red cross otherwise.
private struct TestResultLabel: View {
    let message: String
    let succeeded: Bool

    var body: some View {
        Label(message, systemImage: succeeded ? "checkmark.circle.fill" : "xmark.circle.fill")
            .foregroundStyle(succeeded ? .green : .red)
    }
}

/// Text entry tweaks that only exist on iOS; no-ops on macOS.
private extension View {
    func urlEntry() -> some View {
        #if os(iOS)
        keyboardType(.URL).textInputAutocapitalization(.never)
        #else
        self
        #endif
    }

    func noAutocapitalization() -> some View {
        #if os(iOS)
        textInputAutocapitalization(.never)
        #else
        self
        #endif
    }
}
