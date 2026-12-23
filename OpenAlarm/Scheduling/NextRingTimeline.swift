import Foundation

struct NextRing: Equatable, Identifiable, Sendable {
    let id: UUID
    let isNap: Bool
    let name: String
    let date: Date
    let isFixed: Bool
}

enum NextRingResolver {
    static func oneTimeDate(
        hour: Int, minute: Int, after reference: Date, calendar: Calendar, timeZoneIdentifier: String? = nil
    ) -> Date? {
        var calendar = calendar
        if let timeZoneIdentifier {
            guard let zone = TimeZone(identifier: timeZoneIdentifier) else { return nil }
            calendar.timeZone = zone
        }
        return calendar.nextDate(
            after: reference, matching: DateComponents(hour: hour, minute: minute, second: 0),
            matchingPolicy: .nextTime, repeatedTimePolicy: .first
        )
    }

    // Only another AlarmKit read can tell whether a wake check was confirmed
    // or a one-time registration survived a clock change across its ring time.
    static func validUntil(_ snapshot: WidgetSnapshot, calendar: Calendar) -> Date? {
        let changedZone = snapshot.timeZoneIdentifier != calendar.timeZone.identifier
        return snapshot.rings.compactMap { ring -> Date? in
            if let deadline = ring.startsAfter { return deadline }
            guard changedZone, case .wallClock(let hour, let minute, let days) = ring.schedule,
                  days.isEmpty else { return nil }
            let reference = ring.oneTimeReference ?? snapshot.publishedAt
            guard let local = oneTimeDate(hour: hour, minute: minute, after: reference, calendar: calendar),
                  let original = oneTimeDate(hour: hour, minute: minute, after: reference, calendar: calendar,
                                             timeZoneIdentifier: snapshot.timeZoneIdentifier) else { return .distantPast }
            return min(local, original)
        }.min()
    }

    static func rings(in snapshot: WidgetSnapshot, after now: Date, calendar: Calendar) -> [NextRing] {
        var earliest: [UUID: NextRing] = [:]
        for ring in snapshot.rings {
            let date: Date?
            let fixed: Bool
            switch ring.schedule {
            case .fixed(let instant):
                date = instant
                fixed = true
            case .wallClock(let hour, let minute, let days):
                fixed = false
                if days.isEmpty {
                    date = oneTimeDate(
                        hour: hour, minute: minute, after: ring.oneTimeReference ?? snapshot.publishedAt, calendar: calendar
                    )
                } else {
                    if let deadline = ring.startsAfter, now >= deadline { continue }
                    date = BridgeDateCalculator.nextOccurrences(
                        count: 1, hour: hour, minute: minute, repeatDays: days,
                        after: max(now, ring.startsAfter ?? now), calendar: calendar
                    ).first
                }
            }
            guard let date, date > now else { continue }
            if let previous = earliest[ring.alarmID], previous.date <= date { continue }
            earliest[ring.alarmID] = NextRing(
                id: ring.alarmID, isNap: ring.isNap, name: ring.name, date: date, isFixed: fixed
            )
        }
        return earliest.values.sorted {
            $0.date == $1.date ? $0.id.uuidString < $1.id.uuidString : $0.date < $1.date
        }
    }
}

struct NextRingTimeline: Sendable {
    enum State: Equatable, Sendable {
        case rings([NextRing]), empty, unavailable
    }

    struct Entry: Equatable, Sendable {
        let date: Date
        let state: State
        var countdownMinutes: Int? = nil
    }

    static let countdownWindow: TimeInterval = 9 * 3600

    static let minuteBudget = 540
    static let entryLimit = 600

    static func countdownMinutes(for ring: NextRing, at date: Date) -> Int? {
        countdownMinutes(until: ring.date, at: date)
    }

    static func countdownMinutes(until ringDate: Date, at date: Date) -> Int? {
        let seconds = ringDate.timeIntervalSince(date)
        guard seconds > 0, seconds <= countdownWindow else { return nil }
        return Int(ceil(seconds / 60))
    }

    static func nextCountdownBoundary(ringDate: Date, minutes: Int?) -> Date {
        let offset = minutes.map { Double($0 - 1) * 60 } ?? countdownWindow
        return ringDate.addingTimeInterval(-offset)
    }

    static func countdownText(minutes: Int, locale: Locale) -> String {
        Duration.seconds(minutes * 60).formatted(.units(allowed: [.hours, .minutes], width: .narrow).locale(locale))
    }

    let entries: [Entry]
    let reloadAt: Date

    init(snapshot: WidgetSnapshot?, now: Date, calendar: Calendar) {
        guard let snapshot else {
            entries = [Entry(date: now, state: .unavailable)]
            reloadAt = now.addingTimeInterval(900)
            return
        }
        let cutoff = NextRingResolver.validUntil(snapshot, calendar: calendar) ?? .distantFuture
        let horizon = min(now.addingTimeInterval(48 * 3600), cutoff)
        var cursor = now
        var result: [Entry] = []
        var remaining = Self.minuteBudget
        // Reserve the last slot for the cutoff. The lead can only change at
        // its ring date because the horizon already accounts for deadlines.
        while cursor < horizon && result.count < Self.entryLimit - 1 {
            let rings = NextRingResolver.rings(in: snapshot, after: cursor, calendar: calendar)
            let state: State = rings.isEmpty ? .empty : .rings(Array(rings.prefix(3)))
            let end = min(rings.first?.date ?? horizon, horizon)
            var midnight = calendar.dateInterval(of: .day, for: cursor)?.end ?? horizon
            repeat {
                var next = min(end, midnight)
                var minutes: Int?
                if remaining > 0, let lead = rings.first {
                    minutes = Self.countdownMinutes(for: lead, at: cursor)
                    if minutes != nil { remaining -= 1 }
                    next = min(next, Self.nextCountdownBoundary(ringDate: lead.date, minutes: minutes))
                }
                result.append(Entry(date: cursor, state: state, countdownMinutes: minutes))
                cursor = next
                if cursor == midnight {
                    midnight = calendar.dateInterval(of: .day, for: cursor)?.end ?? horizon
                }
            } while cursor < end && result.count < Self.entryLimit - 1
        }
        result.append(Entry(date: cursor, state: .unavailable))
        entries = result
        let advanceReload = cursor.addingTimeInterval(-300)
        reloadAt = cursor == now ? now.addingTimeInterval(900)
            : min(now.addingTimeInterval(3600), advanceReload > now ? advanceReload : cursor)
    }
}

enum NextRingDay {
    case today, tomorrow, weekday, dated

    static func label(for date: Date, from now: Date, calendar: Calendar) -> Self {
        switch calendar.dateComponents([.day], from: calendar.startOfDay(for: now), to: calendar.startOfDay(for: date)).day ?? -1 {
        case 0: .today
        case 1: .tomorrow
        case 2...6: .weekday
        default: .dated
        }
    }
}
