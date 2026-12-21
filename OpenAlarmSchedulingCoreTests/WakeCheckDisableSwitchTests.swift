import XCTest

@testable import OpenAlarmSchedulingCore

@MainActor
final class WakeCheckDisableSwitchTests: WakeCheckFinishTestCase {
    private func disable(_ store: AlarmStore) async {
        await store.disableWakeUpCheckFeatureGlobally()
        await store.settingsRescheduleTask?.value
    }

    private func checkSwitch(_ kind: Kind, _ outcome: Outcome) async throws {
        let alarm = makeAlarm(kind)
        let store = try await makeStore([alarm])
        try await startCheck(store, alarm.id)
        await disable(store)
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
        assertOutcome(.rearmed, store, alarm.id)
    }

    func testTwoSessionsFinishBeforeRepeatingScheduleReturns() async throws {
        let first = makeAlarm(.repeating, hour: 7)
        let second = makeAlarm(.disposable)
        let store = try await makeStore([first, second])
        try await startCheck(store, first.id)
        try await startCheck(store, second.id)
        let held = expectation(description: "Repeating schedule suspended")
        manager.holdID = first.id
        manager.onHold = { held.fulfill() }
        let task = Task { await store.disableWakeUpCheckFeatureGlobally() }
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
            XCTAssertEqual(store.runtimePhases[alarm.id], .awaitingWakeCheck)
        }

        await disable(store)
        XCTAssertNil(manager.requests[alarm.id])
        XCTAssertNil(store.wakeCheckSessions[alarm.id])
        XCTAssertEqual(store.alarms.first?.isEnabled, true)
        if state == .pending {
            XCTAssertEqual(store.runtimePhases[alarm.id], .idle)
            XCTAssertEqual(store.alarms.first?.lifecycleState, .scheduled)
        } else {
            XCTAssertEqual(store.runtimePhases[alarm.id], .awaitingDisarmChallenge(alarmKitID: alarm.id))
            XCTAssertEqual(store.alarms.first?.lifecycleState, .awaitingDisarmChallenge)
        }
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
