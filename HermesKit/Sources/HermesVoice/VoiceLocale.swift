import Foundation

/// Locale identifiers as the speech APIs give them (`fr_FR`) and as the system lists languages (`fr-FR`),
/// and the choice of the voice language.
public enum VoiceLocale {
    /// The identifier with the language in lowercase, a `-` separator and the region in uppercase:
    /// `fr_FR`, `fr-fr` and `FR-FR` all give `fr-FR`. A script (`zh-Hans-CN`) is kept as written.
    public static func normalizedIdentifier(_ identifier: String) -> String {
        let parts = identifier.split(whereSeparator: { $0 == "-" || $0 == "_" }).map(String.init)
        guard let language = parts.first else { return identifier }
        let rest = parts.dropFirst().map { part -> String in
            if part.count == 2 || (part.count == 3 && part.allSatisfy(\.isNumber)) { return part.uppercased() }
            if part.count == 4 { return part.prefix(1).uppercased() + part.dropFirst().lowercased() }
            return part
        }
        return ([language.lowercased()] + rest).joined(separator: "-")
    }

    /// `true` when both locales are the same language and region, whatever the separator and the case.
    public static func matches(_ a: Locale, _ b: Locale) -> Bool {
        normalizedIdentifier(a.identifier) == normalizedIdentifier(b.identifier)
    }

    /// The language part of an identifier (`fr` for `fr_CA`).
    public static func languageCode(of identifier: String) -> String {
        parts(of: identifier).first ?? identifier
    }

    /// The region part of an identifier (`CA` for `fr_CA`), if any.
    public static func region(of identifier: String) -> String? {
        parts(of: identifier).dropFirst()
            .first { $0.count == 2 || ($0.count == 3 && $0.allSatisfy(\.isNumber)) }
    }

    private static func parts(of identifier: String) -> [String] {
        normalizedIdentifier(identifier).split(whereSeparator: { $0 == "-" }).map(String.init)
    }

    /// The locale to dictate in.
    ///
    /// With a chosen language, that language, whether or not the transcriber supports it (the transcriber
    /// then reports `unsupportedLanguage`). With "automatic", the first of `preferredLanguages` the
    /// transcriber supports: an exact match, or else the same language in another region (the region of
    /// the language itself first, `fr-FR` for `fr-US`, then the first one listed). `nil` when none of the
    /// preferred languages is supported.
    public static func resolve(
        setting: VoiceLanguageSetting,
        preferredLanguages: [String],
        supported: [Locale]
    ) -> Locale? {
        if let identifier = setting.identifier {
            return supported.first { normalizedIdentifier($0.identifier) == normalizedIdentifier(identifier) }
                ?? Locale(identifier: normalizedIdentifier(identifier))
        }
        for preferred in preferredLanguages {
            let id = normalizedIdentifier(preferred)
            if let exact = supported.first(where: { normalizedIdentifier($0.identifier) == id }) {
                return exact
            }
            let language = languageCode(of: id)
            let sameLanguage = supported.filter { languageCode(of: $0.identifier) == language }
            if let home = sameLanguage.first(where: { region(of: $0.identifier) == homeRegion(of: language) }) {
                return home
            }
            if let first = sameLanguage.first { return first }
        }
        return nil
    }

    /// The region a bare language is usually spoken in, for the few languages whose region is not the
    /// language code in uppercase.
    private static func homeRegion(of language: String) -> String {
        switch language {
        case "en": "US"
        case "pt": "BR"
        case "zh": "CN"
        case "ja": "JP"
        case "ko": "KR"
        case "sv": "SE"
        case "da": "DK"
        default: language.uppercased()
        }
    }
}
