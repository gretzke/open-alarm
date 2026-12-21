import XCTest

@testable import OpenAlarmSchedulingCore

@MainActor
final class SettingsRegistrationRecoveryTests: ActiveOccurrenceTestCase {
    private func checkRecovery(_ occurrence: Occurrence) async throws {
        XCTAssertTrue(manager.requests.isEmpty)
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
        manager.failAllSchedules = true
        try await store.updateNextAlarmOccurrence(occurrence.alarm, with: draft)
        manager.failAllSchedules = false
        let original = try XCTUnwrap(store.alarms.first?.activeOverride)
        for id in original.bridgeAlarmIDs {
            XCTAssertEqual(manager.calls.filter { $0 == .schedule(id) }.count, 2)
        }
        XCTAssertTrue(manager.requests.isEmpty)
        try makeDue(XCTUnwrap(original.bridgeAlarmIDs.first))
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
        manager.failScheduleID = id
        let start = manager.calls.count
        try await changeSettings(occurrence)
        manager.failScheduleID = nil
        XCTAssertEqual(Array(manager.calls.dropFirst(start)), [.stop(id), .cancel(id), .schedule(id)])
        try makeDue(id)
        try await checkRecovery(occurrence)
    }

    func testFailedRepeatingSnooze() async throws {
        let occurrence = try await prepare(.repeating)
        try await ring(occurrence)
        manager.failScheduleID = occurrence.id
        do {
            try await snooze(occurrence)
            XCTFail("Expected snooze schedule to fail")
        } catch {
            XCTAssertEqual((error as NSError).code, 43)
        }
        manager.failScheduleID = nil
        await occurrence.store.handleAppOpened()
        XCTAssertEqual(occurrence.store.alarms.first?.snoozeCount, 1)
        XCTAssertNil(references.reference(alarmKitID: occurrence.id))
        try await checkRecovery(occurrence)
    }

    func testMissedRepeatingSnooze() async throws {
        let occurrence = try await prepare(.repeating)
        try await ring(occurrence)
        try await snooze(occurrence)
        try makeDue(occurrence.id)
        try manager.cancel(id: occurrence.id)
        await occurrence.store.handleAppOpened()
        XCTAssertEqual(occurrence.store.alarms.first?.snoozeCount, 1)
        try await checkRecovery(occurrence)
    }
}
