import Foundation
import Testing
@testable import OpenAlarmSchedulingCore

struct AlarmListTimelineTests {
    private var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        return calendar
    }

    @Test func skipEndsBeforeFirstBridgeAndCutoff() throws {
        let start = Date(timeIntervalSince1970: 4 * 86400)
        let monday = start.addingTimeInterval(7 * 3600)
        let tuesday = monday.addingTimeInterval(86400)
        let bridge = UUID()
        let extraBridge = UUID()
        let alarm = UserAlarm(trigger: .time(hour: 7, minute: 0), recurrence: .weekly(AlarmWeekday.allCases),
                              isEnabled: false, activeOverride: .init(kind: .skipNext, bridgeAlarmIDs: [bridge, extraBridge],
                                                                     restoreAnchorDate: monday))
        let registration = ScheduledAlarm(id: bridge, state: .scheduled, schedule: .fixed(tuesday))
        let evidence = AlarmWidgetEvidence()
        func row(at date: Date) -> WidgetSnapshot.Row {
            evidence.row(for: alarm, registrations: [registration], session: nil, pending: [], now: date, calendar: calendar)
        }
        func state(
            shift: TimeInterval = 0, extra: AlarmSchedule? = nil, status: ScheduledAlarm.State = .scheduled
        ) -> WidgetSnapshot.Row.State {
            var registrations = [ScheduledAlarm(id: bridge, state: .scheduled, schedule: .fixed(tuesday.addingTimeInterval(shift)))]
            if let extra {
                registrations.append(.init(id: extraBridge, state: status, schedule: extra))
            }
            return evidence.row(for: alarm, registrations: registrations, session: nil, pending: [],
                                now: start, calendar: calendar).state
        }
        #expect(state(shift: 1) == .skipped)
        #expect(state(shift: -0.5) == .skipped)
        #expect(state(shift: 1.1) == .mismatch)
        #expect(state(extra: .fixed(monday.addingTimeInterval(-0.8))) == .mismatch)
        #expect(state(extra: .fixed(monday.addingTimeInterval(1.1))) == .mismatch)
        #expect(state(extra: .fixed(start.addingTimeInterval(-1))) == .ringing)
        #expect(state(extra: .fixed(start.addingTimeInterval(-5))) == .ringing)
        #expect(state(extra: .fixed(start.addingTimeInterval(-5.1))) == .skipped)
        #expect(state(extra: .fixed(tuesday.addingTimeInterval(3600))) == .skipped)
        #expect(state(extra: .fixed(tuesday.addingTimeInterval(3600)), status: .paused) == .mismatch)
        #expect(state(extra: .relative(hour: 7, minute: 0, repeatDays: [])) == .mismatch)
        let snapshot = WidgetSnapshot(publishedAt: start, rings: [
            .init(alarmID: alarm.id, isNap: false, name: "", schedule: .fixed(tuesday))
        ], rows: [row(at: start)])
        let timeline = AlarmListTimeline(snapshot: snapshot, now: start, calendar: calendar)
        #expect(timeline.entries.filter { $0.countdowns.isEmpty }.map { $0.rows?.first?.state } == [.skipped, .on, .ringing, nil])
        #expect(timeline.entries[1].rows?.first == row(at: monday))
        #expect(timeline.entries.first { $0.rows?.first?.state == .ringing }?.date == tuesday)
        #expect(timeline.entries.last?.date == start.addingTimeInterval(48 * 3600))
        #expect(AlarmListTimeline(snapshot: snapshot, now: tuesday, calendar: calendar).entries.first?.rows?.first?.state == .ringing)
        #expect(AlarmListTimeline(snapshot: nil, now: start, calendar: calendar).entries.first?.rows == nil)
    }

    @Test func rowOrderAndOverflow() {
        let alarms = (0..<9).map { UserAlarm(trigger: .time(hour: $0, minute: 0), isEnabled: false) }
        let snapshot = WidgetSnapshotBuilder.make(registrations: [], alarms: alarms.reversed() + [
            UserAlarm(type: .nap(.init(durationMinutes: 5))), UserAlarm(type: .tryOut)
        ], sessions: [:], pendingDisarmIDs: [], now: .now)
        var rows = snapshot.rows
        #expect(rows.map(\.id) == alarms.map(\.id))
        rows[7].state = .mismatch
        rows[8].state = .tasks
        #expect(WidgetSnapshot.Row.visible(rows, slots: 3).map(\.hour) == [8, 7])
        #expect(WidgetSnapshot.Row.visible(rows, slots: 9) == rows)
        for i in 1...6 { rows[i].state = .ringing }
        #expect(WidgetSnapshot.Row.visible(rows, slots: 6).map(\.hour) == [1, 2, 3, 4, 5])
    }

    @Test func revisions() {
        var alarm = UserAlarm()
        var revisions: Set<String> = []
        func check() { #expect(revisions.insert(WidgetSnapshot.Row.revision(for: alarm)).inserted) }
        check()
        alarm.trigger = .time(hour: 1, minute: 0)
        check()
        alarm.trigger = .time(hour: 1, minute: 15)
        check()
        alarm.recurrence = .weekly([.monday])
        check()
        alarm.isEnabled = false
        check()
        alarm.activeOverride = .init(kind: .skipNext, bridgeAlarmIDs: [], restoreAnchorDate: .now)
        check()
        alarm.activeOverride?.kind = .modifyNext
        check()
        alarm.activeOverride?.bridgeAlarmIDs = [UUID()]
        check()
        alarm.nextTriggerOverrideDate = .now
        check()
        alarm.updatedAt.addTimeInterval(1)
        check()
    }
}

