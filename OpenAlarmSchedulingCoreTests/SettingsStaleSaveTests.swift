import XCTest

@testable import OpenAlarmSchedulingCore

@MainActor
final class SettingsStaleSaveTests: ActiveOccurrenceTestCase {
    private enum OtherAlarm { case modified, custom, session }

    private func checkStoredSnooze(_ other: OtherAlarm) async throws {
        for kind in [AlarmKind.kept, .disposable, .repeating, .nap] {
            // Leave midnight available for an override that sorts before the snoozed alarm.
            let calendar = Calendar.autoupdatingCurrent
            let age: TimeInterval = calendar.component(.minute, from: .now) <= 1 ? 180 : 60
            let occurrence = try await prepare(kind, age: age)
            let store = occurrence.store
            let id = occurrence.id
            var draft = AlarmDraft(time: calendar.startOfDay(for: .now), deleteAfterUse: false)
            switch other {
            case .modified: draft.repeatDays = AlarmDraft.everyDayRepeatDays
            case .custom: draft.settingsMode = .custom(initialSettings)
            case .session: break
            }
            try await store.createAlarm(from: draft)
            let companion = try XCTUnwrap(store.alarms.first { $0.id != id })
            if other == .modified {
                draft.time = draft.time.addingTimeInterval(3600)
                try await store.updateNextAlarmOccurrence(companion, with: draft)
                XCTAssertEqual(store.alarms.first?.id, companion.id)
            } else if other == .session {
                try await startCheck(store, companion.id)
            }
            let bridges = store.alarms.first { $0.id == companion.id }?.activeOverride?.bridgeAlarmIDs
            try await ring(occurrence, observed: false)
            let date = try await snooze(occurrence, observed: false)
            XCTAssertEqual(store.alarms.first { $0.id == id }?.snoozeCount, 0)
            XCTAssertEqual(persistence.loadUserAlarms().first { $0.id == id }?.snoozeCount, 1)
            try await changeSettings(occurrence, other == .modified ? .defaults : .disable)
            let saved = persistence.loadUserAlarms()
            let updated = try XCTUnwrap(saved.first { $0.id == companion.id })
            switch other {
            case .modified:
                XCTAssertNotEqual(try XCTUnwrap(updated.activeOverride).bridgeAlarmIDs, try XCTUnwrap(bridges))
            case .custom:
                XCTAssertFalse(updated.customSharedSettings.wakeUpCheckEnabled)
            case .session:
                XCTAssertNotNil(store.wakeCheckSessions[companion.id])
                if case .wakeCheckBackup = manager.requests[companion.id] {} else { XCTFail("Backup removed") }
                await store.confirmWakeUpCheck(for: companion.id)
                assertOutcome(.off, store, companion.id)
            }
            XCTAssertEqual(saved.first { $0.id == id }?.snoozeCount, 1, "\(kind)")
            let settings = initialSettings
            assertRegistration(occurrence, schedule: .fixed(date), settings: settings)
            try await finish(occurrence)
        }
    }

    func testEarlierOverridePreservesSnooze() async throws {
        try await checkStoredSnooze(.modified)
    }

    func testDisableCustomCheckPreservesSnooze() async throws {
        try await checkStoredSnooze(.custom)
    }

    func testDisableSessionPreservesSnooze() async throws {
        try await checkStoredSnooze(.session)
    }
}
