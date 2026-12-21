import XCTest

@testable import OpenAlarmSchedulingCore

@MainActor
final class SettingsChangeDuringRepeatingRingTests: ActiveOccurrenceTestCase {
    private func checkRepeating(
        _ kind: AlarmKind, snoozed: Bool, observed: Bool = true, age: TimeInterval = 120
    ) async throws {
        for change in Change.allCases {
            let occurrence = try await prepare(kind, age: age)
            let alarm = occurrence.alarm
            try await ring(occurrence, observed: observed)
            let schedule: AlarmSchedule
            if snoozed {
                schedule = .fixed(try await snooze(occurrence))
            } else if kind == .modified {
                schedule = .fixed(try XCTUnwrap(alarm.nextTriggerOverrideDate))
            } else {
                schedule = .runtimeSchedule(for: alarm)
            }
            try await checkPreserved(occurrence, schedule: schedule, change: change, alerting: !snoozed)
            let updated = occurrence.store.alarms.first?.activeOverride
            XCTAssertEqual(persistence.loadUserAlarms().first?.activeOverride, updated)
            if let original = alarm.activeOverride {
                let ids = try XCTUnwrap(updated).bridgeAlarmIDs
                XCTAssertEqual(ids.first, occurrence.id)
                XCTAssertEqual(ids.count, SchedulingConstants.bridgeWindowSize + 1)
                XCTAssertTrue(Set(ids).isDisjoint(with: original.bridgeAlarmIDs.dropFirst()))
                XCTAssertEqual(Set(manager.requests.keys), Set(ids))
            } else {
                XCTAssertNil(updated)
            }
            // Completion checks the surviving bridges before and after the restore.
            try await finish(occurrence)
        }
    }

    func testRepeatingSnoozeBeforeReload() async throws {
        try await checkSnoozeBeforeReload(.repeating)
    }

    func testModifiedSnoozeBeforeReload() async throws {
        try await checkSnoozeBeforeReload(.modified)
    }

    func testRepeatingRingContinues() async throws {
        try await checkRepeating(.repeating, snoozed: false)
    }

    func testRepeatingSnoozeKeepsFixedDate() async throws {
        try await checkRepeating(.repeating, snoozed: true)
    }

    func testModifiedRingContinues() async throws {
        try await checkRepeating(.modified, snoozed: false)
    }

    func testSnoozedBridgeKeepsFixedDate() async throws {
        try await checkRepeating(.modified, snoozed: true)
    }

    func testDueBeforeStoreLearnsAboutRing() async throws {
        for kind in [AlarmKind.repeating, .modified] {
            try await checkRepeating(kind, snoozed: false, observed: false)
        }
    }

    func testAlertingBeyondReferenceWindow() async throws {
        for kind in [AlarmKind.repeating, .modified] {
            try await checkRepeating(kind, snoozed: false, age: 20 * 60)
        }
    }
}
