import Foundation
import Testing
@testable import OpenAlarmSchedulingCore

struct NextRingTimelineTests {
    private func calendar(_ zone: String) throws -> Calendar {
        var result = Calendar(identifier: .gregorian)
        result.timeZone = try #require(TimeZone(identifier: zone))
        return result
    }

    private func instant(_ string: String) throws -> Date {
        try #require(ISO8601DateFormatter().date(from: string))
    }

    private func wall(_ hour: Int, _ minute: Int, weekly: Bool = true) -> WidgetSnapshot.Ring {
        .init(alarmID: UUID(), isNap: false, name: "",
              schedule: .wallClock(hour: hour, minute: minute, repeatDays: weekly ? AlarmWeekday.allCases : []))
    }

    private func fixed(_ date: Date, id: UUID = UUID(), nap: Bool = false) -> WidgetSnapshot.Ring {
        .init(alarmID: id, isNap: nap, name: "", schedule: .fixed(date))
    }

    @Test func travel() throws {
        let start = try instant("2026-12-21T04:30:00Z")
        let london = try calendar("Europe/London")
        let paris = try calendar("Europe/Paris")
        let first = try instant("2026-12-21T06:00:00Z")
        let second = first.addingTimeInterval(3600)
        let one = WidgetSnapshot(publishedAt: start, rings: [wall(7, 0, weekly: false)])
        let weekly = WidgetSnapshot(publishedAt: start, rings: [wall(7, 0)])
        for (zone, date) in [(london, second), (paris, first)] {
            for snapshot in [one, weekly] {
                #expect(NextRingResolver.rings(in: snapshot, after: start, calendar: zone).first?.date == date)
            }
            #expect(NextRingResolver.rings(in: one, after: date, calendar: zone).isEmpty)
            let absolute = WidgetSnapshot(publishedAt: start, rings: [
                fixed(first, nap: true), fixed(second), fixed(second.addingTimeInterval(120))
            ])
            let moments = NextRingResolver.rings(in: absolute, after: start, calendar: zone).map(\.date)
            #expect(moments == [first, second, second.addingTimeInterval(120)])
        }
        let ringing = ScheduledAlarm(id: UUID(), state: .alerting, schedule: .relative(hour: 7, minute: 0, repeatDays: []))
        let snapshot = WidgetSnapshotBuilder.make(
            registrations: [ringing], alarms: [UserAlarm(id: ringing.id)], sessions: [:], pendingDisarmIDs: [], now: first
        )
        #expect(NextRingResolver.rings(in: snapshot, after: first, calendar: london).isEmpty)
    }

    @Test func travelAfterTheOriginalRingDoesNotPromiseTomorrow() throws {
        let paris = try calendar("Europe/Paris")
        let start = try instant("2026-12-21T06:30:00Z")
        let fire = try instant("2026-12-21T07:00:00Z")
        let snapshot = WidgetSnapshot(publishedAt: start, rings: [wall(7, 0, weekly: false)],
                                      timeZoneIdentifier: "Europe/London")
        let before = NextRingTimeline(snapshot: snapshot, now: start, calendar: paris)
        #expect(before.entries.last == .init(date: fire, state: .unavailable))
        let now = fire.addingTimeInterval(30)
        let after = NextRingTimeline(snapshot: snapshot, now: now, calendar: paris)
        #expect(after.entries == [.init(date: now, state: .unavailable)])
    }

    @Test @MainActor func oneTimeTravelNeedsARegistrationAfterTheLocalOccurrence() async throws {
        let london = try calendar("Europe/London")
        let paris = try calendar("Europe/Paris")
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = WidgetSnapshotStore(defaults: defaults)
        let alarm = wall(7, 0, weekly: false)
        for (origin, destination, start, fire, delay) in [
            (paris, london, "2026-12-21T06:30:00Z", "2026-12-21T07:00:00Z", 30.0),
            (paris, london, "2026-12-21T06:30:00Z", "2026-12-21T07:00:00Z", 61.0),
            (london, paris, "2026-12-21T05:30:00Z", "2026-12-21T06:00:00Z", 61.0)
        ] {
            let published = try instant(start)
            let localFire = try instant(fire)
            let now = localFire.addingTimeInterval(delay)
            let initial = WidgetSnapshot(publishedAt: published, rings: [alarm], timeZoneIdentifier: origin.timeZone.identifier)
            let before = NextRingTimeline(snapshot: initial, now: published, calendar: destination)
            #expect(before.entries.last == .init(date: localFire, state: .unavailable))
            let stale = NextRingTimeline(snapshot: initial, now: now, calendar: destination)
            #expect(stale.entries == [.init(date: now, state: .unavailable)])
            var other = initial
            other.rings.append(fixed(now.addingTimeInterval(120)))
            #expect(NextRingTimeline(snapshot: other, now: now, calendar: destination).entries == stale.entries)

            store.write(initial)
            let publisher = WidgetSnapshotPublisher(store: store, read: {
                WidgetSnapshot(publishedAt: now, rings: [alarm], timeZoneIdentifier: destination.timeZone.identifier)
            }, reload: {})
            await publisher.refresh().value
            let fresh = try #require(store.read())
            #expect(fresh.rings.first?.oneTimeReference == now)
            #expect(fresh.timeZoneIdentifier == destination.timeZone.identifier)
            let next = NextRingResolver.rings(in: fresh, after: now, calendar: destination)
            #expect(next.first?.date == localFire.addingTimeInterval(86400))
            let timeline = NextRingTimeline(snapshot: fresh, now: now, calendar: destination)
            #expect(timeline.entries.first?.state == .rings(next))

            let alert = ScheduledAlarm(id: alarm.alarmID, state: .alerting,
                                       schedule: .relative(hour: 7, minute: 0, repeatDays: []))
            let ringing = WidgetSnapshotBuilder.make(
                registrations: [alert], alarms: [UserAlarm(id: alarm.alarmID)],
                sessions: [:], pendingDisarmIDs: [], now: now
            )
            #expect(NextRingTimeline(snapshot: ringing, now: now, calendar: destination).entries.first?.state == .empty)
        }
    }

