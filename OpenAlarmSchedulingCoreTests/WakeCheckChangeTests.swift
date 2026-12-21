import XCTest

@testable import OpenAlarmSchedulingCore

extension TodoVerificationTests {
    func testOneTimeEditsSurviveBackupTasksWhenChecksTurnOff() async throws {
        for kind in [AlarmKind.kept, .disposable, .repeating] {
            let o = try await prepare(kind)
            try await ring(o)
            try await stopForTasks(o)
            await o.store.completeDisarmChallenge(for: o.id)
            var draft = AlarmDraft(alarm: o.alarm)
            draft.repeatDays = []
            draft.setDeleteAfterUse(kind == .disposable)
            draft.time = .now.addingTimeInterval(7200)
            try await o.store.updateAlarm(o.alarm, with: draft)
            let edited = try XCTUnwrap(o.store.alarms.first)
            try await changeSettings(o, .disable)
            try ringAndStop(o.id)
            await o.store.handleAppOpened()
            await o.store.completeDisarmChallenge(for: o.id)
            XCTAssertNil(o.store.wakeCheckSessions[o.id])
            XCTAssertEqual(persistence.loadUserAlarms().first?.isEnabled, true)
            assertRegistration(o, schedule: .runtimeSchedule(for: edited), settings: effectiveDefaults(o))
        }
    }

    func testSettingsReplaceOnlyFutureBridgesDuringCheck() async throws {
        for snoozed in [false, true] {
            let o = try await prepare(.repeating)
            try await startCheck(o.store, o.id)
            var draft = AlarmDraft(alarm: o.alarm)
            draft.time = .now.addingTimeInterval(120)
            try await o.store.updateNextAlarmOccurrence(o.alarm, with: draft)
            let bridge = Occurrence(kind: .modified, alarm: try XCTUnwrap(o.store.alarms.first), store: o.store)
            try makeDue(bridge.id)
            try await ring(bridge, observed: false)
            if snoozed { try await snooze(bridge, observed: false) }
            let start = manager.calls.count
            try await changeSettings(bridge)
            let calls = manager.calls.dropFirst(start)
            for id in [bridge.id, o.id] {
                XCTAssertFalse(calls.contains(.stop(id)) || calls.contains(.cancel(id)) || calls.contains(.schedule(id)))
            }
            XCTAssertEqual(manager.alerting.contains(bridge.id), !snoozed)
            let ids = try XCTUnwrap(o.store.alarms.first?.activeOverride?.bridgeAlarmIDs)
            XCTAssertTrue(ids.contains(bridge.id))
            XCTAssertEqual(Set(manager.requests.keys), Set(ids).union([o.id]))
            for id in ids where id != bridge.id {
                let date = try XCTUnwrap(references.reference(alarmKitID: id)?.expectedFireDate)
                assertRegistration(bridge, schedule: .fixed(date), settings: effectiveDefaults(o), id: id)
            }
        }
    }
}
