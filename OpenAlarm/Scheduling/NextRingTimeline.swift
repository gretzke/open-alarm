import Foundation

struct NextRing: Equatable, Identifiable, Sendable {
    let id: UUID
    let isNap: Bool
    let name: String
    let date: Date
    let isFixed: Bool
}

enum NextRingResolver {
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
                    date = calendar.nextDate(
                        after: ring.oneTimeReference ?? snapshot.publishedAt,
                        matching: DateComponents(hour: hour, minute: minute, second: 0),
                        matchingPolicy: .nextTime, repeatedTimePolicy: .first
                    )
                } else {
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
    }

    let entries: [Entry]
    let reloadAt: Date

    init(snapshot: WidgetSnapshot?, now: Date, calendar: Calendar) {
        guard let snapshot else {
            entries = [Entry(date: now, state: .unavailable)]
            reloadAt = now.addingTimeInterval(900)
            return
        }
        let horizon = now.addingTimeInterval(48 * 3600)
        var cursor = now
        var result: [Entry] = []
        while cursor < horizon && result.count < 11 {
            let rings = NextRingResolver.rings(in: snapshot, after: cursor, calendar: calendar)
            result.append(Entry(date: cursor, state: rings.isEmpty ? .empty : .rings(Array(rings.prefix(3)))))
            let midnight = calendar.dateInterval(of: .day, for: cursor)?.end ?? horizon
            cursor = min(horizon, midnight, rings.first?.date ?? horizon)
        }
        result.append(Entry(date: cursor, state: .unavailable))
        entries = result
        reloadAt = min(now.addingTimeInterval(3600), cursor.addingTimeInterval(-300))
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
