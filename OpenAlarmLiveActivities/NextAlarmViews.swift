import SwiftUI
import WidgetKit

private extension Color {
    init(rgb: Int) {
        self.init(red: Double(rgb >> 16) / 255, green: Double(rgb >> 8 & 255) / 255, blue: Double(rgb & 255) / 255)
    }
}

struct WidgetInk {
    let dark: Bool
    let accented: Bool

    var primary: Color { accented ? .primary : Color(rgb: dark ? 0xf5f5f7 : 0x121923) }
    var secondary: Color { accented ? .primary.opacity(0.88) : Color(rgb: dark ? 0xa3acb7 : 0x526272) }
    var off: Color { accented ? .primary.opacity(0.72) : Color(rgb: dark ? 0x8e8e93 : 0x697583) }
    var accent: Color { accented ? .primary : Color(rgb: dark ? 0x64d2ff : 0x007297) }
    var active: Color { accented ? .primary : Color(rgb: dark ? 0x64d2ff : 0x00a4d5) }
    var hand: Color { Color(rgb: dark ? 0x002637 : 0x09283a) }
    var well: Color { accented ? .primary.opacity(0.1) : Color(rgb: dark ? 0x202226 : 0xedf2f6) }
    var track: Color { accented ? .primary.opacity(0.26) : Color(rgb: dark ? 0x36373d : 0xd5dce2) }
    var separator: Color {
        if accented { return .primary.opacity(0.2) }
        return dark ? .white.opacity(0.15) : Color(rgb: 0x112f48).opacity(0.11)
    }
}

private extension NextRing {
    var symbol: String { isNap ? "zzz" : "alarm" }

    func day(from reference: Date, compact: Bool = false, spoken: Bool = false) -> String {
        switch NextRingDay.label(for: date, from: reference, calendar: .current) {
        case .today: return String(localized: "alarm_row_next_run_today")
        case .tomorrow: return String(localized: "alarm_row_next_run_tomorrow")
        case .weekday: return date.formatted(.dateTime.weekday(compact ? .abbreviated : .wide))
        case .dated:
            if spoken { return date.formatted(.dateTime.weekday(.wide).month(.wide).day()) }
            if compact { return date.formatted(.dateTime.weekday(.abbreviated).month(.defaultDigits).day()) }
            return date.formatted(.dateTime.weekday(.abbreviated).month(.abbreviated).day())
        }
    }

    var time: String { date.formatted(date: .omitted, time: .shortened) }
}

private struct RingCountdown: View {
    let minutes: Int
    let locale: Locale
    var width: Duration.UnitsFormatStyle.UnitWidth = .condensedAbbreviated
    var circular = false

    var text: Text {
        let duration = NextRingTimeline.countdownText(minutes: minutes, locale: locale, width: width)
        if circular { return Text(verbatim: duration) }
        return Text("in \(duration)", comment: "Time remaining until the next alarm. The placeholder is a duration.")
    }

    var body: some View { text.lineLimit(1) }
}

struct NextAlarmView: View {
    let entry: NextRingTimeline.Entry
    @Environment(\.widgetFamily) private var family
    @Environment(\.colorScheme) private var scheme
    @Environment(\.widgetRenderingMode) private var mode

    var body: some View {
        let ink = WidgetInk(dark: scheme == .dark, accented: mode == .accented)
        let home = family == .systemSmall || family == .systemMedium
        Group {
            if case .rings(let rings) = entry.state, let lead = rings.first {
                if home {
                    HomeRings(lead: lead, later: family == .systemMedium ? Array(rings.dropFirst()) : [],
                              medium: family == .systemMedium, reference: entry.date,
                              minutes: entry.countdownMinutes, ink: ink)
                } else {
                    LockRing(ring: lead, family: family, reference: entry.date, minutes: entry.countdownMinutes)
                }
            } else {
                WidgetStatus(empty: entry.state == .empty, family: family, ink: ink)
            }
        }
        .background {
            if family == .accessoryCircular { AccessoryWidgetBackground() }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: accessibilityText))
    }

    private var accessibilityText: String {
        switch entry.state {
        case .empty: return String(localized: "widget_no_alarm")
        case .unavailable: return String(localized: "widget_unavailable")
        case .rings(let rings):
            return rings.prefix(family == .systemMedium ? 3 : 1).map { ring in
                let prefix = ring.isNap ? String(localized: "nap_default_alarm_label") + ", " : ""
                return prefix + ring.day(from: entry.date, spoken: true) + ", " + ring.time
            }.joined(separator: ". ")
        }
    }
}

struct WidgetStatus: View {
    let empty: Bool
    let family: WidgetFamily
    let ink: WidgetInk
    @ScaledMetric(relativeTo: .headline) var size = 19.0

