import HermesChat
import SwiftUI
import WidgetKit

@main
struct HermesWidgets: WidgetBundle {
    var body: some Widget {
        NewConversationWidget()
    }
}

/// Opens the app on an empty conversation (`AppLink.newConversation`). It shows nothing from the instance, so its
/// timeline is a single entry that never changes.
struct NewConversationWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "dev.hermes.widget.new-conversation", provider: Provider()) { _ in
            NewConversationWidgetView()
                .widgetURL(AppLink.newConversation.url)
                .containerBackground(for: .widget) {
                    Color(red: 0x0F / 255, green: 0x1F / 255, blue: 0x17 / 255)
                }
        }
        .configurationDisplayName("New Conversation")
        .description("Starts a new conversation with Hermes.")
        .supportedFamilies(Self.families)
    }

    private static var families: [WidgetFamily] {
        #if os(iOS)
            [.systemSmall, .accessoryCircular]
        #else
            [.systemSmall]
        #endif
    }
}

struct Provider: TimelineProvider {
    struct Entry: TimelineEntry {
        let date: Date
    }

    func placeholder(in context: Context) -> Entry {
        Entry(date: .now)
    }

    func getSnapshot(in context: Context, completion: @escaping (Entry) -> Void) {
        completion(Entry(date: .now))
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<Entry>) -> Void) {
        completion(Timeline(entries: [Entry(date: .now)], policy: .never))
    }
}

struct NewConversationWidgetView: View {
    @Environment(\.widgetFamily) private var family

    /// The app's palette (`Theme` in the app target, which the widget does not share): the sage accent and the
    /// forest background.
    private static let accent = Color(red: 0x6B / 255, green: 0x7F / 255, blue: 0x67 / 255)
    private static let text = Color(red: 0xC7 / 255, green: 0xCB / 255, blue: 0xB8 / 255)

    var body: some View {
        switch family {
        case .accessoryCircular:
            // The app icon over the whole circle. On the Lock Screen it is drawn in one tint: its black
            // background shows through and the light head stands out.
            Image("HermesIcon")
                .resizable()
                .scaledToFill()
                .clipShape(.circle)
                .accessibilityLabel("New conversation")
        default:
            VStack(alignment: .leading, spacing: 0) {
                Image(systemName: "square.and.pencil")
                    .font(.system(size: 34, weight: .semibold))
                    .foregroundStyle(Self.accent)
                    .widgetAccentable()
                Spacer(minLength: 0)
                Text("Hermes")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Text("New conversation")
                    .font(.headline)
                    .foregroundStyle(Self.text)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        }
    }
}

#Preview("Small", as: .systemSmall) {
    NewConversationWidget()
} timeline: {
    Provider.Entry(date: .now)
}
