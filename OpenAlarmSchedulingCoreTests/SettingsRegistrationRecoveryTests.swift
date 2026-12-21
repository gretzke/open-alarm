import XCTest

@testable import OpenAlarmSchedulingCore

@MainActor
final class SettingsRegistrationRecoveryTests: ActiveOccurrenceTestCase {
    private func checkRecovery(_ occurrence: Occurrence, restoredOnOpen: Bool = false) async throws {
        if restoredOnOpen {
            assertRegistration(occurrence, schedule: .runtimeSchedule(for: occurrence.alarm), settings: initialSettings)
        } else {
            XCTAssertTrue(manager.requests.isEmpty)
        }
        XCTAssertTrue(occurrence.store.alarms.first?.isEnabled == true)
        let start = manager.calls.count
        try await changeSettings(occurrence)
        let id = occurrence.id
        XCTAssertEqual(Array(manager.calls.dropFirst(start)), [.stop(id), .cancel(id), .schedule(id)])
        assertRegistration(occurrence, schedule: .runtimeSchedule(for: occurrence.alarm),
                           settings: effectiveDefaults(occurrence))
        XCTAssertGreaterThan(try XCTUnwrap(references.reference(alarmKitID: id)).expectedFireDate, .now)
    }

    private func checkFailedSchedule(_ kind: AlarmKind) async throws {
        let occurrence = try await prepare(kind)
        let id = occurrence.id
        let start = manager.calls.count
        manager.failScheduleID = id
        try await occurrence.store.updateAlarm(occurrence.alarm, with: AlarmDraft(alarm: occurrence.alarm))
        manager.failScheduleID = nil
        XCTAssertEqual(manager.calls.dropFirst(start).filter { $0 == .schedule(id) }.count, 2)
        try makeDue(id)
        try await checkRecovery(occurrence)
    }

    func testFailedRepeatingSchedule() async throws {
        try await checkFailedSchedule(.repeating)
    }

    func testFailedKeptSchedule() async throws {
        try await checkFailedSchedule(.kept)
    }

    func testFailedDisposableSchedule() async throws {
        try await checkFailedSchedule(.disposable)
    }

    func testAllBridgesFailed() async throws {
        let occurrence = try await prepare(.repeating)
        let store = occurrence.store
        var draft = AlarmDraft(alarm: occurrence.alarm)
        draft.time = .now.addingTimeInterval(-180)
        var attempted: [UUID: AlertReference] = [:]
        manager.onScheduleFailure = { [references] id in attempted[id] = references.reference(alarmKitID: id) }
        manager.failAllSchedules = true
        try await store.updateNextAlarmOccurrence(occurrence.alarm, with: draft)
        manager.failAllSchedules = false
        let original = try XCTUnwrap(store.alarms.first?.activeOverride)
        for id in original.bridgeAlarmIDs {
            XCTAssertEqual(manager.calls.filter { $0 == .schedule(id) }.count, 2)
        }
        XCTAssertTrue(manager.requests.isEmpty)
        let first = try XCTUnwrap(original.bridgeAlarmIDs.first)
        XCTAssertNil(references.reference(alarmKitID: first))
        // Recreate the stale reference left by older versions.
        references.record(try XCTUnwrap(attempted[first]), alarmKitID: first)
        try makeDue(first)
        try await changeSettings(occurrence)
        let updated = try XCTUnwrap(store.alarms.first?.activeOverride)
        XCTAssertTrue(Set(updated.bridgeAlarmIDs).isDisjoint(with: original.bridgeAlarmIDs))
        XCTAssertEqual(Set(manager.requests.keys), Set(updated.bridgeAlarmIDs))
        let dates = BridgeDateCalculator.bridgeDates(
            hour: occurrence.alarm.hour, minute: occurrence.alarm.minute,
            repeatDays: occurrence.alarm.repeatDays, overrideKind: .modifyNext,
            modifiedTime: (Calendar.current.component(.hour, from: draft.time),
                           Calendar.current.component(.minute, from: draft.time)),
            referenceDate: .now
        )
        for (id, date) in zip(updated.bridgeAlarmIDs, dates.bridgeDates) {
            assertRegistration(occurrence, schedule: .fixed(date), settings: effectiveDefaults(occurrence), id: id)
        }
    }

    func testFailedSettingsReschedule() async throws {
        let occurrence = try await prepare(.repeating, age: 20 * 60)
        let id = occurrence.id
        var attempted: AlertReference?
        manager.onScheduleFailure = { [references] id in attempted = references.reference(alarmKitID: id) }
        manager.failScheduleID = id
        let start = manager.calls.count
        try await changeSettings(occurrence)
        manager.failScheduleID = nil
        XCTAssertEqual(Array(manager.calls.dropFirst(start)), [
            .stop(id), .cancel(id), .schedule(id), .stop(id), .cancel(id), .schedule(id)
        ])
        XCTAssertNil(references.reference(alarmKitID: id))
        // Older versions left the reference behind after a failed settings change.
        references.record(try XCTUnwrap(attempted), alarmKitID: id)
        try makeDue(id)
        try await checkRecovery(occurrence)

        let newer = AlertReference(expectedFireDate: .now.addingTimeInterval(300),
                                   ringtoneID: initialSettings.ringtoneID, parentAlarmID: id)
        manager.onScheduleFailure = { [references] id in references.record(newer, alarmKitID: id) }
        manager.failScheduleID = id
        try await changeSettings(occurrence)
        XCTAssertEqual(references.reference(alarmKitID: id), newer)
    }

