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
        #expect(timeline.entries.map { $0.rows?.first?.state } == [.skipped, .on, .ringing, nil])
        #expect(timeline.entries[1].rows?.first == row(at: monday))
        #expect(timeline.entries[2].date == tuesday)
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
