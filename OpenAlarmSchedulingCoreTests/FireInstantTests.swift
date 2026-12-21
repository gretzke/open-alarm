import XCTest

@testable import OpenAlarmSchedulingCore

@MainActor
final class FireInstantTests: ActiveOccurrenceTestCase {
    override var initialSettings: SharedAlarmSettings {
        var settings = super.initialSettings
        settings.tasks = []
        settings.wakeUpCheckEnabled = false
        return settings
    }

    private func scheduled(_ kind: AlarmKind, seconds: TimeInterval = 1) async throws -> Occurrence {
        let o = try await prepare(kind, age: 180)
        let due = try XCTUnwrap(references.reference(alarmKitID: o.id)?.expectedFireDate)
        guardTime = due.addingTimeInterval(seconds)
        return o
    }

    func testScheduledParentAndBridgeStayUntilStop() async throws {
        for kind in [AlarmKind.repeating, .modified] {
            for action in ["settings", "edit", "modify", "skip"] {
                let o = try await scheduled(kind)
                var draft = AlarmDraft(alarm: o.alarm)
                draft.time = weeklyEditTime()
                let start = manager.calls.count
                switch action {
                case "settings": try await changeSettings(o)
                case "edit": try await o.store.updateAlarm(o.alarm, with: draft)
                case "modify": try await o.store.updateNextAlarmOccurrence(o.alarm, with: draft)
                default: try await o.store.setAlarmEnabled(o.alarm, enabled: false, skipNext: true)
                }
                let calls = manager.calls.dropFirst(start)
                XCTAssertFalse(calls.contains(.stop(o.id)) || calls.contains(.cancel(o.id)) || calls.contains(.schedule(o.id)),
                               "\(kind) \(action)")
                manager.alerting.insert(o.id)
                try await performStopIntent(o.id)
                let saved = try XCTUnwrap(persistence.loadUserAlarms().first)
                if action == "edit" || (kind == .repeating && action == "settings") {
                    assertRegistration(o, schedule: .runtimeSchedule(for: saved), settings: effectiveDefaults(o), id: saved.id)
                    XCTAssertNil(saved.activeOverride)
                } else {
                    XCTAssertNil(manager.requests[saved.id])
                    let ids = try XCTUnwrap(saved.activeOverride?.bridgeAlarmIDs)
                    let backstop = BackstopSlotStore.backstopID(forParent: saved.id, defaults: defaults)
                    let future = Set(ids).subtracting([o.id])
                    XCTAssertEqual(Set(manager.requests.keys), future.union([backstop].compactMap { $0 }))
                    XCTAssertEqual(future.count, 5)
                    for id in future {
                        let date = try XCTUnwrap(references.reference(alarmKitID: id)?.expectedFireDate)
                        assertRegistration(o, schedule: .fixed(date), settings: effectiveDefaults(o), id: id)
                    }
                }
            }
        }
    }

    func testStopReadsRegistrationsOnceBeforeSilencing() async throws {
        for kind in [AlarmKind.repeating, .modified] {
            let o = try await prepare(kind)
            try await ring(o, observed: false)
            let reads = manager.readCount
            let fire = try XCTUnwrap(references.reference(alarmKitID: o.id)?.expectedFireDate)
            try await performStopIntent(o.id)
            XCTAssertEqual(manager.readsAtLastStop, reads + 1)
            XCTAssertEqual(LastRingStore.date(for: o.alarm.id, defaults: defaults), fire)
        }
    }

    func testSkipJustAfterCompletion() async throws {
        let o = try await scheduled(.repeating, seconds: 4)
        try await ring(o)
        try await performStopIntent(o.id)
        await o.store.handleAppOpened()
        await o.store.completeDisarmChallenge(for: o.id)
        try await o.store.setAlarmEnabled(o.alarm, enabled: false, skipNext: true)
        XCTAssertNil(manager.requests[o.id])
        guardTime = nil
        await o.store.handleAppOpened()
        XCTAssertEqual(manager.requests.count, 5)
    }

    func testRowRightAfterCreationInTheCurrentMinute() async throws {
        let o = try await scheduled(.repeating, seconds: 2)
        let now = try XCTUnwrap(guardTime)
        let next = try XCTUnwrap(Calendar.current.date(byAdding: .day, value: 1, to: now.addingTimeInterval(-2)))
        references.record(AlertReference(expectedFireDate: next, ringtoneID: initialSettings.ringtoneID,
                                         parentAlarmID: o.id), alarmKitID: o.id)
        XCTAssertFalse(o.store.isRunning(o.alarm))
        let snapshot = try persistence.widgetSnapshot(registrations: manager.alarms, now: now)
        XCTAssertEqual(snapshot.rows.first?.state, .on)
        XCTAssertEqual(snapshot.rows.first?.nextOccurrence, next)
    }

    func testRingAfterEastwardTravelIsProtected() async throws {
        let o = try await scheduled(.repeating)
        let now = try XCTUnwrap(guardTime)
        // The date was calculated in a zone one hour further west.
        references.record(AlertReference(expectedFireDate: now.addingTimeInterval(3599), ringtoneID: initialSettings.ringtoneID,
                                         parentAlarmID: o.id), alarmKitID: o.id)
        let calls = manager.calls
        try await changeSettings(o)
        XCTAssertEqual(manager.calls, calls)
    }

    func testDeferredChangeRecoveredOnOpen() async throws {
        let o = try await scheduled(.repeating)
        try await changeSettings(o)
        XCTAssertTrue(try XCTUnwrap(o.store.alarms.first).changedWhileRunning)
        guardTime = nil
        await o.store.handleAppOpened()
        XCTAssertFalse(try XCTUnwrap(o.store.alarms.first).changedWhileRunning)
        assertRegistration(o, schedule: .runtimeSchedule(for: o.alarm), settings: effectiveDefaults(o))
        let calls = manager.calls
        await o.store.handleAppOpened()
        XCTAssertEqual(manager.calls, calls)
    }

    func testImmediateOutsideWindowOrOnWrongWeekdayOrOneTime() async throws {
        for kind in [AlarmKind.repeating, .kept, .modified] {
            let o = try await scheduled(kind, seconds: kind == .kept ? 1 : 10)
            let start = manager.calls.count
            try await changeSettings(o)
            XCTAssertTrue(manager.calls.dropFirst(start).contains(.cancel(o.id)))
        }
        let o = try await scheduled(.repeating)
        let fire = try XCTUnwrap(guardTime)
        let otherDay = try XCTUnwrap(AlarmWeekday(rawValue: Calendar.current.component(.weekday, from: fire) % 7 + 1))
        let schedule = AlarmSchedule.relative(hour: o.alarm.hour, minute: o.alarm.minute, repeatDays: [otherDay])
        try await register(o.alarm, id: o.id, date: fire, schedule: schedule, settings: initialSettings)
        let start = manager.calls.count
        try await changeSettings(o)
        XCTAssertTrue(manager.calls.dropFirst(start).contains(.cancel(o.id)))
    }
}
