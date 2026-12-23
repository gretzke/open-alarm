import os
import SwiftUI
import WidgetKit

extension AlarmListTimeline.Entry: TimelineEntry {}

struct AlarmListWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: WidgetSnapshot.alarmListKind, provider: AlarmListProvider()) { entry in
            AlarmListView(entry: entry)
                .containerBackground(for: .widget) { WidgetBackground() }
        }
        .configurationDisplayName("widget_alarm_list")
        .supportedFamilies([.systemMedium, .systemLarge])
        .contentMarginsDisabled()
    }
}

private struct AlarmListProvider: TimelineProvider {
    typealias Entry = AlarmListTimeline.Entry
    private static let logger = Logger(subsystem: "com.gretzke.openalarm", category: "WidgetAction")

    func placeholder(in context: Context) -> Entry {
        Entry(date: .now, rows: [
            .init(id: UUID(), hour: 6, minute: 45, repeatDays: [.monday, .tuesday, .wednesday, .thursday, .friday],
                  state: .on, canSkip: true, revision: ""),
            .init(id: UUID(), hour: 7, minute: 30, repeatDays: [], state: .off, canSkip: false, revision: "")
        ])
    }

    private func timeline() -> AlarmListTimeline {
        // Archiving a full nine hours of interactive rows exceeds WidgetKit's watchdog.
        AlarmListTimeline(snapshot: WidgetSnapshotStore().read(), now: .now, calendar: .current, minuteBudget: 180)
    }

    func getSnapshot(in context: Context, completion: @escaping (Entry) -> Void) {
        completion(context.isPreview ? placeholder(in: context) : timeline().entries[0])
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<Entry>) -> Void) {
        let list = timeline()
        Self.logger.info("Built the alarm list timeline")
        completion(Timeline(entries: list.entries, policy: .after(list.reloadAt)))
    }
}

private struct ListMetrics {
    let slots: Int
    let row: CGFloat
    let gap: CGFloat
    let time: CGFloat
    let caption: CGFloat
    let portrait: Bool
    let single: Bool

    init(count: Int, large: Bool, height: CGFloat, timeScale: CGFloat, captionScale: CGFloat) {
        single = count == 1
        portrait = single && large
        let normalTime: CGFloat = single ? (large ? 54 : 43) : large ? (count > 4 ? 27 : 31) : (count > 2 ? 25 : 31)
        let normalHeight: CGFloat = large ? (count > 4 ? 46 : 62) : (count > 2 ? 44 : 54)
        let normalGap: CGFloat = large ? (count > 4 ? 12 : 20) : (count > 2 ? 6 : 16)
        let normalSlots = large ? 6 : (count > 2 ? 3 : 2)
        let font = UIFont.systemFont(ofSize: normalTime * timeScale, weight: .bold)
        let repeatFont = UIFont.systemFont(ofSize: 13 * captionScale, weight: .medium)
        let enlarged = !single && (font.lineHeight + 1 + repeatFont.lineHeight > normalHeight + 3
                                    || CGFloat(min(count, normalSlots)) * 44 + CGFloat(min(count, normalSlots) - 1) * 6 > height)
        slots = single ? 1 : enlarged ? (large ? 4 : 2) : normalSlots
        let n = CGFloat(min(slots, count))
        let ideal: CGFloat = single ? 104 : enlarged ? (large ? 68 : 76) : normalHeight
        let preferredGap: CGFloat = enlarged ? (large ? 12 : 10) : normalGap
        gap = single ? 0 : max(6, min(preferredGap, (height - n * 44) / (n - 1)))
        let available = enlarged && !large ? height - 44 - gap : (height - (n - 1) * gap) / n
        row = max(44, min(ideal, available))
        time = normalTime * timeScale
        caption = min((single ? (large ? 18 : 16) : 13) * captionScale, single ? 24 : max(13, row * 0.3))
    }
}

private struct AlarmListView: View {
    let entry: AlarmListTimeline.Entry
    @Environment(\.widgetFamily) private var family
    @Environment(\.colorScheme) private var scheme
    @Environment(\.widgetRenderingMode) private var mode
    @ScaledMetric(relativeTo: .largeTitle) private var timeScale = 1.0
    @ScaledMetric(relativeTo: .caption) private var captionScale = 1.0