    var body: some View {
        let circle = family == .accessoryCircular
        let rect = family == .accessoryRectangular
        let inline = family == .accessoryInline
        if !empty {
            if inline {
                Image(systemName: "ellipsis.circle")
            } else {
                Image(systemName: "ellipsis.circle")
                    .font(.system(size: circle ? 23 : rect ? 27 : 36))
                    .foregroundStyle(circle || rect ? .primary : ink.off)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        } else if inline {
            Label("widget_no_alarm", systemImage: "bell.slash")
        } else {
            let layout = rect ? AnyLayout(HStackLayout(spacing: 6)) : AnyLayout(VStackLayout(spacing: circle ? 3 : 10))
            layout {
                SlashedAlarm(size: circle ? 19 : rect ? 22 : 32)
                    .foregroundStyle(rect || circle ? .primary : ink.secondary)
                Text("widget_no_alarm")
                    .font(.system(size: circle ? 10 : rect ? 17 : min(size, 26), weight: .semibold, design: .rounded))
                    .lineLimit(1).minimumScaleFactor(0.85)
                    .frame(maxWidth: circle ? 48 : nil)
                    .foregroundStyle(rect || circle ? .primary : ink.primary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: rect ? .leading : .center)
        }
    }
}

// iOS 26.5 has no alarm.slash symbol. Draw the slash with a transparent
// border so the alarm stays legible against the host's wallpaper and tint.
private struct SlashedAlarm: View {
    let size: CGFloat

    var body: some View {
        ZStack {
            Image(systemName: "alarm").font(.system(size: size))
            Capsule()
                .frame(width: size * 1.25, height: size * 0.19)
                .rotationEffect(.degrees(45))
                .blendMode(.destinationOut)
            Capsule()
                .frame(width: size * 1.25, height: size * 0.085)
                .rotationEffect(.degrees(45))
        }
        .compositingGroup()
        .frame(width: size, height: size)
    }
}

private struct LockRing: View {
    let ring: NextRing
    let family: WidgetFamily
    let reference: Date
    let minutes: Int?
    @Environment(\.locale) private var locale

    var body: some View {
        let circle = family == .accessoryCircular
        if family == .accessoryInline {
            Label {
                let time = ring.isFixed ? Text(ring.date, style: .time) : Text(verbatim: ring.time)
                if let minutes {
                    Text("\(time) · \(RingCountdown(minutes: minutes, locale: locale, width: .narrow).text)")
                } else {
                    Text("\(ring.day(from: reference, compact: true)) \(time)")
                }
            } icon: { Image(systemName: ring.symbol) }
        } else if circle {
            GeometryReader { proxy in
                // The lock screen can give us a 58 pt disc. Keep the time
                // on the equator and the shorter rows inside its chords.
                let side = min(proxy.size.width, proxy.size.height)
                let scale = side / 72
                ZStack {
                    Image(systemName: ring.symbol)
                        .font(.system(size: 15 * scale))
                        .offset(y: -19 * scale)
                    RingTime(ring: ring, size: 21 * scale, circle: true)
                        .frame(width: 62 * scale, height: 24 * scale)
                    Group {
                        if let minutes {
                            RingCountdown(minutes: minutes, locale: locale, width: .narrow, circular: true)
                        } else {
                            Text(verbatim: ring.day(from: reference, compact: true))
                        }
                    }
                        .font(.system(size: 11 * scale, weight: .semibold, design: .rounded))
                        .minimumScaleFactor(0.8).lineLimit(1)
                        .frame(width: 51 * scale)
                        .offset(y: 18 * scale)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        } else {
            VStack(alignment: .leading, spacing: 3) {
                RingDay(ring: ring, reference: reference, size: 15, symbol: 18, minutes: minutes)
                RingTime(ring: ring, size: 40).frame(height: 45)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        }
    }
}

private struct RingDay: View {
    let ring: NextRing
    let reference: Date
    let size: CGFloat
    let symbol: CGFloat?
    var gap: CGFloat = 5
    var minutes: Int?
    @Environment(\.locale) private var locale

    var body: some View {
        HStack(spacing: gap) {
            if let symbol { Image(systemName: ring.symbol).font(.system(size: symbol)) }
            Group {
                if let minutes {
                    RingCountdown(minutes: minutes, locale: locale).minimumScaleFactor(0.8)
                } else {
                    ViewThatFits(in: .horizontal) {
                        Text(verbatim: ring.day(from: reference)).fixedSize()
                        Text(verbatim: ring.day(from: reference, compact: true)).minimumScaleFactor(0.8)
                    }
                }
            }
            .font(.system(size: size, weight: .semibold, design: .rounded))
            .lineLimit(1)
        }
    }
}

private struct HomeRings: View {
    let lead: NextRing
    let later: [NextRing]
    let medium: Bool
    let reference: Date
    let minutes: Int?
    @Environment(\.locale) private var locale
    let ink: WidgetInk
    @ScaledMetric(relativeTo: .largeTitle) var timeScale = 1.0
    @ScaledMetric(relativeTo: .headline) var dayScale = 1.0
    @ScaledMetric(relativeTo: .caption) var nameSize = 15.0

    var body: some View {
        GeometryReader { proxy in
            let single = medium && later.isEmpty
            let width = proxy.size.width
            let dial = single ? max(76, min(104, width - 54 - RingTime.width(for: lead, size: 59 * timeScale))) : 0
            let laterWidth = max(0, width - 68) * 0.393
            let height = proxy.size.height
            HStack(spacing: 0) {
                let daySize = min((single ? 18 : 16) * dayScale, 21)
                let timeSize = (single ? 59 : medium ? 53 : 49) * timeScale
                let spacing: CGFloat = single ? 8 : 9
                let countdownSize = min(nameSize, 21)
                let countdown = minutes != nil ? ceil(countdownSize * 1.2) + spacing : 0
                let timeHeight = max(0, min(height - 58 - countdown, max(single ? 62 : 54, timeSize * 1.08)))
                let name = lead.name.trimmingCharacters(in: .whitespacesAndNewlines)
                VStack(alignment: .leading, spacing: spacing) {
                    RingDay(ring: lead, reference: reference, size: daySize,
                            symbol: single && !lead.isNap ? nil : 20, gap: 6)
                        .foregroundStyle(ink.accent).widgetAccentable()
                    RingTime(ring: lead, size: timeSize)
                        .frame(height: timeHeight)
                        .foregroundStyle(ink.primary)
                    if let minutes {
                        RingCountdown(minutes: minutes, locale: locale)
                            .font(.system(size: countdownSize, weight: .medium, design: .rounded))
                            .minimumScaleFactor(0.8)
                            .foregroundStyle(ink.secondary)
                    }
                    if !name.isEmpty && dayScale < 1.2 && timeHeight + countdown + nameSize + daySize < height - 46 {
                        Text(verbatim: name)
                            .font(.system(size: nameSize, weight: .medium, design: .rounded))
                            .lineLimit(1).truncationMode(.tail)
                            .foregroundStyle(ink.secondary).privacySensitive()
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                if single {
                    AlarmDial(date: lead.date, ink: ink)
                        .frame(width: dial, height: dial)
                        .padding(.leading, 12)
                } else if medium {
                    Rectangle().fill(ink.separator).frame(width: 1, height: 106)
                        .padding(.leading, 14).padding(.trailing, 17)
                    VStack(alignment: .leading, spacing: dayScale > 1.1 ? 8 : 12) {
                        ForEach(later) { ring in
                            VStack(alignment: .leading, spacing: 2) {
                                RingDay(ring: ring, reference: reference, size: min(13 * dayScale, 16),
                                        symbol: ring.isNap ? 15 : nil, gap: 4)
                                    .foregroundStyle(ink.secondary)
                                let size = (later.count == 1 ? 33 : 26) * timeScale
                                RingTime(ring: ring, size: size)
                                    .frame(height: min(size * 1.12, 39)).foregroundStyle(ink.primary)
                            }
                        }
                    }.frame(width: laterWidth)
                }
            }
            .padding(.leading, single ? 20 : medium ? 18 : 16)
            .padding(.trailing, single ? 22 : medium ? 18 : 16)
            .frame(height: height)
        }
    }
}

struct RingTime: View {
    let ring: NextRing
    let size: CGFloat
    var circle = false
    var centered = false

    static func width(for ring: NextRing, size: CGFloat, circle: Bool = false) -> CGFloat {
        let text = ring.time
        let font = UIFont.systemFont(ofSize: size, weight: .bold)
        let rounded = UIFont(descriptor: font.fontDescriptor.withDesign(.rounded) ?? font.fontDescriptor, size: size)
        let measured = NSMutableAttributedString(string: text, attributes: [.font: rounded])
        if !ring.isFixed, let period = period(in: text) {
            measured.addAttribute(.font, value: rounded.withSize(size * (circle ? 0.6 : 0.44)),
                                  range: NSRange(period, in: text))
        }
        return measured.size().width
    }

    private static func period(in time: String) -> Range<String.Index>? {
        let formatter = DateFormatter()
        return [formatter.amSymbol, formatter.pmSymbol].compactMap { $0 }.compactMap { time.range(of: $0) }.first
    }

    var body: some View {
        GeometryReader { proxy in
            let width = Self.width(for: ring, size: size, circle: circle)
            let fit = min(1, 2 * proxy.size.width / max(width, 1), 2 * proxy.size.height / (size * 1.25))
            let fontSize = size * fit
            timeText(fontSize)
                .font(.system(size: fontSize, weight: .bold, design: .rounded))
                .tracking(-0.025 * fontSize)
                .lineLimit(1).minimumScaleFactor(0.5).layoutPriority(1)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: circle || centered ? .center : .leading)
        }
    }

    private func timeText(_ size: CGFloat) -> Text {
        if ring.isFixed { return Text(ring.date, style: .time) }
        let time = ring.time
        guard let period = Self.period(in: time) else { return Text(verbatim: time) }
        var marker = AttributedString(time[period])
        marker.font = .system(size: size * (circle ? 0.6 : 0.44), weight: .semibold, design: .rounded)
        var gap = AttributedString(" ")
        gap.font = .system(size: size * 0.32, design: .rounded)
        let digits = AttributedString(time.replacingCharacters(in: period, with: "").trimmingCharacters(in: .whitespaces))
        return Text(period.lowerBound == time.startIndex ? marker + gap + digits : digits + gap + marker)
    }
}

struct AlarmDial: View {
    let date: Date
    let ink: WidgetInk
    var inactive = false

    var body: some View {
        let middle = Color(rgb: ink.dark ? 0x64d2ff : 0x23b7e7)
        let gradient = LinearGradient(stops: [
            .init(color: Color(rgb: ink.dark ? 0xc3f5ff : 0x79deff), location: 0),
            .init(color: middle, location: 0.55),
            .init(color: Color(rgb: ink.dark ? 0x64d2ff : 0x00a4d5), location: 1)
        ], startPoint: UnitPoint(x: 0.2, y: 0), endPoint: UnitPoint(x: 0.8, y: 1))
        ZStack {
            DialShape(part: .bells).fill(inactive ? ink.off : middle)
            DialShape(part: .face).fill(inactive ? AnyShapeStyle(ink.off) : AnyShapeStyle(gradient))
            ZStack {
                DialShape(part: .ticks(cardinal: true)).opacity(0.93)
                DialShape(part: .ticks(cardinal: false)).opacity(0.48)
                DialShape(part: .hands(date))
            }
            .foregroundStyle(ink.hand)
            .blendMode(ink.accented ? .destinationOut : .normal)
        }
        .compositingGroup()
        .widgetAccentable(!inactive)
        .environment(\.layoutDirection, .leftToRight)
        .accessibilityHidden(true)
    }
}

private struct DialShape: Shape {
    enum Part { case bells, face, ticks(cardinal: Bool), hands(Date) }
    let part: Part

    func path(in rect: CGRect) -> Path {
        var path = Path()
        func stroke(_ start: CGPoint, _ end: CGPoint, width: CGFloat) -> Path {
            var line = Path()
            line.move(to: start)
            line.addLine(to: end)
            return line.strokedPath(.init(lineWidth: width, lineCap: .round))
        }
        let center = CGPoint(x: 60, y: 64)
        func point(_ degrees: CGFloat, _ length: CGFloat) -> CGPoint {
            let angle = degrees * .pi / 180
            return CGPoint(x: center.x + sin(angle) * length, y: center.y - cos(angle) * length)
        }
        switch part {
        case .bells:
            path.move(to: CGPoint(x: 6, y: 29))
            path.addCurve(to: CGPoint(x: 38, y: 6), control1: CGPoint(x: 1, y: 9), control2: CGPoint(x: 21, y: -4))
            path.addQuadCurve(to: CGPoint(x: 37, y: 12), control: CGPoint(x: 41, y: 9))
            path.addLine(to: CGPoint(x: 12, y: 33))
            path.addQuadCurve(to: CGPoint(x: 6, y: 29), control: CGPoint(x: 7, y: 36))
            path.closeSubpath()
            path.addPath(stroke(CGPoint(x: 29, y: 99), CGPoint(x: 19, y: 114), width: 9))
            path.addPath(path, transform: CGAffineTransform(translationX: 120, y: 0).scaledBy(x: -1, y: 1))
        case .face:
            path.addEllipse(in: CGRect(x: 9, y: 13, width: 102, height: 102))
        case .ticks(let cardinal):
            for tick in 0..<12 where tick.isMultiple(of: 3) == cardinal {
                let angle = CGFloat(tick * 30)
                path.addPath(stroke(point(angle, 42), point(angle, cardinal ? 36 : 38), width: 3))
            }
        case .hands(let date):
            let hour = CGFloat(Calendar.current.component(.hour, from: date) % 12)
            let minute = CGFloat(Calendar.current.component(.minute, from: date))
            path.addPath(stroke(center, point(hour * 30 + minute / 2, 23), width: 7))
            path.addPath(stroke(center, point(minute * 6, 32), width: 5))
        }
        let scale = min(rect.width, rect.height) / 120
        return path.applying(CGAffineTransform(scaleX: scale, y: scale))
    }
}
