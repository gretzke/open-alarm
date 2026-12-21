import Foundation

struct AlarmListTimeline: Sendable {
    struct Entry: Equatable, Sendable {
        let date: Date
        let rows: [WidgetSnapshot.Row]?
    }

    let entries: [Entry]
    let reloadAt: Date

    init(snapshot: WidgetSnapshot?, now: Date, calendar: Calendar) {
        guard let snapshot else {
            entries = [.init(date: now, rows: nil)]
            reloadAt = now.addingTimeInterval(900)
            return
        }
        let first = NextRingResolver.rings(in: snapshot, after: snapshot.publishedAt, calendar: calendar)
        let dates = Dictionary(uniqueKeysWithValues: first.map { ($0.id, $0.date) })
        let horizon = now.addingTimeInterval(48 * 3600)
        let changes = snapshot.rows.flatMap { [dates[$0.id], $0.skippedDate].compactMap { $0 } }
        let transitions = Set(changes.filter { now < $0 && $0 < horizon }).sorted()
        let cut = transitions.dropFirst(10).first ?? horizon
        let visible = [now] + transitions.prefix(10)
        entries = visible.map { date in
            Entry(date: date, rows: snapshot.rows.map { original in
                var row = original
                if let ring = dates[row.id], ring <= date {
                    row.state = .ringing
                    row.canSkip = false
                    row.skippedDate = nil
                } else if let skipped = row.skippedDate, skipped <= date, row.state == .skipped {
                    row.state = .on
                    row.canSkip = true
                    row.skippedDate = nil
                }
                return row
            })
        } + [.init(date: cut, rows: nil)]
        reloadAt = min(now.addingTimeInterval(3600), cut.addingTimeInterval(-300))
    }
}