    @Test func berlinDaylightSaving() throws {
        let zone = try calendar("Europe/Berlin")
        for (start, early, normal) in [
            ("2026-03-28T22:00:00Z", "2026-03-29T01:00:00Z", "2026-03-29T05:00:00Z"),
            ("2026-10-24T21:00:00Z", "2026-10-25T00:30:00Z", "2026-10-25T06:00:00Z")
        ] {
            let now = try instant(start)
            let snapshot = WidgetSnapshot(publishedAt: now, rings: [wall(2, 30), wall(7, 0)])
            let dates = NextRingResolver.rings(in: snapshot, after: now, calendar: zone).map(\.date)
            let expected = try [instant(early), instant(normal)]
            #expect(dates == expected)
            let after = NextRingResolver.rings(in: snapshot, after: expected[0], calendar: zone)
            #expect(after.first?.date == expected[1])
        }
    }

    @Test func midnightPassesAndCutoff() throws {
        let calendar = try calendar("UTC")
        let now = try instant("2026-12-21T23:00:00Z")
        let id = UUID()
        let snapshot = WidgetSnapshot(publishedAt: now, rings: [
            fixed(now.addingTimeInterval(4000), id: id), fixed(now.addingTimeInterval(1000), id: id),
            fixed(now.addingTimeInterval(2000))
        ])
        let timeline = NextRingTimeline(snapshot: snapshot, now: now, calendar: calendar)
        #expect(timeline.entries.map { $0.date.timeIntervalSince(now) } == [0, 1000, 2000, 3600, 4000, 90000, 172800])
        guard case .rings(let rings) = timeline.entries.first?.state else {
            Issue.record("Expected initial rings")
            return
        }
        #expect(rings.map { $0.date.timeIntervalSince(now) } == [1000, 2000])
        #expect(timeline.entries[4].state == .empty)
        #expect(timeline.entries.last?.state == .unavailable)
        #expect(timeline.reloadAt == now.addingTimeInterval(3600))
        let crowded = WidgetSnapshot(publishedAt: now, rings: (1...20).map { fixed(now.addingTimeInterval(Double($0 * 60))) })
        let capped = NextRingTimeline(snapshot: crowded, now: now, calendar: calendar)
        #expect(capped.entries.count == 12)
        #expect(capped.entries.last == .init(date: now.addingTimeInterval(660), state: .unavailable))
        #expect(capped.reloadAt == now.addingTimeInterval(360))
        if case .rings(let first) = capped.entries[0].state { #expect(first.count == 3) }
        let missing = NextRingTimeline(snapshot: nil, now: now, calendar: calendar)
        #expect(missing.entries == [.init(date: now, state: .unavailable)])
        #expect(missing.reloadAt == now.addingTimeInterval(900))
    }

    @Test func reloadAtImminentDeadline() throws {
        let now = try instant("2026-12-21T04:30:00Z")
        let zone = try calendar("UTC")
        for seconds in [1.0, 300.0, 301.0] {
            let deadline = now.addingTimeInterval(seconds)
            var projection = wall(7, 0)
            projection.startsAfter = deadline
            let snapshot = WidgetSnapshot(publishedAt: now, rings: [projection])
            let timeline = NextRingTimeline(snapshot: snapshot, now: now, calendar: zone)
            #expect(timeline.reloadAt == (seconds <= 300 ? deadline : now.addingTimeInterval(1)))
        }
    }

    @Test func labelsAcrossMidnightAndShortDay() throws {
        let zone = try calendar("Europe/Berlin")
        let start = try instant("2026-03-28T22:59:00Z")
        for (days, expected) in [(0, NextRingDay.today), (1, .tomorrow), (2, .weekday),
                                 (6, .weekday), (7, .dated), (14, .dated)] {
            let day = try #require(zone.date(byAdding: .day, value: days, to: start))
            #expect(NextRingDay.label(for: day, from: start, calendar: zone) == expected)
        }
    }

    @Test func invalidSnapshots() throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = WidgetSnapshotStore(defaults: defaults)
        #expect(store.read() == nil)
        defaults.set(Data([0]), forKey: WidgetSnapshotStore.key)
        #expect(store.read() == nil)
        defaults.set(Data(#"{"publishedAt":42,"rings":[],"version":2,"timeZoneIdentifier":"UTC"}"#.utf8), forKey: WidgetSnapshotStore.key)
        #expect(store.read() == nil)
        let snapshot = WidgetSnapshot(publishedAt: Date(timeIntervalSinceReferenceDate: 42), rings: [wall(7, 0)])
        store.write(snapshot)
        #expect(store.read() == snapshot)
        store.write(nil)
        #expect(store.read() == nil)
    }
}