extension AlarmListTimelineTests {
    private func daily(_ hour: Int, state: WidgetSnapshot.Row.State = .on) -> WidgetSnapshot.Row {
        .init(id: UUID(), hour: hour, minute: 0, repeatDays: AlarmWeekday.allCases,
              state: state, canSkip: state == .on, revision: "")
    }

    private func timeline(_ rows: [WidgetSnapshot.Row], now: Date, minuteBudget: Int = 540) -> AlarmListTimeline {
        let rings = rows.map {
            WidgetSnapshot.Ring(alarmID: $0.id, isNap: false, name: "",
                                schedule: .wallClock(hour: $0.hour, minute: $0.minute, repeatDays: $0.repeatDays))
        }
        let snapshot = WidgetSnapshot(publishedAt: now, rings: rings, rows: rows)
        return AlarmListTimeline(snapshot: snapshot, now: now, calendar: calendar, minuteBudget: minuteBudget)
    }

    @Test func countdownAlignsToRingAndStopsAtOne() throws {
        let row = daily(8)
        let now = Date(timeIntervalSinceReferenceDate: 700)
        let ring = now.addingTimeInterval(468 * 60 + 20)
        let entries = timeline([row], now: now).entries
        #expect(entries.first?.countdowns[row.id] == 469)
        #expect(entries.dropFirst().first?.date == now.addingTimeInterval(20))
        #expect(entries.dropFirst().first?.countdowns[row.id] == 468)
        #expect(entries.compactMap { $0.countdowns[row.id] } == Array((1...469).reversed()))
        let ringing = try #require(entries.first { $0.date == ring })
        #expect(ringing.rows?.first?.state == .ringing)
        #expect(ringing.countdowns.isEmpty)
    }

