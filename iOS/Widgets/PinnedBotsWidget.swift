import AutomationMobileCore
import SwiftUI
import WidgetKit

struct PinnedBotsTimelineEntry: TimelineEntry {
    let date: Date
    let snapshot: WidgetSnapshot
}

struct PinnedBotsTimelineProvider: TimelineProvider {
    func placeholder(in context: Context) -> PinnedBotsTimelineEntry {
        PinnedBotsTimelineEntry(date: Date(), snapshot: .syntheticFallback)
    }

    func getSnapshot(in context: Context, completion: @escaping (PinnedBotsTimelineEntry) -> Void) {
        let snapshot = context.isPreview ? .syntheticFallback : WidgetSnapshot.loadFromAppGroup()
        completion(PinnedBotsTimelineEntry(date: Date(), snapshot: snapshot))
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<PinnedBotsTimelineEntry>) -> Void) {
        let snapshot = WidgetSnapshot.loadFromAppGroup()
        let entry = PinnedBotsTimelineEntry(date: Date(), snapshot: snapshot)
        // Event-driven reloads come from the main app via WidgetCenter.shared.reloadAllTimelines().
        completion(Timeline(entries: [entry], policy: .never))
    }
}

/// Medium (4×2) 3-bot Home Screen widget for one-tap voice launch.
struct PinnedBotsWidget: Widget {
    static let kind = "com.tarantsov.automation.mobile.widgets.PinnedBots"

    var body: some WidgetConfiguration {
        StaticConfiguration(kind: Self.kind, provider: PinnedBotsTimelineProvider()) { entry in
            PinnedBotsWidgetView(snapshot: entry.snapshot)
                .containerBackground(.black, for: .widget)
        }
        .configurationDisplayName("Talk to Bots")
        .description("Start a hands-free voice conversation with your 3 pinned bots.")
        .supportedFamilies([.systemMedium])
        .contentMarginsDisabled()
    }
}