    var body: some View {
        let ink = WidgetInk(dark: scheme == .dark, accented: mode == .accented)
        if let rows = entry.rows, !rows.isEmpty {
            GeometryReader { proxy in
                let metrics = ListMetrics(count: rows.count, large: family == .systemLarge, height: proxy.size.height,
                                          timeScale: timeScale, captionScale: captionScale)
                let visible = WidgetSnapshot.Row.visible(rows, slots: metrics.slots)
                let hidden = rows.count - visible.count
                VStack(spacing: metrics.gap) {
                    ForEach(visible) { row in
                        ListAlarmRow(row: row, date: entry.date, minutes: entry.countdowns[row.id],
                                     metrics: metrics, ink: ink)
                            .overlay(alignment: .bottom) {
                                if row.id != visible.last?.id || hidden > 0 {
                                    Rectangle().fill(ink.separator).frame(height: 0.5)
                                        .offset(y: metrics.gap / 2).allowsHitTesting(false)
                                }
                            }
                    }
                    if hidden > 0 {
                        Link(destination: AppRoute.alarms.url) {
                            Text(verbatim: "+\(hidden)")
                                .font(.system(size: min(17 * captionScale, 26), weight: .semibold, design: .rounded))
                                .foregroundStyle(ink.secondary)
                                .frame(maxWidth: .infinity)
                                .frame(height: family == .systemMedium ? 44 : metrics.row)
                                .contentShape(Rectangle())
                        }
                        .accessibilityLabel(Text(verbatim: hidden == 1 ? String(localized: "widget_one_more")
                            : String(format: String(localized: "widget_more"), Int64(hidden))))
                    }
                }
                .buttonStyle(.plain)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .padding(.horizontal, 16)
        } else {
            let empty = entry.rows != nil
            Link(destination: empty ? AppRoute.newAlarm.url : AppRoute.alarms.url) {
                WidgetStatus(empty: empty, family: family, ink: ink).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(empty ? Text("widget_no_alarm") : Text("widget_unavailable"))
        }
    }
}

private extension WidgetSnapshot.Row.State {
    var symbol: String {
        switch self {
        case .ringing: "bell.and.waves.left.and.right.fill"
        case .snoozed: "moon.zzz.fill"
        case .tasks: "checklist"
        case .stopped: "bell.slash"
        case .wakeCheck: "checkmark.circle"
        case .mismatch: "exclamationmark.triangle"
        default: "alarm"
        }
    }
}

private struct ListAlarmRow: View {
    let row: WidgetSnapshot.Row
    let date: Date
    let minutes: Int?
    let metrics: ListMetrics
    let ink: WidgetInk

    private var ring: NextRing {
        // Use a day without a DST gap for the recurring wall time.
        let calendar = Calendar.current
        let instant = calendar.nextDate(after: date, matching: DateComponents(hour: row.hour, minute: row.minute),
                                        matchingPolicy: .strict) ?? date
        return NextRing(id: row.id, isNap: false, name: "", date: instant, isFixed: false)
    }

    var body: some View {
        let time = ring
        let clock = time.date.formatted(date: .omitted, time: .shortened)
        let name = String(format: String(localized: "widget_alarm_time"), clock)
        let address = row.state.running ? AppRoute.alarms : .editAlarm(row.id)
        let portrait = metrics.portrait
        let layout = portrait ? AnyLayout(VStackLayout(spacing: 16)) : AnyLayout(HStackLayout(spacing: 10))
        layout {
            Link(destination: address.url) {
                let content = portrait ? AnyLayout(VStackLayout(spacing: 16)) : AnyLayout(HStackLayout(spacing: 8))
                content {
                    if portrait {
                        AlarmDial(date: time.date, ink: ink, inactive: row.state == .off)
                            .frame(width: 120, height: 120)
                    }
                    VStack(alignment: portrait ? .center : .leading, spacing: metrics.single ? 6 : 1) {
                        let space = metrics.row - ceil(metrics.caption * 1.2) - (metrics.single ? 6 : 1)
                        RingTime(ring: time, size: metrics.time, centered: portrait)
                            .frame(height: min(space, metrics.time * 1.12))
                            .foregroundStyle(row.state == .off ? ink.off : ink.primary)
                        RepeatLine(row: row, minutes: minutes, size: metrics.caption, ink: ink)
                            .invalidatableContent()
                    }
                    .frame(maxWidth: .infinity, alignment: portrait ? .center : .leading)
                    if row.state.locked {
                        LockedState(state: row.state, ink: ink)
                            .frame(maxWidth: portrait ? nil : 145, alignment: .trailing)
                    }
                }
                .frame(maxWidth: .infinity)
                .frame(height: portrait ? nil : metrics.row)
                .contentShape(Rectangle())
            }
            .accessibilityLabel(Text(verbatim: [name, repeatLabel(row.repeatDays, spoken: true), row.state.label]
                .joined(separator: ", ")))
            if !row.state.locked {
                AlarmControls(row: row, name: name, portrait: portrait, ink: ink)
            }
        }
    }
}

private struct LockedState: View {
    let state: WidgetSnapshot.Row.State
    let ink: WidgetInk
    @ScaledMetric(relativeTo: .caption) private var size = 14.0

    var body: some View {
        let icon = Image(systemName: state.symbol).font(.system(size: 19))
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 6) {
                icon
                Text(verbatim: state.label)
                    .font(.system(size: size, weight: .semibold, design: .rounded))
                    .lineLimit(1)
            }.fixedSize()
            icon
        }
        .foregroundStyle(state == .mismatch ? ink.off : ink.accent)
        .widgetAccentable(state != .mismatch)
    }
}