    @Test func travelAfterTheOriginalRingDoesNotPromiseTomorrow() throws {
        var paris = calendar
        paris.timeZone = try #require(TimeZone(identifier: "Europe/Paris"))
        let start = try #require(ISO8601DateFormatter().date(from: "2026-12-21T06:30:00Z"))
        let cutoff = start.addingTimeInterval(30 * 60)
        let once = WidgetSnapshot.Row(id: UUID(), hour: 7, minute: 0, repeatDays: [], state: .on, canSkip: false, revision: "")
        let other = daily(9)
        let snapshot = WidgetSnapshot(publishedAt: start, rings: [
            .init(alarmID: once.id, isNap: false, name: "", schedule: .wallClock(hour: 7, minute: 0, repeatDays: [])),
            .init(alarmID: other.id, isNap: false, name: "", schedule: .wallClock(hour: 9, minute: 0, repeatDays: other.repeatDays))
        ], timeZoneIdentifier: "Europe/London", rows: [once, other])
        let entries = AlarmListTimeline(snapshot: snapshot, now: start, calendar: paris).entries
        #expect(entries.first?.countdowns == [other.id: 90])
        #expect(entries.first { $0.date == cutoff }?.rows == snapshot.rows)
        #expect(entries.filter { $0.date >= cutoff }.allSatisfy { $0.countdowns.isEmpty })

        let evening = cutoff.addingTimeInterval(14 * 3600) // 22:00 in Paris
        let stale = AlarmListTimeline(snapshot: snapshot, now: evening, calendar: paris)
        #expect(stale.entries.first?.rows?.first == once)
        #expect(stale.entries.allSatisfy { $0.countdowns.isEmpty })
    }

    @Test func onlyEnabledRowsInsideWindowCountDown() {
        let now = Date(timeIntervalSinceReferenceDate: 0)
        let far = daily(10)
        let rows = [daily(2, state: .off), daily(3, state: .skipped), daily(4, state: .tasks), far]
        let entries = timeline(rows, now: now).entries
        #expect(entries.first?.countdowns == [:])
        #expect(entries.dropFirst().first?.date == now.addingTimeInterval(3600))
        #expect(entries.dropFirst().first?.countdowns == [far.id: 540])
        #expect(entries.allSatisfy { $0.countdowns.keys.allSatisfy { $0 == far.id } })
    }

    @Test(arguments: [180, 540]) func rowsShareMinuteStepsAndBudget(budget: Int) throws {
        let now = Date(timeIntervalSinceReferenceDate: 0)
        let first = daily(7), second = daily(8), later = daily(10)
        let entries = timeline([first, second, later], now: now, minuteBudget: budget).entries
        #expect(entries.first?.countdowns == [first.id: 420, second.id: 480])
        #expect(entries.allSatisfy { $0.countdowns.values.allSatisfy { $0 > 0 } })
        #expect(zip(entries, entries.dropFirst()).allSatisfy { $0.date < $1.date })
        #expect(entries.count <= 600)
        #expect(entries.filter { !$0.countdowns.isEmpty }.count == budget)
        #expect(entries.dropFirst(budget).allSatisfy { $0.countdowns.isEmpty })
        let lastRing = try #require(entries.first { $0.date == now.addingTimeInterval(10 * 3600) })
        #expect(lastRing.rows?.last?.state == .ringing)
        #expect(entries.last?.rows == nil)
    }

    @Test func firstUnrepresentedTransitionIsUnavailable() {
        let start = Date(timeIntervalSinceReferenceDate: 0)
        let rows = (0..<14).map {
            WidgetSnapshot.Row(id: UUID(), hour: $0, minute: 0, repeatDays: [], state: .on, canSkip: false, revision: "")
        }
        let rings = rows.map {
            WidgetSnapshot.Ring(alarmID: $0.id, isNap: false, name: "",
                                schedule: .fixed(start.addingTimeInterval(Double($0.hour + 1) * 60)))
        }
        let snapshot = WidgetSnapshot(publishedAt: start, rings: rings, rows: rows)
        let timeline = AlarmListTimeline(snapshot: snapshot, now: start, calendar: calendar)
        #expect(timeline.entries.count == 12)
        #expect(timeline.entries.last?.rows == nil)
        #expect(timeline.entries.last?.date == start.addingTimeInterval(660))
        #expect(timeline.reloadAt == start.addingTimeInterval(360))
    }
}
