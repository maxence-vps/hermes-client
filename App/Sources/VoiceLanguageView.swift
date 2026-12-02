import HermesVoice
import SwiftUI

/// The "Voice language" setting: automatic, or one of the languages the transcriber supports. A choice
/// applies at once (it is not part of the connection settings the sheet saves) and starts no download: the
/// model is fetched on the first dictation in that language.
struct VoiceLanguageView: View {
    let voice: VoiceService

    @State private var languages: [LanguageRow] = []
    @State private var automaticName: String?
    @State private var isLoading = true

    private struct LanguageRow: Identifiable {
        let id: String
        let name: String
        let isInstalled: Bool
    }

    var body: some View {
        List {
            Group {
                Section {
                    Button {
                        voice.setLanguage(.automatic)
                    } label: {
                        row(
                            title: "Automatic", detail: automaticName.map { "Currently \($0)" },
                            isSelected: voice.languageSetting.identifier == nil)
                    }
                } footer: {
                    Text("Uses the first language of your device's language list that dictation supports.")
                }

                Section {
                    if isLoading {
                        ProgressView()
                    }
                    ForEach(languages) { language in
                        Button {
                            voice.setLanguage(VoiceLanguageSetting(identifier: language.id))
                        } label: {
                            row(
                                title: language.name, detail: language.isInstalled ? "Downloaded" : nil,
                                isSelected: voice.languageSetting.identifier == language.id)
                        }
                    }
                } header: {
                    Text("Languages")
                } footer: {
                    Text("A language that isn't downloaded yet is downloaded the first time you dictate in it.")
                }
            }
            .listRowBackground(Theme.surface)
        }
        .navigationTitle("Voice language")
        .task { await load() }
    }

    private func row(title: String, detail: String?, isSelected: Bool) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).foregroundStyle(.primary)
                if let detail {
                    Text(detail).font(.footnote).foregroundStyle(.secondary)
                }
            }
            Spacer()
            if isSelected {
                Image(systemName: "checkmark").foregroundStyle(Color.accentColor)
            }
        }
        .contentShape(.rect)
    }

    private func load() async {
        let supported = await voice.transcriber.supportedLocales()
        let installed = await voice.transcriber.installedLocales()
        languages = supported
            .map { locale in
                let id = VoiceLocale.normalizedIdentifier(locale.identifier)
                return LanguageRow(
                    id: id,
                    name: Locale.current.localizedString(forIdentifier: id) ?? id,
                    isInstalled: installed.contains { VoiceLocale.matches($0, locale) })
            }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        let automatic = VoiceLocale.resolve(
            setting: .automatic, preferredLanguages: Locale.preferredLanguages, supported: supported)
        automaticName = automatic.map {
            let id = VoiceLocale.normalizedIdentifier($0.identifier)
            return Locale.current.localizedString(forIdentifier: id) ?? id
        }
        isLoading = false
    }
}

/// The current choice as one line, for the settings row.
struct VoiceLanguageSummary: View {
    let voice: VoiceService

    var body: some View {
        if let id = voice.languageSetting.identifier {
            Text(Locale.current.localizedString(forIdentifier: id) ?? id)
        } else {
            Text("Automatic")
        }
    }
}