private func repeatLabel(_ days: [AlarmWeekday], spoken: Bool) -> String {
    if days.isEmpty { return String(localized: "widget_once") }
    if days.count == 7 { return String(localized: "widget_daily") }
    if !spoken && Set(days) == [.monday, .tuesday, .wednesday, .thursday, .friday] {
        return String(localized: "widget_weekdays")
    }
    let calendar = Calendar.current
    let names = spoken ? calendar.weekdaySymbols : calendar.shortWeekdaySymbols
    let order = Set(days) == [.saturday, .sunday] ? [.saturday, .sunday] : AlarmWeekday.orderedForCurrentLocale()
    return order.filter(days.contains).map {
        names[$0.rawValue - 1].trimmingCharacters(in: CharacterSet(charactersIn: "."))
    }.joined(separator: ", ")
}

private struct RepeatLine: View {
    let row: WidgetSnapshot.Row
    let minutes: Int?
    let size: CGFloat
    let ink: WidgetInk
    @Environment(\.locale) private var locale

    var body: some View {
        HStack(spacing: 6) {
            ViewThatFits(in: .horizontal) {
                Text(verbatim: repeatLabel(row.repeatDays, spoken: false))
                    .foregroundStyle(row.state == .off ? ink.off : ink.secondary).fixedSize()
                HStack(spacing: 2) {
                    ForEach(AlarmWeekday.orderedForCurrentLocale()) { day in
                        let selected = row.repeatDays.contains(day)
                        let activeInk = row.state == .off ? ink.off : ink.primary
                        let inactiveInk = row.state == .off ? ink.off.opacity(0.45) : ink.off
                        Text(verbatim: day.veryShortSymbol())
                            .foregroundStyle(selected ? activeInk : inactiveInk)
                    }
                }
            }
            .font(.system(size: size, weight: .medium, design: .rounded))
            if let minutes {
                HStack(spacing: 6) {
                    Text(verbatim: "·")
                    RingCountdown(minutes: minutes, locale: locale)
                }
                .font(.system(size: size, weight: .medium, design: .rounded))
                .foregroundStyle(ink.secondary).layoutPriority(1)
            }
            if row.state == .skipped {
                Text(verbatim: row.state.label)
                    .font(.system(size: min(size, 15), weight: .semibold, design: .rounded))
                    .foregroundStyle(ink.accent).widgetAccentable().layoutPriority(1)
            }
        }
        .lineLimit(1).minimumScaleFactor(0.85)
    }
}

private struct AlarmControls: View {
    let row: WidgetSnapshot.Row
    let name: String
    let portrait: Bool
    let ink: WidgetInk

    var body: some View {
        let undo = row.state == .skipped
        let enabled = row.state != .off
        HStack(spacing: portrait ? 22 : 10) {
            if row.canSkip || undo {
                Button(intent: AlarmWidgetActionIntent(row: row, target: undo ? .undoSkip : .skipNext)) {
                    ZStack {
                        Circle().fill(undo ? ink.active : ink.well)
                        Image(systemName: undo ? "arrow.uturn.backward" : "forward.end.fill")
                            .font(.system(size: undo ? 18 : 17, weight: .semibold))
                            .foregroundStyle(undo ? ink.hand : ink.primary)
                            .blendMode(undo && ink.accented ? .destinationOut : .normal)
                    }
                    .frame(width: 32, height: 32)
                    .compositingGroup().widgetAccentable(undo)
                    .invalidatableContent()
                    .frame(width: 44, height: 44).contentShape(Rectangle())
                }
                .accessibilityLabel(Text(verbatim: occurrenceLabel))
            }
            Toggle(isOn: enabled, intent: AlarmWidgetActionIntent(row: row, target: enabled ? .off : .on)) {
                Text(verbatim: name)
            }
            .toggleStyle(AlarmSwitch(ink: ink))
            .accessibilityLabel(Text(verbatim: name))
        }
        .fixedSize()
    }

    private var occurrenceLabel: String {
        let instant = row.skippedDate ?? row.nextOccurrence
        let occurrence = instant?.formatted(date: .complete, time: .shortened) ?? name
        let format = row.state == .skipped ? String(localized: "widget_undo") : String(localized: "widget_skip")
        return String(format: format, occurrence)
    }
}

private struct AlarmSwitch: ToggleStyle {
    let ink: WidgetInk

    func makeBody(configuration: Configuration) -> some View {
        Button {
            configuration.isOn.toggle()
        } label: {
            let enabled = configuration.isOn
            Capsule().fill(enabled ? ink.active : ink.track)
                .frame(width: 50, height: 30)
                .overlay(alignment: enabled ? .trailing : .leading) {
                    RoundedRectangle(cornerRadius: 12).fill(.white).frame(width: 26, height: 24)
                        .blendMode(ink.accented && enabled ? .destinationOut : .normal)
                        .padding(.horizontal, 3)
                }
                .compositingGroup().widgetAccentable(enabled)
                .invalidatableContent()
                .frame(width: 52, height: 44).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}