    // Earlier builds persisted the increment but left no registration or
    // pending disarm when the fixed schedule failed. Exercise those records.
    private func failSnooze(_ occurrence: Occurrence, observed: Bool = true) async throws {
        try await ring(occurrence, observed: observed)
        var alarm = occurrence.alarm
        alarm.snoozeCount += 1
        persistence.saveUserAlarms([alarm])
        try manager.stop(id: occurrence.id)
        try? manager.cancel(id: occurrence.id)
        references.clear(alarmKitID: occurrence.id)
    }

    func testFailedRepeatingSnooze() async throws {
        let occurrence = try await prepare(.repeating)
        try await failSnooze(occurrence)
        await occurrence.store.handleAppOpened()
        XCTAssertEqual(occurrence.store.alarms.first?.snoozeCount, 0)
        try await checkRecovery(occurrence, restoredOnOpen: true)
    }

    func testFailedSettingsAfterFailedSnoozeNearNextAlarm() async throws {
        // Yesterday's ring failed to snooze. The next daily ring is about 30 minutes away.
        let yesterday = try XCTUnwrap(Calendar.current.date(byAdding: .day, value: -1,
                                                            to: Date.now.addingTimeInterval(1800)))
        let occurrence = try await prepare(.repeating, age: -yesterday.timeIntervalSinceNow)
        try await failSnooze(occurrence)
        await occurrence.store.handleAppOpened()
        XCTAssertEqual(occurrence.store.alarms.first?.snoozeCount, 0)
        let id = occurrence.id
        manager.failScheduleID = id
        let start = manager.calls.count
        try await changeSettings(occurrence)
        manager.failScheduleID = nil
        XCTAssertEqual(Array(manager.calls.dropFirst(start)), [
            .stop(id), .cancel(id), .schedule(id), .stop(id), .cancel(id), .schedule(id)
        ])
        try await checkRecovery(occurrence)
        let next = try XCTUnwrap(references.reference(alarmKitID: id))
        XCTAssertLessThan(next.expectedFireDate.timeIntervalSinceNow, 65 * 60)
    }

    func testFailedBridgeRebuildAfterFailedSnoozeNearNextAlarm() async throws {
        // No app update has restored the daily alarm after its five bridges expired.
        let first = try XCTUnwrap(Calendar.current.date(byAdding: .day, value: -5,
                                                        to: Date.now.addingTimeInterval(1800)))
        let occurrence = try await prepare(.modified, age: -first.timeIntervalSinceNow)
        try await failSnooze(occurrence, observed: false)
        let alarm = try XCTUnwrap(persistence.loadUserAlarms().first)
        XCTAssertEqual(alarm.snoozeCount, 1)
        for id in try XCTUnwrap(alarm.activeOverride).bridgeAlarmIDs.dropFirst() {
            XCTAssertLessThan(try XCTUnwrap(references.reference(alarmKitID: id)).expectedFireDate, .now)
            try manager.cancel(id: id)
        }
        let current = Occurrence(kind: .modified, alarm: alarm, store: launchStore())
        let start = manager.calls.count
        manager.failAllSchedules = true
        try await changeSettings(current)
        manager.failAllSchedules = false
        let failed = try XCTUnwrap(current.store.alarms.first?.activeOverride)
        XCTAssertTrue(failed.bridgeAlarmIDs.isEmpty)
        let attempts = manager.calls.dropFirst(start).compactMap { call -> UUID? in
            if case .schedule(let id) = call { return id }
            return nil
        }
        XCTAssertEqual(Set(attempts).count, SchedulingConstants.bridgeWindowSize)
        for id in Set(attempts) { XCTAssertEqual(attempts.filter { $0 == id }.count, 2) }
        XCTAssertTrue(manager.requests.isEmpty)
        try await changeSettings(current)
        let updated = try XCTUnwrap(current.store.alarms.first?.activeOverride)
        XCTAssertTrue(Set(updated.bridgeAlarmIDs).isDisjoint(with: attempts))
        XCTAssertEqual(Set(manager.requests.keys), Set(updated.bridgeAlarmIDs))
        let next = try XCTUnwrap(references.reference(alarmKitID: XCTUnwrap(updated.bridgeAlarmIDs.first)))
        XCTAssertGreaterThan(next.expectedFireDate, .now)
        XCTAssertLessThan(next.expectedFireDate.timeIntervalSinceNow, 65 * 60)
    }

    func testMissedRepeatingSnooze() async throws {
        let occurrence = try await prepare(.repeating)
        try await ring(occurrence)
        try await snooze(occurrence)
        try makeDue(occurrence.id)
        try manager.cancel(id: occurrence.id)
        await occurrence.store.handleAppOpened()
        XCTAssertEqual(occurrence.store.alarms.first?.snoozeCount, 0)
        try await checkRecovery(occurrence, restoredOnOpen: true)
    }
}

extension SettingsRegistrationRecoveryTests {
    func testRescheduleClearsStaleSnoozeCountExceptForNaps() async throws {
        for kind in [AlarmKind.kept, .disposable, .repeating, .nap] {
            let o = try await prepare(kind)
            try await failSnooze(o)
            await o.store.handleAppOpened()
            XCTAssertEqual(persistence.loadUserAlarms().first?.snoozeCount, kind == .repeating ? 0 : 1)
            try await changeSettings(o)
            let expected = kind == .nap ? 1 : 0
            XCTAssertEqual(persistence.loadUserAlarms().first?.snoozeCount, expected)
            guard case .primary(let alarm, _, _, _, _) = manager.requests[o.id] else {
                return XCTFail("Missing replacement for \(kind)")
            }
            XCTAssertEqual(alarm.snoozeCount, expected)
        }
    }
}
