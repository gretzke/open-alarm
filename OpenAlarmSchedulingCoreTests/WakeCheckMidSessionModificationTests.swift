import XCTest

@testable import OpenAlarmSchedulingCore

@MainActor
final class WakeCheckMidSessionModificationTests: XCTestCase {
    private var defaults: UserDefaults!
    private var suiteName: String!

    override func setUp() async throws {
        suiteName = "openalarm-wake-check-tests-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)!
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: suiteName)
    }

    func testUnskipMidSessionLeavesCanonicalIDUntouched() async throws {
        let alarm = makeAlarm(overrideKind: .skipNext)
        let (store, manager, _) = makeStore(alarm: alarm, withSession: true)

        try await store.setAlarmEnabled(alarm, enabled: true)

        XCTAssertFalse(manager.touchedIDs.contains(alarm.id))
        XCTAssertEqual(store.runtimePhases[alarm.id], .awaitingWakeCheck)
    }

    func testSkipNextMidSessionLeavesCanonicalIDUntouched() async throws {
        let alarm = makeAlarm()
        let (store, manager, _) = makeStore(alarm: alarm, withSession: true)

        try await store.setAlarmEnabled(alarm, enabled: false, skipNext: true)

        XCTAssertFalse(manager.touchedIDs.contains(alarm.id))
        XCTAssertEqual(store.runtimePhases[alarm.id], .awaitingWakeCheck)
    }

    func testEditMidSessionLeavesCanonicalIDUntouchedAndPreservesLifecycleState() async throws {
        let alarm = makeAlarm()
        let (store, manager, _) = makeStore(alarm: alarm, withSession: true)
        var draft = AlarmDraft(alarm: alarm)
        draft.name = "Edited"

        try await store.updateAlarm(alarm, with: draft)

        XCTAssertFalse(manager.touchedIDs.contains(alarm.id))
        XCTAssertEqual(store.alarms.first?.lifecycleState, .awaitingWakeCheck)
        XCTAssertTrue(store.wakeCheckSessions[alarm.id]?.modifiedDuringSession == true)
    }

    func testUpdateNextOccurrenceReenablesSkippedAlarmAndCancelsOldBridges() async throws {
        var alarm = makeAlarm(overrideKind: .skipNext, lifecycleState: .scheduled)
        alarm.isEnabled = false
        let oldBridgeIDs = try XCTUnwrap(alarm.activeOverride?.bridgeAlarmIDs)
        let (store, manager, _) = makeStore(alarm: alarm, withSession: false)
        let draft = AlarmDraft(alarm: alarm)

        try await store.updateNextAlarmOccurrence(alarm, with: draft)

        let updatedAlarm = try XCTUnwrap(store.alarms.first)
        XCTAssertTrue(updatedAlarm.isEnabled)
        XCTAssertEqual(updatedAlarm.activeOverride?.kind, .modifyNext)
        XCTAssertTrue(Set(oldBridgeIDs).isSubset(of: Set(manager.cancelIDs)))
    }

    func testRemoveNextOccurrenceOverrideRestoresCanonicalSchedule() async throws {
        var alarm = makeAlarm(overrideKind: .modifyNext, lifecycleState: .scheduled)
        alarm.nextTriggerOverrideDate = .now.addingTimeInterval(3_600)
        let oldBridgeIDs = try XCTUnwrap(alarm.activeOverride?.bridgeAlarmIDs)
        let (store, manager, _) = makeStore(alarm: alarm, withSession: false)

        try await store.removeNextOccurrenceOverride(alarm)

        let updatedAlarm = try XCTUnwrap(store.alarms.first)
        XCTAssertNil(updatedAlarm.activeOverride)
        XCTAssertNil(updatedAlarm.nextTriggerOverrideDate)
        XCTAssertTrue(updatedAlarm.isEnabled)
        XCTAssertTrue(Set(oldBridgeIDs).isSubset(of: Set(manager.cancelIDs)))
        XCTAssertTrue(manager.scheduledIDs.contains(alarm.id))
    }

    func testRemoveNextOccurrenceOverrideLeavesSkipNextUntouched() async throws {
        let alarm = makeAlarm(overrideKind: .skipNext, lifecycleState: .scheduled)
        let (store, manager, _) = makeStore(alarm: alarm, withSession: false)

        try await store.removeNextOccurrenceOverride(alarm)

        XCTAssertEqual(store.alarms.first?.activeOverride, alarm.activeOverride)
        XCTAssertTrue(manager.cancelIDs.isEmpty)
    }

    @MainActor
    func testForceCloseStopClearsSlotWhenStopThrowsButCancelSucceeds() async throws {
        let alarm = makeAlarm()
        let manager = FakeAlarmManager()
        let suiteName = "forceclose-cancel-tests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let forceCloseID = UUID()
        // A scheduled (non-alerting) registration: stop() throws, cancel() works.
        manager.stopFailureIDs = [forceCloseID]
        BackstopSlotStore.set(backstopID: forceCloseID, forParent: alarm.id, defaults: defaults)

        let forceClose = ForceCloseAlarmManager(
            alarm: alarm,
            resolvedSettings: .featureDefaults,
            alarmManager: manager,
            defaults: defaults
        )
        forceClose.adoptForTesting(currentID: forceCloseID, fireDate: .now.addingTimeInterval(20))

        forceClose.stop()

        XCTAssertTrue(manager.cancelIDs.contains(forceCloseID))
        XCTAssertNil(BackstopSlotStore.backstopID(forParent: alarm.id, defaults: defaults))
    }

    @MainActor
    func testForceCloseStopRetainsSlotWhenRuntimeReadFails() async throws {
        let alarm = makeAlarm()
        let manager = FakeAlarmManager()
        let suiteName = "forceclose-cancel-tests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let forceCloseID = UUID()
        manager.stopFailureIDs = [forceCloseID]
        manager.alarmsReadFails = true
        BackstopSlotStore.set(backstopID: forceCloseID, forParent: alarm.id, defaults: defaults)

        let forceClose = ForceCloseAlarmManager(
            alarm: alarm,
            resolvedSettings: .featureDefaults,
            alarmManager: manager,
            defaults: defaults
        )
        forceClose.adoptForTesting(currentID: forceCloseID, fireDate: .now.addingTimeInterval(20))

        forceClose.stop()

        // Removal cannot be verified, so the slot stays owned for the sweep.
        XCTAssertEqual(BackstopSlotStore.backstopID(forParent: alarm.id, defaults: defaults), forceCloseID)
    }

    func testDisableMidSessionThenConfirmDoesNotSchedule() async throws {
        let alarm = makeAlarm()
        let (store, manager, _) = makeStore(alarm: alarm, withSession: true)

        try await store.setAlarmEnabled(alarm, enabled: false)
        await store.confirmWakeUpCheck(for: alarm.id)

        XCTAssertTrue(manager.scheduledIDs.isEmpty)
    }

    func testDisableWithOverrideAfterReadFailureCancelsCanonicalAndBridges() async throws {
        let alarm = makeAlarm(overrideKind: .skipNext)
        let (store, manager, _) = makeStore(alarm: alarm, withSession: false, alarmsReadFails: true)

        try await store.setAlarmEnabled(alarm, enabled: false)

        XCTAssertTrue(manager.cancelIDs.contains(alarm.id))
        XCTAssertTrue(Set(alarm.activeOverride!.bridgeAlarmIDs).isSubset(of: Set(manager.cancelIDs)))
    }

    func testDisableWithSessionAfterReadFailureCancelsBridgesButNotBackup() async throws {
        let alarm = makeAlarm(overrideKind: .skipNext)
        let (store, manager, _) = makeStore(alarm: alarm, withSession: true, alarmsReadFails: true)

        try await store.setAlarmEnabled(alarm, enabled: false)

        XCTAssertFalse(manager.touchedIDs.contains(alarm.id))
        XCTAssertTrue(Set(alarm.activeOverride!.bridgeAlarmIDs).isSubset(of: Set(manager.cancelIDs)))
        XCTAssertEqual(store.runtimePhases[alarm.id], .awaitingWakeCheck)
    }

    func testDisabledEditWithSessionAfterReadFailureLeavesBackupUntouched() async throws {
        var alarm = makeAlarm(overrideKind: .skipNext)
        alarm.isEnabled = false
        let (store, manager, _) = makeStore(alarm: alarm, withSession: true, alarmsReadFails: true)
        var draft = AlarmDraft(alarm: alarm)
        draft.name = "Edited"

        try await store.updateAlarm(alarm, with: draft)

        XCTAssertFalse(manager.touchedIDs.contains(alarm.id))
        XCTAssertEqual(store.runtimePhases[alarm.id], .awaitingWakeCheck)
        XCTAssertTrue(Set(alarm.activeOverride!.bridgeAlarmIDs).isSubset(of: Set(manager.cancelIDs)))
    }

    func testUpdateAlarmCancelsBothCallerAndCurrentModelBridges() async throws {
        var alarm = makeAlarm(overrideKind: .skipNext)
        alarm.lifecycleState = .scheduled
        let (store, manager, _) = makeStore(alarm: alarm, withSession: false)

        // Caller holds a stale copy whose override carries different bridge IDs.
        var staleCopy = alarm
        let staleBridgeIDs = [UUID(), UUID()]
        staleCopy.activeOverride = OverrideState(
            kind: .skipNext,
            bridgeAlarmIDs: staleBridgeIDs,
            restoreAnchorDate: .now.addingTimeInterval(3_600)
        )
        var draft = AlarmDraft(alarm: staleCopy)
        draft.name = "Edited"

        try await store.updateAlarm(staleCopy, with: draft)

        let expected = Set(alarm.activeOverride!.bridgeAlarmIDs).union(staleBridgeIDs)
        XCTAssertTrue(expected.isSubset(of: Set(manager.cancelIDs)))
    }

    func testForceRescheduleCancelsBothCallerAndCurrentModelBridges() async {
        var alarm = makeAlarm(overrideKind: .skipNext)
        alarm.lifecycleState = .scheduled
        let (store, manager, _) = makeStore(alarm: alarm, withSession: false)

        var staleCopy = alarm
        let staleBridgeIDs = [UUID(), UUID()]
        staleCopy.activeOverride = OverrideState(
            kind: .skipNext,
            bridgeAlarmIDs: staleBridgeIDs,
            restoreAnchorDate: .now.addingTimeInterval(3_600)
        )

        await store.forceRescheduleAlarm(staleCopy)

        let expected = Set(alarm.activeOverride!.bridgeAlarmIDs).union(staleBridgeIDs)
        XCTAssertTrue(expected.isSubset(of: Set(manager.cancelIDs)))
    }

    func testDisableWithOverrideDuringSessionCancelsBridgesButNotBackup() async throws {
        let alarm = makeAlarm(overrideKind: .skipNext)
        let (store, manager, _) = makeStore(alarm: alarm, withSession: true)

        try await store.setAlarmEnabled(alarm, enabled: false)

        XCTAssertFalse(manager.touchedIDs.contains(alarm.id))
        XCTAssertTrue(Set(alarm.activeOverride!.bridgeAlarmIDs).isSubset(of: Set(manager.cancelIDs)))
    }

    func testConfirmModifiedOneShotSchedulesCanonicalAlarm() async {
        var alarm = makeAlarm(repeating: false)
        alarm.deleteAfterUse = false
        let (store, manager, _) = makeStore(alarm: alarm, withSession: true, modifiedDuringSession: true)

        await store.confirmWakeUpCheck(for: alarm.id)

        XCTAssertTrue(manager.scheduledIDs.contains(alarm.id))
    }

    func testForceRescheduleSkipsSessionHoldingAlarm() async {
        let alarm = makeAlarm()
        let (store, manager, _) = makeStore(alarm: alarm, withSession: true)

        await store.forceRescheduleAlarm(alarm)

        XCTAssertFalse(manager.touchedIDs.contains(alarm.id))
        // A settings change is not an edit of the alarm.
        XCTAssertTrue(store.wakeCheckSessions[alarm.id]?.modifiedDuringSession == false)
    }

    func testRebuildRuntimePhasesHealsAwaitingWakeCheckWithoutSession() async {
        let alarm = makeAlarm()
        let (store, _, _) = makeStore(alarm: alarm, withSession: false)

        store.rebuildRuntimePhases()

        XCTAssertEqual(store.alarms.first?.lifecycleState, .scheduled)
        XCTAssertEqual(store.runtimePhases[alarm.id], .idle)
    }

    // Field repro 2026-07-21 (modify-next dismiss flow lost even after the
    // pending-disarm guard): the anchor for modify-next IS the bridge fire
    // time, so between the bridge becoming due and the user's stop there is a
    // window where no pending disarm exists yet and the phase only protects
    // the restore if the AlarmKit runtime read happens to report .alerting.
    // Fire jitter, countdown states, or a read gap leave the phase at
    // .overrideActive, the restore clears the override mid-ring, and the stop
    // that follows can no longer resolve the bridge — no dismiss screen, no
    // backstop.
    func testReconcileDoesNotRestoreWhileDueBridgeIsNotObservedAlerting() async throws {
        let alarm = makeAlarm(
            overrideKind: .modifyNext,
            restoreAnchorDate: .now.addingTimeInterval(-5),
            lifecycleState: .scheduled
        )
        let bridgeID = try XCTUnwrap(alarm.activeOverride?.bridgeAlarmIDs.first)
        let (store, manager, _) = makeStore(alarm: alarm, withSession: false)
        let persistence = AlarmPersistence(defaults: defaults)
        AlertReferenceStore(defaults: defaults).record(
            AlertReference(
                expectedFireDate: .now.addingTimeInterval(-60),
                ringtoneID: "classic.default",
                parentAlarmID: alarm.id
            ),
            alarmKitID: bridgeID
        )

        // Due bridge, no stop yet, runtime read does not show it alerting
        // (FakeAlarmManager returns an empty runtime list).
        await store.handleAppOpened()

        // The override (the ringing bridge's dismiss mapping) must survive the
        // due window, and the due bridge must not be cancelled out from under
        // the ring.
        XCTAssertNotNil(store.alarms.first?.activeOverride)
        XCTAssertFalse(manager.cancelIDs.contains(bridgeID))

        // The stop lands only now.
        persistence.savePendingDisarmAlarmIDs([bridgeID])
        await store.handleAppOpened()

        // The pending disarm must still resolve to the alarm so the dismiss
        // screen can present; it must not be drained as unresolvable.
        XCTAssertEqual(persistence.loadPendingDisarmAlarmIDs(), [bridgeID])
        XCTAssertEqual(store.alarms.first?.lifecycleState, .awaitingDisarmChallenge)
    }

    func testProcessPendingDisarmResolvesClearedBridgeFromRegistry() async {
        let alarm = makeAlarm(lifecycleState: .scheduled)
        let bridgeID = UUID()
        let (store, _, _) = makeStore(alarm: alarm, withSession: false)
        let persistence = AlarmPersistence(defaults: defaults)
        let referenceStore = AlertReferenceStore(defaults: defaults)
        referenceStore.record(
            AlertReference(
                expectedFireDate: .now.addingTimeInterval(-60),
                ringtoneID: "classic.default",
                parentAlarmID: alarm.id
            ),
            alarmKitID: bridgeID
        )
        persistence.savePendingDisarmAlarmIDs([bridgeID])

        await store.handleAppOpened()

        XCTAssertEqual(persistence.loadPendingDisarmAlarmIDs(), [bridgeID])
        XCTAssertEqual(store.alarms.first?.lifecycleState, .awaitingDisarmChallenge)
    }

    func testStopIntentResolverUsesRegistryOnlyForLiveParent() async {
        let alarm = makeAlarm(lifecycleState: .scheduled)
        let bridgeID = UUID()
        let persistence = AlarmPersistence(defaults: defaults)
        let referenceStore = AlertReferenceStore(defaults: defaults)
        referenceStore.record(
            AlertReference(
                expectedFireDate: .now,
                ringtoneID: "classic.default",
                parentAlarmID: alarm.id
            ),
            alarmKitID: bridgeID
        )

        let resolved = AlarmIntentLifecycle.resolveParentAlarm(
            for: bridgeID,
            in: [alarm],
            persistence: persistence,
            alertReferenceStore: referenceStore
        )
        XCTAssertEqual(resolved?.alarm.id, alarm.id)

        let deletedParentBridgeID = UUID()
        referenceStore.record(
            AlertReference(
                expectedFireDate: .now,
                ringtoneID: "classic.default",
                parentAlarmID: UUID()
            ),
            alarmKitID: deletedParentBridgeID
        )
        XCTAssertNil(AlarmIntentLifecycle.resolveParentAlarm(
            for: deletedParentBridgeID,
            in: [alarm],
            persistence: persistence,
            alertReferenceStore: referenceStore
        ))

        XCTAssertNil(AlarmIntentLifecycle.resolveParentAlarm(
            for: UUID(),
            in: [alarm],
            persistence: persistence,
            alertReferenceStore: referenceStore
        ))
    }

    func testReconcileRestoresAfterDueBridgeGraceExpires() async throws {
        let alarm = makeAlarm(
            overrideKind: .modifyNext,
            restoreAnchorDate: .now.addingTimeInterval(-60),
            lifecycleState: .scheduled
        )
        let bridgeID = try XCTUnwrap(alarm.activeOverride?.bridgeAlarmIDs.first)
        let (store, manager, _) = makeStore(alarm: alarm, withSession: false)
        AlertReferenceStore(defaults: defaults).record(
            AlertReference(
                expectedFireDate: .now.addingTimeInterval(-SchedulingConstants.dueBridgeGraceSeconds - 60),
                ringtoneID: "classic.default",
                parentAlarmID: alarm.id
            ),
            alarmKitID: bridgeID
        )

        await store.handleAppOpened()

        XCTAssertNil(store.alarms.first?.activeOverride)
        XCTAssertTrue(manager.scheduledIDs.contains(alarm.id))
    }

    func testReconcileRestoresDespiteFarFutureSiblingBridgeReferences() async throws {
        let alarm = makeAlarm(
            overrideKind: .skipNext,
            restoreAnchorDate: .now.addingTimeInterval(-60),
            lifecycleState: .scheduled
        )
        let (store, manager, _) = makeStore(alarm: alarm, withSession: false)
        let referenceStore = AlertReferenceStore(defaults: defaults)
        // Sibling bridges at their real future occurrences (days out) are the
        // normal state of every override and must not defer the restore.
        for (offset, bridgeID) in alarm.activeOverride!.bridgeAlarmIDs.enumerated() {
            referenceStore.record(
                AlertReference(
                    expectedFireDate: .now.addingTimeInterval(TimeInterval((offset + 1) * 86_400)),
                    ringtoneID: "classic.default",
                    parentAlarmID: alarm.id
                ),
                alarmKitID: bridgeID
            )
        }

        await store.handleAppOpened()

        XCTAssertNil(store.alarms.first?.activeOverride)
        XCTAssertTrue(store.alarms.first?.isEnabled == true)
        XCTAssertTrue(manager.scheduledIDs.contains(alarm.id))
    }

    func testReconcileDefersRestoreForFutureSnoozedBridgeReference() async throws {
        var alarm = makeAlarm(
            overrideKind: .modifyNext,
            restoreAnchorDate: .now.addingTimeInterval(-60),
            lifecycleState: .scheduled
        )
        // SnoozeIntent persists the parent's snooze count; the forward window
        // only applies while the model shows a snooze in flight.
        alarm.snoozeCount = 1
        let bridgeID = try XCTUnwrap(alarm.activeOverride?.bridgeAlarmIDs.first)
        let (store, manager, _) = makeStore(alarm: alarm, withSession: false)
        AlertReferenceStore(defaults: defaults).record(
            AlertReference(
                // A 45-minute snooze rewrite: inside the snoozed-bridge
                // horizon, outside the backward due-bridge grace.
                expectedFireDate: .now.addingTimeInterval(45 * 60),
                ringtoneID: "classic.default",
                parentAlarmID: alarm.id
            ),
            alarmKitID: bridgeID
        )

        await store.handleAppOpened()

        XCTAssertNotNil(store.alarms.first?.activeOverride)
        XCTAssertFalse(manager.cancelIDs.contains(bridgeID))
    }

    func testReconcileRestoresDespiteNearFutureSiblingWhenNotSnoozed() async throws {
        // A sibling occurrence 45 minutes out with snoozeCount == 0 must not
        // defer: if that sibling's schedule failed, deferral would suppress
        // the canonical restore across a real occurrence (missed alarm).
        let alarm = makeAlarm(
            overrideKind: .modifyNext,
            restoreAnchorDate: .now.addingTimeInterval(-60),
            lifecycleState: .scheduled
        )
        let bridgeID = try XCTUnwrap(alarm.activeOverride?.bridgeAlarmIDs.first)
        let (store, manager, _) = makeStore(alarm: alarm, withSession: false)
        AlertReferenceStore(defaults: defaults).record(
            AlertReference(
                expectedFireDate: .now.addingTimeInterval(45 * 60),
                ringtoneID: "classic.default",
                parentAlarmID: alarm.id
            ),
            alarmKitID: bridgeID
        )

        await store.handleAppOpened()

        XCTAssertNil(store.alarms.first?.activeOverride)
        XCTAssertTrue(manager.scheduledIDs.contains(alarm.id))
    }

    func testReconcileModifyNextDefersRestoreForPendingBridgeDisarm() async throws {
        let alarm = makeAlarm(
            overrideKind: .modifyNext,
            restoreAnchorDate: .now.addingTimeInterval(-60),
            lifecycleState: .scheduled
        )
        let bridgeID = try XCTUnwrap(alarm.activeOverride?.bridgeAlarmIDs.first)
        let (store, manager, _) = makeStore(alarm: alarm, withSession: false)
        let persistence = AlarmPersistence(defaults: defaults)
        persistence.savePendingDisarmAlarmIDs([bridgeID])

        await store.handleAppOpened()

        XCTAssertNotNil(store.alarms.first?.activeOverride)
        XCTAssertTrue(Set(alarm.activeOverride!.bridgeAlarmIDs).isDisjoint(with: Set(manager.cancelIDs)))
        XCTAssertEqual(persistence.loadPendingDisarmAlarmIDs(), [bridgeID])
    }

    func testReconcileModifyNextRestoresWithoutPendingDisarm() async {
        let alarm = makeAlarm(
            overrideKind: .modifyNext,
            restoreAnchorDate: .now.addingTimeInterval(-60),
            lifecycleState: .scheduled
        )
        let (store, manager, _) = makeStore(alarm: alarm, withSession: false)

        await store.handleAppOpened()

        XCTAssertNil(store.alarms.first?.activeOverride)
        XCTAssertTrue(store.alarms.first?.isEnabled == true)
        XCTAssertTrue(Set(alarm.activeOverride!.bridgeAlarmIDs).isSubset(of: Set(manager.cancelIDs)))
        XCTAssertTrue(manager.scheduledIDs.contains(alarm.id))
    }

    func testPendingDisarmForDifferentAlarmDoesNotBlockModifyNextRestore() async {
        let alarm = makeAlarm(
            overrideKind: .modifyNext,
            restoreAnchorDate: .now.addingTimeInterval(-60),
            lifecycleState: .scheduled
        )
        let otherAlarm = makeAlarm(lifecycleState: .scheduled)
        let (store, manager, _) = makeStore(
            alarm: alarm,
            withSession: false,
            additionalAlarms: [otherAlarm]
        )
        let persistence = AlarmPersistence(defaults: defaults)
        persistence.savePendingDisarmAlarmIDs([otherAlarm.id])

        await store.handleAppOpened()

        let restoredAlarm = store.alarms.first { $0.id == alarm.id }
        XCTAssertNil(restoredAlarm?.activeOverride)
        XCTAssertTrue(Set(alarm.activeOverride!.bridgeAlarmIDs).isSubset(of: Set(manager.cancelIDs)))
        XCTAssertTrue(manager.scheduledIDs.contains(alarm.id))
    }

    func testModifyNextRestoresAfterPendingDisarmCycleCompletes() async throws {
        let alarm = makeAlarm(
            overrideKind: .modifyNext,
            restoreAnchorDate: .now.addingTimeInterval(-60),
            lifecycleState: .scheduled
        )
        let bridgeID = try XCTUnwrap(alarm.activeOverride?.bridgeAlarmIDs.first)
        let (store, manager, _) = makeStore(alarm: alarm, withSession: false)
        let persistence = AlarmPersistence(defaults: defaults)
        persistence.savePendingDisarmAlarmIDs([bridgeID])

        await store.handleAppOpened()
        await store.process(event: .disarmRequested(alarmKitID: bridgeID), for: alarm.id)
        await store.completeDisarmChallenge(for: alarm.id)
        await store.handleAppOpened()

        XCTAssertNil(store.alarms.first?.activeOverride)
        XCTAssertTrue(Set(alarm.activeOverride!.bridgeAlarmIDs).isSubset(of: Set(manager.cancelIDs)))
        XCTAssertTrue(manager.scheduledIDs.contains(alarm.id))
    }

    func testDeleteDuringWakeCheckStartupCancelsLateScheduledBackup() async {
        let alarm = makeAlarm()
        let (store, manager, _) = makeStore(alarm: alarm, withSession: false)
        manager.holdSchedules = true
        let scheduled = expectation(description: "backup schedule started")
        manager.onScheduleStarted = { scheduled.fulfill() }

        let task = Task { @MainActor in
            await store.startWakeCheckSession(
                for: alarm.id,
                alarm: alarm,
                settings: SharedAlarmSettings.featureDefaults
            )
        }
        let scheduleWaitResult = await XCTWaiter.fulfillment(of: [scheduled], timeout: 1)
        XCTAssertEqual(scheduleWaitResult, .completed)

        store.deleteAlarm(alarm)
        manager.resumeSchedule()
        await task.value

        XCTAssertGreaterThanOrEqual(manager.stopIDs.filter { $0 == alarm.id }.count, 2)
        XCTAssertGreaterThanOrEqual(manager.cancelIDs.filter { $0 == alarm.id }.count, 2)
    }

    func testGlobalKillSwitchReArmsEnabledAlarmBeforeReturning() async {
        let alarm = makeAlarm()
        let (store, manager, _) = makeStore(alarm: alarm, withSession: true)

        await store.disableWakeUpCheckFeatureGlobally()

        XCTAssertTrue(manager.stopIDs.contains(alarm.id))
        XCTAssertTrue(manager.cancelIDs.contains(alarm.id))
        XCTAssertTrue(manager.scheduledIDs.contains(alarm.id))
        XCTAssertTrue(store.wakeCheckSessions.isEmpty)
        XCTAssertEqual(store.alarms.first?.lifecycleState, .scheduled)
    }

    func testLateBackupWriteAfterSessionEndedIsReconciled() async throws {
        let alarm = makeAlarm()
        let (store, manager, _) = makeStore(alarm: alarm, withSession: false)
        manager.holdSchedules = true
        let scheduled = expectation(description: "backup schedule started")
        manager.onScheduleStarted = { scheduled.fulfill() }

        let task = Task { @MainActor in
            await store.startWakeCheckSession(
                for: alarm.id,
                alarm: alarm,
                settings: SharedAlarmSettings.featureDefaults
            )
        }
        let scheduleWaitResult = await XCTWaiter.fulfillment(of: [scheduled], timeout: 1)
        XCTAssertEqual(scheduleWaitResult, .completed)

        // Session ends while the backup registration is still in flight: the
        // alarm is disabled and the check confirmed, so the late write must be
        // detected and the stale backup removed from AlarmKit.
        try await store.setAlarmEnabled(alarm, enabled: false)
        await store.confirmWakeUpCheck(for: alarm.id)
        let stopsBefore = manager.stopIDs.filter { $0 == alarm.id }.count
        let cancelsBefore = manager.cancelIDs.filter { $0 == alarm.id }.count

        manager.resumeSchedule()
        await task.value

        XCTAssertGreaterThan(manager.stopIDs.filter { $0 == alarm.id }.count, stopsBefore)
        XCTAssertGreaterThan(manager.cancelIDs.filter { $0 == alarm.id }.count, cancelsBefore)
    }

    func testCompleteDisarmChallengeRetainsLateBackstopSlotWhenCancellationFailsTwice() async {
        let alarm = makeAlarm(lifecycleState: .awaitingDisarmChallenge)
        let (store, manager, _) = makeStore(alarm: alarm, withSession: false)
        let backstopID = UUID()
        BackstopSlotStore.set(backstopID: backstopID, forParent: alarm.id, defaults: defaults)
        defer { BackstopSlotStore.clear(forParent: alarm.id, defaults: defaults) }
        manager.stopFailureIDs.insert(backstopID)
        manager.cancelFailureIDs.insert(backstopID)
        // Removal cannot be verified when the runtime read fails, so the slot must be retained.
        manager.alarmsReadFails = true

        await store.completeDisarmChallenge(for: alarm.id)

        XCTAssertEqual(BackstopSlotStore.backstopID(forParent: alarm.id, defaults: defaults), backstopID)
        XCTAssertEqual(manager.stopIDs.filter { $0 == backstopID }.count, 2)
        XCTAssertEqual(manager.cancelIDs.filter { $0 == backstopID }.count, 2)
    }

    func testCompleteDisarmChallengeClearsLateBackstopSlotWhenCancellationSucceeds() async {
        let alarm = makeAlarm(lifecycleState: .awaitingDisarmChallenge)
        let (store, manager, _) = makeStore(alarm: alarm, withSession: false)
        let backstopID = UUID()
        BackstopSlotStore.set(backstopID: backstopID, forParent: alarm.id, defaults: defaults)
        defer { BackstopSlotStore.clear(forParent: alarm.id, defaults: defaults) }

        await store.completeDisarmChallenge(for: alarm.id)

        XCTAssertNil(BackstopSlotStore.backstopID(forParent: alarm.id, defaults: defaults))
        XCTAssertEqual(manager.stopIDs.filter { $0 == backstopID }.count, 1)
        XCTAssertEqual(manager.cancelIDs.filter { $0 == backstopID }.count, 1)
    }

    private func makeStore(
        alarm: UserAlarm,
        withSession: Bool,
        modifiedDuringSession: Bool = false,
        alarmsReadFails: Bool = false,
        additionalAlarms: [UserAlarm] = []
    ) -> (AlarmStore, FakeAlarmManager, FakeWakeCheckNotificationService) {
        let persistence = AlarmPersistence(defaults: defaults)
        persistence.saveUserAlarms([alarm] + additionalAlarms)
        if withSession {
            let session = WakeCheckSession(
                alarmID: alarm.id,
                cycle: 1,
                checkAt: .now,
                deadlineAt: .now.addingTimeInterval(60),
                notificationID: WakeUpCheckNotificationConstants.notificationID(alarmID: alarm.id, cycle: 1),
                modifiedDuringSession: modifiedDuringSession
            )
            persistence.saveWakeCheckSessions([alarm.id: session])
        }

        let manager = FakeAlarmManager()
        manager.alarmsReadFails = alarmsReadFails
        let notifications = FakeWakeCheckNotificationService()
        let store = AlarmStore(
            alarmManager: manager,
            permissionService: TestAlarmPermissions(),
            notificationPermissionService: TestNotificationPermissions(),
            environment: AlarmStoreEnvironment(
                liveActivitiesEnabled: { true },
                isInteractivelyVisible: { true },
                syncNapActivity: { _ in },
                stopNapActivity: {},
                openSettings: {},
                protectedDataAvailableNotification: nil
            ),
            userDefaults: defaults,
            wakeCheckNotificationService: notifications
        )
        store.permissionStatus = .authorized
        return (store, manager, notifications)
    }

    private func makeAlarm(
        repeating: Bool = true,
        overrideKind: OverrideKind? = nil,
        restoreAnchorDate: Date? = nil,
        lifecycleState: AlarmLifecycleState = .awaitingWakeCheck
    ) -> UserAlarm {
        let id = UUID()
        let bridgeIDs = [UUID(), UUID()]
        return UserAlarm(
            id: id,
            trigger: .time(hour: 7, minute: 0),
            recurrence: repeating ? .weekly([.monday]) : .none,
            deleteAfterUse: false,
            activeOverride: overrideKind.map {
                OverrideState(
                    kind: $0,
                    bridgeAlarmIDs: bridgeIDs,
                    restoreAnchorDate: restoreAnchorDate ?? .now.addingTimeInterval(3_600)
                )
            },
            lifecycleState: lifecycleState
        )
    }
}

