import Foundation

struct AlarmListTimeline: Sendable {
    struct Entry: Equatable, Sendable {
        let date: Date
        let rows: [WidgetSnapshot.Row]?
        var countdowns: [UUID: Int] = [:]
    }

    let entries: [Entry]
    let reloadAt: Date

    init(snapshot: WidgetSnapshot?, now: Date, calendar: Calendar, minuteBudget: Int = NextRingTimeline.minuteBudget) {
        guard let snapshot else {
            entries = [.init(date: now, rows: nil)]
            reloadAt = now.addingTimeInterval(900)
            return
        }
        let validUntil = NextRingResolver.validUntil(snapshot, calendar: calendar) ?? .distantFuture
        let first = NextRingResolver.rings(in: snapshot, after: snapshot.publishedAt, calendar: calendar)
        let dates = Dictionary(uniqueKeysWithValues: first.map { ($0.id, $0.date) })
        let horizon = now.addingTimeInterval(48 * 3600)
        let changes = snapshot.rows.flatMap { [dates[$0.id], $0.skippedDate].compactMap { $0 } }
        let transitions = Set(changes.filter { now < $0 && $0 < horizon }).sorted()
        let cut = transitions.dropFirst(10).first ?? horizon
        var result: [Entry] = []
        var remaining = min(minuteBudget, NextRingTimeline.minuteBudget)
        var cursor = now
        // Rows and their next rings only change at a ring or skip transition.
        for end in transitions.prefix(10) + [cut] {
            let rows = snapshot.rows.map { original in
                var row = original
                if let ring = dates[row.id], ring <= cursor {
                    row.state = .ringing
                    row.canSkip = false
                    row.skippedDate = nil
                } else if let skipped = row.skippedDate, skipped <= cursor, row.state == .skipped {
                    row.state = .on
                    row.canSkip = true
                    row.skippedDate = nil
                }
                return row
            }
            let active = rows.filter { $0.state == .on }.compactMap { row in
                dates[row.id].map { (id: row.id, date: $0) }
            }
            let lead = active.min { $0.date < $1.date }
            while cursor < end && result.count < NextRingTimeline.entryLimit - 1 {
                var entry = Entry(date: cursor, rows: rows)
                var next = cursor < validUntil ? min(end, validUntil) : end
                if cursor < validUntil, remaining > 0, let lead {
                    for ring in active {
                        entry.countdowns[ring.id] = NextRingTimeline.countdownMinutes(until: ring.date, at: cursor)
                    }
                    let minutes = entry.countdowns[lead.id]
                    if minutes != nil { remaining -= 1 }
                    next = min(next, NextRingTimeline.nextCountdownBoundary(ringDate: lead.date, minutes: minutes))
                }
                result.append(entry)
                cursor = next
            }
        }
        result.append(Entry(date: cursor, rows: nil))
        entries = result
        reloadAt = min(now.addingTimeInterval(3600), cut.addingTimeInterval(-300))
    }
}
