import XCTest

@testable import OpenAlarmSchedulingCore

@MainActor
final class WakeCheckDefaultsChangeTests: WakeCheckFinishTestCase {
    private func confirmAfterPhotoRemoval(_ kind: Kind, _ outcome: Outcome) async throws {
        let alarm = makeAlarm(kind)
        let store = try await makeStore([alarm])
        try await startCheck(store, alarm.id)
        await removePhoto(store)
        await store.confirmWakeUpCheck(for: alarm.id)
        assertOutcome(outcome, store, alarm.id)
    }

    func testConfirmDisposableDefaults() async throws {
        try await confirmAfterPhotoRemoval(.disposable, .deleted)
    }

    func testConfirmKeptDefaults() async throws {
        try await confirmAfterPhotoRemoval(.kept, .off)
    }

    func testConfirmNapDefaults() async throws {
        try await confirmAfterPhotoRemoval(.nap, .deleted)
    }

    private func changeNapDefaults(reset: Bool) async throws {
        let alarm = makeAlarm(.nap)
        let store = try await makeStore([alarm], napDefaults: true)
        try await startCheck(store, alarm.id)
        var settings = try XCTUnwrap(store.napDefaultSharedSettings)
        settings.tasks = [.steps(count: 30)]
        store.updateNapDefaultSharedSettings(reset ? nil : settings)
        await store.settingsRescheduleTask?.value
        await store.confirmWakeUpCheck(for: alarm.id)
        assertOutcome(.deleted, store, alarm.id)
    }

    func testNapPhotoRemoval() async throws {
        try await changeNapDefaults(reset: false)
    }

    func testNapDefaultsResetToGlobal() async throws {
        try await changeNapDefaults(reset: true)
    }

    func testSnoozeChange() async throws {
        let alarm = makeAlarm(.kept)
        let store = try await makeStore([alarm])
        try await startCheck(store, alarm.id)
        var settings = store.defaultSharedSettings
        settings.snoozeEnabled.toggle()
        store.updateDefaultSharedSettings(settings)
        await store.settingsRescheduleTask?.value
        await store.confirmWakeUpCheck(for: alarm.id)
        assertOutcome(.off, store, alarm.id)
    }

    func testPlainToggleKeepsSessionUntilConfirmation() async throws {
        let alarm = makeAlarm(.disposable)
        let store = try await makeStore([alarm])
        try await startCheck(store, alarm.id)
        var settings = store.defaultSharedSettings
        settings.wakeUpCheckEnabled = false
        store.updateDefaultSharedSettings(settings)
        await store.settingsRescheduleTask?.value
        XCTAssertNotNil(store.wakeCheckSessions[alarm.id])
        await store.confirmWakeUpCheck(for: alarm.id)
        assertOutcome(.deleted, store, alarm.id)
    }

    func testEditSurvivesDefaultsChange() async throws {
        let alarm = makeAlarm(.kept)
        let store = try await makeStore([alarm])
        try await startCheck(store, alarm.id)
        try await edit(store, alarm)
        await removePhoto(store)
        await store.confirmWakeUpCheck(for: alarm.id)
        assertOutcome(.rearmed, store, alarm.id)
    }

    func testSettingsScreenDoesNotMarkEditBeforeSwitch() async throws {
        let alarm = makeAlarm(.disposable)
        let store = try await makeStore([alarm])
        try await startCheck(store, alarm.id)
        var settings = store.defaultSharedSettings
        settings.wakeUpCheckEnabled = false
        store.updateDefaultSharedSettings(settings)
        await store.settingsRescheduleTask?.value
        XCTAssertEqual(store.wakeCheckSessions[alarm.id]?.modifiedDuringSession, false)
        await store.disableWakeUpCheckFeatureGlobally()
        await store.settingsRescheduleTask?.value
    }

    func testStaleLoopSkipsAlarmConfirmedDuringEarlierSchedule() async throws {
        let first = makeAlarm(.repeating, hour: 7)
        let second = makeAlarm(.disposable)
        let store = try await makeStore([first, second])
        try await startCheck(store, second.id)
        let held = expectation(description: "First schedule suspended")
        manager.holdID = first.id
        manager.onHold = { held.fulfill() }
        var settings = store.defaultSharedSettings
        settings.snoozeEnabled.toggle()
        store.updateDefaultSharedSettings(settings)
        let result = await XCTWaiter.fulfillment(of: [held], timeout: 2)
        XCTAssertEqual(result, .completed)
        await store.confirmWakeUpCheck(for: second.id)
        manager.releaseSchedule()
        await store.settingsRescheduleTask?.value
        assertOutcome(.deleted, store, second.id)
    }
}