@MainActor
private final class FakeAlarmManager: AlarmManagerScheduling {
    private enum TestError: Error { case scheduleFailed, alarmsReadFailed, stopFailed, cancelFailed }

    var scheduledIDs: [UUID] = []
    var stopIDs: [UUID] = []
    var cancelIDs: [UUID] = []
    var holdSchedules = false
    var alarmsReadFails = false
    var stopFailureIDs = Set<UUID>()
    var cancelFailureIDs = Set<UUID>()
    var onScheduleStarted: (() -> Void)?
    private var scheduleContinuation: CheckedContinuation<Void, Never>?

    var touchedIDs: [UUID] { scheduledIDs + stopIDs + cancelIDs }
    var alarms: [ScheduledAlarm] {
        get throws {
            if alarmsReadFails { throw TestError.alarmsReadFailed }
            return []
        }
    }

    func alarmUpdatesForStore() -> AsyncStream<[ScheduledAlarm]>? { nil }

    func schedule(
        id: UUID,
        configuration: AlarmSchedulingRequest
    ) async throws {
        scheduledIDs.append(id)
        if holdSchedules {
            await withCheckedContinuation { continuation in
                scheduleContinuation = continuation
                onScheduleStarted?()
            }
        }
        throw TestError.scheduleFailed
    }

    func stop(id: UUID) throws {
        stopIDs.append(id)
        if stopFailureIDs.contains(id) { throw TestError.stopFailed }
    }

    func cancel(id: UUID) throws {
        cancelIDs.append(id)
        if cancelFailureIDs.contains(id) { throw TestError.cancelFailed }
    }

    func resumeSchedule() {
        scheduleContinuation?.resume()
        scheduleContinuation = nil
    }
}

@MainActor
private final class FakeWakeCheckNotificationService: WakeUpCheckNotificationServicing {
    var scheduledIDs: [String] = []
    var cancelledIDs: [String] = []

    func scheduleWakeCheckNotification(
        alarmID: UUID,
        cycle: Int,
        triggerDate: Date,
        shouldSchedule: @escaping @MainActor () -> Bool
    ) async {
        guard shouldSchedule() else { return }
        scheduledIDs.append(WakeUpCheckNotificationConstants.notificationID(alarmID: alarmID, cycle: cycle))
    }

    func cancelNotification(id: String) {
        cancelledIDs.append(id)
    }

    func ensureCategoryRegistered() {}
}
