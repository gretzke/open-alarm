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
        let dates = timeline.entries.map { $0.date.timeIntervalSince(now) }
        #expect(Set(dates).isSuperset(of: [0, 1000, 2000, 3600, 4000, 90000, 172800]))
        #expect(dates.filter { $0 == 3600 }.count == 1)
        guard case .rings(let rings) = timeline.entries.first?.state else {
            Issue.record("Expected initial rings")
            return
        }
        #expect(rings.map { $0.date.timeIntervalSince(now) } == [1000, 2000])
        #expect(timeline.entries.first { $0.date == now.addingTimeInterval(4000) }?.state == .empty)
        #expect(timeline.entries.last?.state == .unavailable)
        #expect(timeline.reloadAt == now.addingTimeInterval(3600))
        let crowded = WidgetSnapshot(publishedAt: now, rings: (1...601).map { fixed(now.addingTimeInterval(Double($0 * 3))) })
        let capped = NextRingTimeline(snapshot: crowded, now: now, calendar: calendar)
        #expect(capped.entries.count == 600)
        #expect(capped.entries.last == .init(date: now.addingTimeInterval(1797), state: .unavailable))
        #expect(capped.reloadAt == now.addingTimeInterval(1497))
        if case .rings(let first) = capped.entries[0].state { #expect(first.count == 3) }
        let missing = NextRingTimeline(snapshot: nil, now: now, calendar: calendar)
        #expect(missing.entries == [.init(date: now, state: .unavailable)])
        #expect(missing.reloadAt == now.addingTimeInterval(900))
    }

    private func timeline(_ offsets: [TimeInterval], from now: Date, zone: String = "UTC") throws -> NextRingTimeline {
        let snapshot = WidgetSnapshot(publishedAt: now, rings: offsets.map { fixed(now.addingTimeInterval($0)) })
        return try NextRingTimeline(snapshot: snapshot, now: now, calendar: calendar(zone))
    }

    @Test func minutesAlignToTheRing() throws {
        let now = try instant("2026-12-21T04:44:37Z")
        let ring = try instant("2026-12-21T07:00:00Z")
        let entries = try timeline([ring.timeIntervalSince(now)], from: now).entries
        #expect(entries.first?.date == now)
        #expect(entries.compactMap(\.countdownMinutes) == Array((1...136).reversed()))
        let boundaries = (0...135).reversed().map { ring.addingTimeInterval(-Double($0 * 60)) }
        #expect(entries.dropFirst().prefix(136).map(\.date) == boundaries)
        #expect(entries.first { $0.date == ring } == .init(date: ring, state: .empty))
    }

    @Test func countdownStartsNineHoursBeforeTheRing() throws {
        let window = NextRingTimeline.countdownWindow
        #expect(window == 32400)
        let now = try instant("2026-12-21T04:00:00Z")
        for delay in [3600.0, 1] {
            let later = try timeline([window + delay], from: now)
            #expect(later.entries.prefix(2).map(\.date) == [now, now.addingTimeInterval(delay)])
            #expect(later.entries.prefix(2).map(\.countdownMinutes) == [nil, 540])
        }
        for offset in [window, 7200, 1] {
            let near = try timeline([offset], from: now)
            #expect(near.entries.first?.countdownMinutes == Int(ceil(offset / 60)))
            #expect(near.entries.first { $0.state == .empty }?.date == now.addingTimeInterval(offset))
        }
        let ring = NextRing(id: UUID(), isNap: false, name: "", date: now, isFixed: true)
        #expect(NextRingTimeline.countdownMinutes(for: ring, at: now) == nil)
        #expect(NextRingTimeline.countdownMinutes(for: ring, at: now.addingTimeInterval(1)) == nil)
    }

    @Test func countdownOfTheSecondRing() throws {
        let now = try instant("2026-12-21T04:00:00Z")
        let apart = try timeline([3600, 43200], from: now)
        #expect(apart.entries.dropFirst(59).prefix(3).map(\.countdownMinutes) == [1, nil, 540])
        #expect(apart.entries.dropFirst(61).first?.date == now.addingTimeInterval(10800))
        let close = try timeline([3600, 7200], from: now)
        #expect(close.entries.dropFirst(59).prefix(2).map(\.countdownMinutes) == [1, 60])
    }

    @Test func countdownAtMidnightAndCutoff() throws {
        let now = try instant("2026-12-21T20:00:00Z")
        let midnight = 14400.0
        let ring = midnight + NextRingTimeline.countdownWindow
        let shared = try timeline([ring], from: now)
        #expect(shared.entries.prefix(3).map { $0.date.timeIntervalSince(now) } == [0, midnight, midnight + 60])
        #expect(shared.entries.prefix(2).map(\.countdownMinutes) == [nil, 540])

        for offset in [3600.0, 3599, 3601] {
            var projection = wall(6, 0)
            projection.startsAfter = now.addingTimeInterval(3600)
            let snapshot = WidgetSnapshot(publishedAt: now, rings: [
                projection, fixed(now.addingTimeInterval(offset + NextRingTimeline.countdownWindow))
            ])
            let cut = try NextRingTimeline(snapshot: snapshot, now: now, calendar: calendar("UTC"))
            #expect(cut.entries.last == .init(date: now.addingTimeInterval(3600), state: .unavailable))
            #expect(cut.entries.map { $0.date.timeIntervalSince(now) } == (offset < 3600 ? [0, 3599, 3600] : [0, 3600]))
        }
    }

    @Test func countdownsStayWithinTheEntryCap() throws {
        let now = try instant("2026-12-21T00:00:00Z")
        for hours in [[9.5, 19], [9.5, 19, 28.5, 38, 47.5], [10, 24, 38], [28, 37.5]] {
            let offsets = hours.map { $0 * 3600 }
            let entries = try timeline(offsets, from: now).entries
            #expect(entries.count <= 600)
            #expect(entries.last == .init(date: now.addingTimeInterval(172800), state: .unavailable))
            #expect(entries.compactMap(\.countdownMinutes) == Array((1...540).reversed()))
            #expect(zip(entries, entries.dropFirst()).allSatisfy { $0.date < $1.date })
            let coarse = entries.filter { $0.date >= now.addingTimeInterval(offsets[0]) }
            #expect(coarse.allSatisfy { $0.countdownMinutes == nil })
            #expect(Set(coarse.map { $0.date.timeIntervalSince(now) }).isSuperset(of: offsets))
        }
    }

    @Test(arguments: [1, 5])
    func dailyTimelineBuildTime(count: Int) throws {
        let now = try instant("2026-12-21T00:00:00Z")
        let zone = try calendar("UTC")
        let snapshot = WidgetSnapshot(publishedAt: now, rings: (0..<count).map { wall(9 + $0, 0) })
        let start = ContinuousClock.now
        let entries = NextRingTimeline(snapshot: snapshot, now: now, calendar: zone).entries
        print("Timeline for \(count) daily alarms took \(start.duration(to: .now)) for \(entries.count) entries")
        #expect(entries.compactMap(\.countdownMinutes).count == 540)
    }

    @Test(arguments: ["en", "de"])
    func countdownText(language: String) {
        let locale = Locale(identifier: language)
        let values = [135, 61, 60, 59, 45, 1]
        let narrow = values.map { NextRingTimeline.countdownText(minutes: $0, locale: locale, width: .narrow) }
        let condensed = values.map { NextRingTimeline.countdownText(minutes: $0, locale: locale, width: .condensedAbbreviated) }
        if language == "en" {
            #expect(narrow == ["2h 15m", "1h 1m", "1h", "59m", "45m", "1m"])
            #expect(condensed == ["2 hr 15 min", "1 hr 1 min", "1 hr", "59 min", "45 min", "1 min"])
        } else {
            #expect(narrow == ["2h 15min", "1h 1min", "1h", "59min", "45min", "1min"])
            #expect(condensed == ["2 Std. 15 Min.", "1 Std. 1 Min.", "1 Std.", "59 Min.", "45 Min.", "1 Min."])
        }
    }

    @Test func countdownOnShortAndLongNights() throws {
        for (start, ring) in [("2026-03-28T18:00:00Z", "2026-03-29T05:00:00Z"),
                              ("2026-10-24T18:00:00Z", "2026-10-25T06:00:00Z")] {
            let now = try instant(start)
            let snapshot = WidgetSnapshot(publishedAt: now, rings: [wall(7, 0)])
            let timeline = try NextRingTimeline(snapshot: snapshot, now: now, calendar: calendar("Europe/Berlin"))
            let begin = try instant(ring).addingTimeInterval(-32400)
            #expect(timeline.entries.contains { $0.date == begin })
        }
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
