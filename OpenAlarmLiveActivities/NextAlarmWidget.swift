import SwiftUI
import WidgetKit

extension NextRingTimeline.Entry: TimelineEntry {}

struct NextAlarmWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: WidgetSnapshot.nextAlarmKind, provider: NextAlarmProvider()) { entry in
            NextAlarmView(entry: entry)
                .widgetURL(entry.state == .empty ? AppRoute.newAlarm.url : AppRoute.alarms.url)
                .containerBackground(for: .widget) { WidgetBackground() }
        }
        .configurationDisplayName("widget_next_alarm")
        .supportedFamilies([.accessoryInline, .accessoryCircular, .accessoryRectangular, .systemSmall, .systemMedium])
        .contentMarginsDisabled()
    }
}

private struct WidgetBackground: View {
    @Environment(\.colorScheme) var scheme
    @Environment(\.widgetRenderingMode) var mode

    var body: some View {
        if mode == .fullColor { scheme == .dark ? Color.black : Color.white }
    }
}

private struct NextAlarmProvider: TimelineProvider {
    typealias Entry = NextRingTimeline.Entry

    func placeholder(in context: Context) -> Entry {
        let now = Date.now
        let date = Calendar.current.nextDate(
            after: now, matching: DateComponents(hour: 7, minute: 0), matchingPolicy: .nextTime
        ) ?? now
        return Entry(date: now, state: .rings([
            NextRing(id: UUID(), isNap: false, name: String(localized: "widget_sample_name"), date: date, isFixed: false)
        ]))
    }

    func getSnapshot(in context: Context, completion: @escaping (Entry) -> Void) {
        if context.isPreview {
            completion(placeholder(in: context))
        } else {
            let now = Date.now
            let timeline = NextRingTimeline(snapshot: WidgetSnapshotStore().read(), now: now, calendar: .current)
            completion(timeline.entries.first ?? Entry(date: now, state: .unavailable))
        }
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<Entry>) -> Void) {
        let timeline = NextRingTimeline(snapshot: WidgetSnapshotStore().read(), now: .now, calendar: .current)
        completion(Timeline(entries: timeline.entries, policy: .after(timeline.reloadAt)))
    }
}
