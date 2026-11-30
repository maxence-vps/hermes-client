import Foundation
import Testing

@testable import HermesVoice

@Suite("VoiceLocale")
struct VoiceLocaleTests {
    private static let supported = ["en_US", "en_GB", "fr_BE", "fr_CA", "fr_CH", "fr_FR", "de_DE"].map(Locale.init(identifier:))

    @Test("identifiers are normalized whatever the separator and the case", arguments: [
        ("fr_FR", "fr-FR"), ("fr-fr", "fr-FR"), ("FR-FR", "fr-FR"), ("en", "en"), ("zh_hans_cn", "zh-Hans-CN"),
        ("es_419", "es-419"),
    ])
    func normalization(input: String, expected: String) {
        #expect(VoiceLocale.normalizedIdentifier(input) == expected)
    }

    @Test("an underscore locale matches its dashed form")
    func matching() {
        #expect(VoiceLocale.matches(Locale(identifier: "fr_FR"), Locale(identifier: "fr-FR")))
        #expect(!VoiceLocale.matches(Locale(identifier: "fr_FR"), Locale(identifier: "fr_CA")))
    }

    @Test("language and region are read from an identifier")
    func parts() {
        #expect(VoiceLocale.languageCode(of: "fr_CA") == "fr")
        #expect(VoiceLocale.region(of: "fr_CA") == "CA")
        #expect(VoiceLocale.region(of: "fr") == nil)
        #expect(VoiceLocale.region(of: "zh-Hans-CN") == "CN")
    }

    @Test("automatic takes the first preferred language the transcriber supports")
    func automaticFirstSupported() {
        let locale = VoiceLocale.resolve(
            setting: .automatic, preferredLanguages: ["xx-XX", "de-DE", "en-US"], supported: Self.supported)
        #expect(locale?.identifier == "de_DE")
    }

    @Test("automatic with an English-only system gives English")
    func automaticEnglishOnly() {
        let locale = VoiceLocale.resolve(
            setting: .automatic, preferredLanguages: ["en-US"], supported: Self.supported)
        #expect(locale?.identifier == "en_US")
    }

    @Test("a region that is not supported falls back to the language's home region")
    func automaticRegionFallback() {
        // The verified Mac lists "fr-US" after "en-US"; with French first it gets fr-FR, not fr-BE.
        let locale = VoiceLocale.resolve(
            setting: .automatic, preferredLanguages: ["fr-US"], supported: Self.supported)
        #expect(locale?.identifier == "fr_FR")
    }

    @Test("a language without its home region takes the first listed region")
    func automaticFirstRegion() {
        let locale = VoiceLocale.resolve(
            setting: .automatic, preferredLanguages: ["fr-LU"], supported: Self.supported.filter { $0.identifier != "fr_FR" })
        #expect(locale?.identifier == "fr_BE")
    }

    @Test("automatic gives nothing when no preferred language is supported")
    func automaticNothing() {
        #expect(VoiceLocale.resolve(setting: .automatic, preferredLanguages: ["xx-XX"], supported: Self.supported) == nil)
        #expect(VoiceLocale.resolve(setting: .automatic, preferredLanguages: [], supported: Self.supported) == nil)
    }

    @Test("a chosen language wins over the preferred languages, with the transcriber's own locale")
    func chosenLanguage() {
        let locale = VoiceLocale.resolve(
            setting: VoiceLanguageSetting(identifier: "fr-fr"), preferredLanguages: ["en-US"],
            supported: Self.supported)
        #expect(locale?.identifier == "fr_FR")
    }

    @Test("a chosen language the transcriber does not list is still returned")
    func chosenUnsupportedLanguage() {
        let locale = VoiceLocale.resolve(
            setting: VoiceLanguageSetting(identifier: "xx-XX"), preferredLanguages: ["en-US"],
            supported: Self.supported)
        #expect(locale.map { VoiceLocale.normalizedIdentifier($0.identifier) } == "xx-XX")
    }
}

@Suite("VoiceLanguageSetting")
struct VoiceLanguageSettingTests {
    private func makeStorage() -> (UserDefaultsVoiceLanguageStorage, () -> Void) {
        let name = "HermesVoiceTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name) ?? .standard
        return (UserDefaultsVoiceLanguageStorage(defaults: defaults), { defaults.removePersistentDomain(forName: name) })
    }

    @Test("nothing saved means automatic")
    func defaultIsAutomatic() {
        let (storage, cleanup) = makeStorage()
        defer { cleanup() }
        #expect(storage.load() == .automatic)
        #expect(storage.load().identifier == nil)
    }

    @Test("a chosen language is saved, normalized, and loaded back")
    func roundTrip() {
        let (storage, cleanup) = makeStorage()
        defer { cleanup() }
        storage.save(VoiceLanguageSetting(identifier: "fr_fr"))
        #expect(storage.load().identifier == "fr-FR")

        storage.save(.automatic)
        #expect(storage.load() == .automatic)
    }
}
