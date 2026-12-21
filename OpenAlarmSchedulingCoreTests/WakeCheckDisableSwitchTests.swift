import XCTest

@testable import OpenAlarmSchedulingCore

@MainActor
final class WakeCheckDisableSwitchTests: WakeCheckFinishTestCase {
    private func disable(_ store: AlarmStore) async {
        let before = manager.calls
        let sessions = store.wakeCheckSessions
        let persisted = persistence.loadWakeCheckSessions()
        await store.disableWakeUpCheckFeatureGlobally()
        await store.settingsRescheduleTask?.value
        XCTAssertEqual(store.wakeCheckSessions, sessions)
        XCTAssertEqual(persistence.loadWakeCheckSessions(), persisted)
        XCTAssertEqual(manager.calls, before)
        XCTAssertFalse(store.defaultSharedSettings.wakeUpCheckEnabled)
    }

    private func checkSwitch(_ kind: Kind, _ outcome: Outcome) async throws {
        let alarm = makeAlarm(kind)
        let store = try await makeStore([alarm])
        try await startCheck(store, alarm.id)
        await disable(store)
        guard case .wakeCheckBackup = manager.requests[alarm.id] else { return XCTFail("Backup removed") }
        await store.confirmWakeUpCheck(for: alarm.id)
        assertOutcome(outcome, store, alarm.id)
    }

    func testConfirmDisposableDisable() async throws {
        try await checkSwitch(.disposable, .deleted)
    }

    func testConfirmKeptDisable() async throws {
        try await checkSwitch(.kept, .off)
    }

    func testConfirmNapDisable() async throws {
        try await checkSwitch(.nap, .deleted)
    }

    func testEditedAlarmRearmsOnDisable() async throws {
        let alarm = makeAlarm(.kept)
        let store = try await makeStore([alarm])
        try await startCheck(store, alarm.id)
        try await edit(store, alarm)
        await disable(store)
        guard case .wakeCheckBackup = manager.requests[alarm.id] else { return XCTFail("Backup removed") }
        await store.confirmWakeUpCheck(for: alarm.id)
        assertOutcome(.rearmed, store, alarm.id)
    }

    func testTwoSessionsFinishBeforeRepeatingScheduleReturns() async throws {
        let first = makeAlarm(.repeating, hour: 7)
        let second = makeAlarm(.disposable)
        let store = try await makeStore([first, second])
        try await startCheck(store, first.id)
        try await startCheck(store, second.id)
        await disable(store)
        await store.confirmWakeUpCheck(for: second.id)
        let held = expectation(description: "Repeating schedule suspended")
        manager.holdID = first.id
        manager.onHold = { held.fulfill() }
        let task = Task { await store.confirmWakeUpCheck(for: first.id) }
        let result = await XCTWaiter.fulfillment(of: [held], timeout: 2)
        await store.settingsRescheduleTask?.value
        XCTAssertEqual(result, .completed)
        assertOutcome(.deleted, store, second.id)
        manager.releaseSchedule()
        await task.value
        await store.settingsRescheduleTask?.value
        assertOutcome(.rearmed, store, first.id)
        assertOutcome(.deleted, store, second.id)
    }

    private enum Disarm { case shown, pending, lostPhase }

    private func checkDisarm(_ kind: Kind, _ outcome: Outcome, state: Disarm = .shown) async throws {
        let alarm = makeAlarm(kind)
        var store = try await makeStore([alarm])
        try await startCheck(store, alarm.id)
        try ringAndStop(alarm.id)
        if state != .pending {
            await store.handleAppOpened()
            XCTAssertEqual(store.disarmPresentation?.id, alarm.id)
        }
        if state == .lostPhase {
            manager.failRead = true
            store = launchStore()
            manager.failRead = false
            XCTAssertEqual(store.runtimePhases[alarm.id], .awaitingDisarmChallenge(alarmKitID: alarm.id))
        }

        let phase = store.runtimePhases[alarm.id]
        let lifecycle = store.alarms.first?.lifecycleState
        await disable(store)
        XCTAssertNil(manager.requests[alarm.id])
        XCTAssertNotNil(store.wakeCheckSessions[alarm.id])
        XCTAssertEqual(store.alarms.first?.isEnabled, true)
        XCTAssertEqual(store.runtimePhases[alarm.id], phase)
        XCTAssertEqual(store.alarms.first?.lifecycleState, lifecycle)
        if state != .shown { await store.handleAppOpened() }
        XCTAssertEqual(store.disarmPresentation?.id, alarm.id)
        await store.completeDisarmChallenge(for: alarm.id)
        await store.settingsRescheduleTask?.value
        assertOutcome(outcome, store, alarm.id)
    }

    func testDeadlineDisposableDisable() async throws {
        try await checkDisarm(.disposable, .deleted)
    }

    func testDeadlineKeptDisable() async throws {
        try await checkDisarm(.kept, .off)
    }

    func testDeadlineNapDisable() async throws {
        try await checkDisarm(.nap, .deleted)
    }

    func testPendingDisarmBeforeAppOpen() async throws {
        try await checkDisarm(.disposable, .deleted, state: .pending)
    }

    func testLostPhaseAfterRelaunch() async throws {
        try await checkDisarm(.kept, .off, state: .lostPhase)
    }
}
