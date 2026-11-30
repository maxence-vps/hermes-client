import Foundation

/// The language of the voice features: the dictation now, the spoken replies later.
///
/// `identifier` is a locale identifier (`fr-FR`), or `nil` for "automatic": the first of the preferred
/// languages of the system that the transcriber supports (see `VoiceLocale.resolve`).
public struct VoiceLanguageSetting: Codable, Equatable, Sendable {
    public var identifier: String?

    public init(identifier: String? = nil) {
        self.identifier = identifier.map(VoiceLocale.normalizedIdentifier)
    }

    /// The automatic setting.
    public static let automatic = VoiceLanguageSetting()
}

/// Persistence of the voice language.
public protocol VoiceLanguageStorage: Sendable {
    func load() -> VoiceLanguageSetting
    func save(_ setting: VoiceLanguageSetting)
}

/// `UserDefaults`-backed storage, next to the connection settings. Only a language, no secret.
public final class UserDefaultsVoiceLanguageStorage: VoiceLanguageStorage, @unchecked Sendable {
    private let defaults: UserDefaults
    private let key = "voiceLanguage"

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    public func load() -> VoiceLanguageSetting {
        guard let data = defaults.data(forKey: key),
            let setting = try? JSONDecoder().decode(VoiceLanguageSetting.self, from: data)
        else {
            return .automatic
        }
        return setting
    }

    public func save(_ setting: VoiceLanguageSetting) {
        guard let data = try? JSONEncoder().encode(setting) else { return }
        defaults.set(data, forKey: key)
    }
}
