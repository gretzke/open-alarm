import XCTest

@testable import OpenAlarmSchedulingCore

@MainActor
final class WakeCheckFinishBaselineTests: WakeCheckFinishTestCase {
    private enum Change { case none, defaults, edit, reenable, disable }

    private func check(_ kind: Kind, _ change: Change, _ outcome: Outcome, deadline: Bool = false) async throws {
        let alarm = makeAlarm(kind)
        let store = try await makeStore([alarm])
        try await startCheck(store, alarm.id)
        switch change {
        case .none, .disable: break
        case .defaults: await removePhoto(store)
        case .reenable:
            try await store.setAlarmEnabled(alarm, enabled: false)
            let disabled = try XCTUnwrap(store.alarms.first)
            XCTAssertFalse(disabled.isEnabled)
            try await store.setAlarmEnabled(disabled, enabled: true)
            XCTAssertEqual(store.hasPendingEdit(alarm.id), true)
            guard case .wakeCheckBackup = manager.requests[alarm.id] else { return XCTFail("Missing backup") }
        case .edit:
            if kind == .nap {
                await store.extendNap(byMinutes: 5)
            } else {
                try await edit(store, alarm)
            }
        }

        if change == .disable {
            if deadline {
                try ringAndStop(alarm.id)
                await store.handleAppOpened()
                XCTAssertEqual(store.disarmPresentation?.id, alarm.id)
            }
            await store.disableWakeUpCheckFeatureGlobally()
            await store.settingsRescheduleTask?.value
            XCTAssertNotNil(store.wakeCheckSessions[alarm.id])
            if deadline { await store.completeDisarmChallenge(for: alarm.id) }
            else { await store.confirmWakeUpCheck(for: alarm.id) }
        } else {
            if deadline {
                try await startCheck(store, alarm.id, cycle: 2, edited: change == .edit && kind != .nap)
            }
            await store.confirmWakeUpCheck(for: alarm.id)
        }
        assertOutcome(outcome, store, alarm.id)
    }

    func testConfirmDisposableNone() async throws {
        try await check(.disposable, .none, .deleted)
    }

    func testConfirmDisposableEdit() async throws {
        try await check(.disposable, .edit, .rearmed)
    }

    func testConfirmDisposableReenable() async throws {
        try await check(.disposable, .reenable, .rearmed)
    }

    func testConfirmKeptNone() async throws {
        try await check(.kept, .none, .off)
    }

    func testConfirmKeptEdit() async throws {
        try await check(.kept, .edit, .rearmed)
    }

    func testConfirmKeptReenable() async throws {
        try await check(.kept, .reenable, .rearmed)
    }

    func testConfirmRepeatingNone() async throws {
        try await check(.repeating, .none, .rearmed)
    }

    func testConfirmRepeatingDefaults() async throws {
        try await check(.repeating, .defaults, .rearmed)
    }

    func testConfirmRepeatingEdit() async throws {
        try await check(.repeating, .edit, .rearmed)
    }

    func testConfirmRepeatingDisable() async throws {
        try await check(.repeating, .disable, .rearmed)
    }

    func testConfirmNapNone() async throws {
        try await check(.nap, .none, .deleted)
    }

    func testConfirmNapEdit() async throws {
        try await check(.nap, .edit, .deleted)
    }

    func testDeadlineDisposableNone() async throws {
        try await check(.disposable, .none, .deleted, deadline: true)
    }

    func testDeadlineDisposableDefaults() async throws {
        try await check(.disposable, .defaults, .deleted, deadline: true)
    }

    func testDeadlineDisposableEdit() async throws {
        try await check(.disposable, .edit, .rearmed, deadline: true)
    }

    func testDeadlineKeptNone() async throws {
        try await check(.kept, .none, .off, deadline: true)
    }

    func testDeadlineKeptDefaults() async throws {
        try await check(.kept, .defaults, .off, deadline: true)
    }

    func testDeadlineKeptEdit() async throws {
        try await check(.kept, .edit, .rearmed, deadline: true)
    }

    func testDeadlineRepeatingNone() async throws {
        try await check(.repeating, .none, .rearmed, deadline: true)
    }

    func testDeadlineRepeatingDefaults() async throws {
        try await check(.repeating, .defaults, .rearmed, deadline: true)
    }

    func testDeadlineRepeatingEdit() async throws {
        try await check(.repeating, .edit, .rearmed, deadline: true)
    }

    func testDeadlineRepeatingDisable() async throws {
        try await check(.repeating, .disable, .rearmed, deadline: true)
    }

    func testDeadlineNapNone() async throws {
        try await check(.nap, .none, .deleted, deadline: true)
    }

    func testDeadlineNapDefaults() async throws {
        try await check(.nap, .defaults, .deleted, deadline: true)
    }

    func testDeadlineNapEdit() async throws {
        try await check(.nap, .edit, .deleted, deadline: true)
    }

}
