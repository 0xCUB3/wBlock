import SwiftUI
import WidgetKit
import wBlockCoreService

@main
struct WBlockWidgetBundle: WidgetBundle {
    var body: some Widget { WBlockWidget() }
}

struct WBlockWidgetEntry: TimelineEntry {
    let date: Date
    let paused: Bool
}

/// The app reloads the widget whenever the paused state changes, so entries never expire.
struct WBlockWidgetProvider: TimelineProvider {
    func placeholder(in _: Context) -> WBlockWidgetEntry {
        WBlockWidgetEntry(date: .now, paused: false)
    }

    func getSnapshot(in context: Context, completion: @escaping (WBlockWidgetEntry) -> Void) {
        completion(WBlockWidgetEntry(date: .now, paused: !context.isPreview && BlockingPauseStore.isPaused()))
    }

    func getTimeline(in _: Context, completion: @escaping (Timeline<WBlockWidgetEntry>) -> Void) {
        completion(Timeline(entries: [WBlockWidgetEntry(date: .now, paused: BlockingPauseStore.isPaused())], policy: .never))
    }
}

struct WBlockWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: BlockingPauseStore.widgetKind, provider: WBlockWidgetProvider()) { entry in
            WBlockWidgetView(paused: entry.paused)
                .containerBackground(.background, for: .widget)
        }
        .configurationDisplayName("wBlock")
        .description("Check for updates or pause blocking.")
        .supportedFamilies([.systemSmall, .systemMedium])
    }
}

struct WBlockWidgetView: View {
    @Environment(\.widgetFamily) private var family
    let paused: Bool

    private var layout: AnyLayout {
        family == .systemSmall ? AnyLayout(VStackLayout(spacing: 8)) : AnyLayout(HStackLayout(spacing: 8))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label {
                Text(verbatim: "wBlock")
            } icon: {
                Image(systemName: paused ? "shield.slash" : "shield.fill")
                    .foregroundStyle(paused ? Color.orange : Color.green)
                    .widgetAccentable()
            }
            .font(.headline)
            .accessibilityElement(children: .combine)

            layout {
                button("Check for Updates", icon: "arrow.triangle.2.circlepath", action: "checkUpdates")
                if paused {
                    button("Resume Blocking", icon: "play.fill", action: "resume")
                } else {
                    button("Pause Blocking", icon: "pause.fill", action: "pause")
                }
            }
        }
    }

    private func button(_ title: LocalizedStringKey, icon: String, action: String) -> some View {
        Button(intent: WBlockWidgetIntent(action: action)) {
            Label(title, systemImage: icon)
                .font(.caption.weight(.semibold))
                .lineLimit(2)
                .minimumScaleFactor(0.7)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: family == .systemSmall ? .leading : .center)
                .padding(.horizontal, 10)
                .background(.fill.tertiary, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}
