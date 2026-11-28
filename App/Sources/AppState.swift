import Foundation
import HermesAPI
import HermesChat
import HermesSecurity
import Observation

/// Composition root: loads the saved settings and builds the browser once the configuration is complete.
@MainActor
@Observable
final class AppState {
    private(set) var settings: ConnectionSettings?
    private(set) var browser: ConversationBrowser?

    private let settingsStorage: any SettingsStorage
    private let secrets: any SecretStore
    private static let apiKeyAccount = "api-key"

    init(
        settingsStorage: any SettingsStorage = UserDefaultsSettingsStorage(),
        secrets: any SecretStore = KeychainSecretStore()
    ) {
        self.settingsStorage = settingsStorage
        self.secrets = secrets
        settings = settingsStorage.load()
        Self.removeLegacySentImages()
        rebuildBrowser()
    }

    var apiKey: String? {
        try? secrets.read(account: Self.apiKeyAccount)
    }

    /// Saves the settings and the key, then builds the browser. Throws if the key cannot be stored.
    func save(settings: ConnectionSettings, apiKey: String) throws {
        try secrets.write(apiKey, account: Self.apiKeyAccount)
        settingsStorage.save(settings)
        self.settings = settings
        rebuildBrowser()
    }

    private func rebuildBrowser() {
        guard let settings,
              settings.isValid,
              let baseURL = ConnectionSettings.parseBaseURL(settings.baseURLString),
              let key = apiKey, !key.isEmpty
        else {
            browser = nil
            return
        }
        let client = HermesClient(configuration: HermesClientConfiguration(baseURL: baseURL, apiKey: key))
        // Everything the sidecar adds (stored images, projects, background turns, session proxying) needs one:
        // without it, requests go directly to the instance.
        let sidecar = settings.sidecarClient(apiKey: key)
        let sessionSource: any SessionListing = sidecar.map {
            SidecarSessionSource(sidecar: $0, fallback: client)
        } ?? client
        browser = ConversationBrowser(
            remoteSessions: RemoteSessionList(
                source: sessionSource, storedImages: sidecar.map { Self.storedImages($0) }, sidecar: sidecar
            ),
            projects: sidecar.map { ProjectList(store: $0) },
            model: settings.modelChoice,
            sidecar: sidecar
        )
    }

    /// Loads the images stored messages name through the sidecar. Without a sidecar there is no loader: the
    /// instance does not send them back, so they then show as not available.
    private static func storedImages(_ sidecar: SidecarClient) -> StoredImageLoader {
        StoredImageLoader(fetcher: sidecar, cache: StoredImageCache.inCaches())
    }

    /// Deletes the copies of sent images that earlier versions kept in `Caches/Sent Images`: the sidecar
    /// now serves every stored image.
    static func removeLegacySentImages() {
        guard let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first else { return }
        try? FileManager.default.removeItem(at: caches.appendingPathComponent("Sent Images", isDirectory: true))
    }
}
