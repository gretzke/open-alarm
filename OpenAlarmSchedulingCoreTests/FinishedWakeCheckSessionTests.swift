import XCTest

@testable import OpenAlarmSchedulingCore

@MainActor
final class FinishedWakeCheckSessionTests: ActiveOccurrenceTestCase {
    private func checking(_ kind: AlarmKind) async throws -> Occurrence {
        let o = try await prepare(kind)
        try await ring(o)
        try await stopForTasks(o)
        await o.store.completeDisarmChallenge(for: o.id)
        XCTAssertEqual(o.store.wakeCheckSessions[o.id]?.cycle, 1)
        guard case .wakeCheckBackup = manager.requests[o.id] else {
            XCTFail("Initial check did not start")
            return o
        }
        return o
    }

    private enum Expiry: CaseIterable { case fixed, configured }

    private func stopBackup(_ o: Occurrence, expiry: Expiry = .fixed) async throws {
        var sessions = persistence.loadWakeCheckSessions()
        var session = try XCTUnwrap(sessions[o.id])
        let timeout = session.deadlineAt.timeIntervalSince(session.checkAt)
        session.deadlineAt = Date.now.addingTimeInterval(-1)
        session.checkAt = expiry == .fixed ? .now.addingTimeInterval(-90) : session.deadlineAt.addingTimeInterval(-timeout)
        sessions[o.id] = session
        persistence.saveWakeCheckSessions(sessions)
        try await ring(o, observed: false)
        try await stopForTasks(o)
    }

    private func volumeStep(_ store: AlarmStore) async {
        var settings = store.defaultSharedSettings
        settings.volume = AlarmVolumeSettings(targetPercent: settings.volume.targetPercent + 1)
        store.updateDefaultSharedSettings(settings)
        await store.settingsRescheduleTask?.value
    }

    private func checkPrimary(_ alarm: UserAlarm, _ step: String, line: UInt = #line) {
        let id = alarm.id
        guard case .primary(_, let actual, _, _, _) = manager.requests[id] else {
            if case .wakeCheckBackup = manager.requests[id] {
                return XCTFail("\(step) backup replaced primary", line: line)
            }
            return XCTFail("\(step) missing primary", line: line)
        }
        XCTAssertEqual(actual, .runtimeSchedule(for: alarm), "\(step) wrong schedule", line: line)
        XCTAssertEqual(Set(manager.requests.keys), [id], "\(step) extra registration", line: line)
    }

    private func checkWithDefaultsOff(_ kind: AlarmKind) async throws -> Occurrence {
        let o = try await checking(kind)
        var settings = o.store.defaultSharedSettings
        settings.wakeUpCheckEnabled = false
        o.store.updateDefaultSharedSettings(settings)
        await o.store.settingsRescheduleTask?.value
        guard case .wakeCheckBackup = manager.requests[o.id] else {
            XCTFail("Plain toggle lost running check")
            return o
        }
        return o
    }

    private func afterPlainToggle(_ kind: AlarmKind, expiry: Expiry) async throws -> AlarmStore {
        let o = try await checkWithDefaultsOff(kind)
        try await stopBackup(o, expiry: expiry)
        await o.store.completeDisarmChallenge(for: o.id)
        func verify(_ store: AlarmStore, _ step: String) {
            if kind == .repeating {
                checkPrimary(o.alarm, step)
            } else {
                XCTAssertTrue(manager.requests.isEmpty, "\(step) completed one-time alarm still armed")
                XCTAssertEqual(store.alarms.first?.isEnabled, false)
            }
            XCTAssertEqual(store.wakeCheckSessions[o.id], persistence.loadWakeCheckSessions()[o.id])
            XCTAssertNil(store.wakeCheckSessions[o.id]?.cycle, "\(step) retained finished cycle")
        }
        verify(o.store, "Completion")
        await o.store.handleAppOpened()
        verify(o.store, "Reopen")
        let relaunched = launchStore()
        await relaunched.handleAppOpened()
        verify(relaunched, "Relaunch")
        return relaunched
    }

    @discardableResult
    private func editTime(_ store: AlarmStore, hours: Int, days: Set<AlarmWeekday>? = nil) async throws -> UserAlarm {
        let alarm = try XCTUnwrap(store.alarms.first)
        var draft = AlarmDraft(alarm: alarm)
        draft.time = alarm.isRepeating ? weeklyEditTime(minutesAgo: hours * 10) : Date.now.addingTimeInterval(Double(hours) * 3600)
        if let days { draft.repeatDays = days }
        let scope = AlarmSaveScopePolicy.shouldPrompt(existing: alarm, draft: draft, defaults: store.defaultSharedSettings)
        try await store.updateAlarm(alarm, with: draft, clearNextOverride: scope)
        let updated = try XCTUnwrap(store.alarms.first)
        XCTAssertEqual(updated.hour, Calendar.autoupdatingCurrent.component(.hour, from: draft.time))
        XCTAssertEqual(Set(updated.repeatDays), draft.repeatDays)
        XCTAssertTrue(updated.isEnabled)
        return updated
    }

    private func checkLaterChanges(_ kind: AlarmKind, changeDays: Bool = false) async throws {
        for expiry in Expiry.allCases {
            let store = try await afterPlainToggle(kind, expiry: expiry)
            XCTAssertEqual(store.regularAlarmPresentations.first?.isInteractive, true, "Row locked after deadline")
            // Continue through the public API even if the kept row blocks the UI.
            let first = try await editTime(store, hours: 2)
            checkPrimary(first, "First edit")
            await store.handleAppOpened()
            checkPrimary(first, "Reopen after first edit")
            XCTAssertEqual(store.runtimePhases[first.id], .scheduled(alarmKitIDs: [first.id]), "Reopen blocked edits")
            let second = try await editTime(store, hours: 3, days: changeDays ? [.monday] : nil)
            checkPrimary(second, "Second edit")
            try await store.setAlarmEnabled(second, enabled: false, skipNext: kind == .repeating ? false : nil)
            let off = try XCTUnwrap(store.alarms.first)
            XCTAssertFalse(off.isEnabled)
            XCTAssertTrue(manager.requests.isEmpty, "Off still registered")
            try await store.setAlarmEnabled(off, enabled: true)
            checkPrimary(second, "Re-enable")
            await volumeStep(store)
            checkPrimary(second, "Defaults change")
            XCTAssertNil(persistence.loadWakeCheckSessions()[second.id]?.cycle, "Defaults retained finished cycle")
            store.deleteAlarm(try XCTUnwrap(store.alarms.first))
            XCTAssertNil(persistence.loadWakeCheckSessions()[second.id])
            XCTAssertTrue(manager.requests.isEmpty)
        }
    }

    func testPlainRepeating() async throws { try await checkLaterChanges(.repeating) }
    func testPlainWeekdays() async throws { try await checkLaterChanges(.repeating, changeDays: true) }
    func testPlainKept() async throws { try await checkLaterChanges(.kept) }

    func testPlainOffBeforeRefresh() async throws {
        for expiry in Expiry.allCases {
            let store = try await afterPlainToggle(.repeating, expiry: expiry)
            let edited = try await editTime(store, hours: 2)
            checkPrimary(edited, "First edit")
            try await store.setAlarmEnabled(edited, enabled: false, skipNext: false)
            XCTAssertTrue(manager.requests.isEmpty)
            await store.handleAppOpened()
            try await store.setAlarmEnabled(XCTUnwrap(store.alarms.first), enabled: true)
            XCTAssertTrue(store.alarms.first?.isEnabled == true)
            checkPrimary(edited, "Re-enable after reopen")
            await volumeStep(store)
            checkPrimary(edited, "Defaults after re-enable")
            await store.disableWakeUpCheckFeatureGlobally()
            await store.settingsRescheduleTask?.value
            XCTAssertNil(persistence.loadWakeCheckSessions()[edited.id])
            checkPrimary(edited, "Global disable")
        }
    }

    func testDisposableIsDeletedAtCompletion() async throws {
        let o = try await checkWithDefaultsOff(.disposable)
        try await stopBackup(o)
        await o.store.completeDisarmChallenge(for: o.id)
        assertOutcome(.deleted, o.store, o.id)
        XCTAssertNil(persistence.loadWakeCheckSessions()[o.id])
    }

    func testEditedOneTimeAlarmStillFinishesAtCompletion() async throws {
        let o = try await checkWithDefaultsOff(.kept)
        try await editTime(o.store, hours: 2)
        XCTAssertEqual(o.store.hasPendingEdit(o.id), true)
        try await stopBackup(o)
        await o.store.completeDisarmChallenge(for: o.id)
        assertOutcome(.rearmed, o.store, o.id)
        checkPrimary(try XCTUnwrap(o.store.alarms.first), "Saved edit")
        XCTAssertNil(persistence.loadWakeCheckSessions()[o.id])
    }

    private func modifyNext(_ o: Occurrence) async throws -> Set<UUID> {
        var draft = AlarmDraft(alarm: o.alarm)
        draft.time = .now.addingTimeInterval(7200)
        try await o.store.updateNextAlarmOccurrence(o.alarm, with: draft)
        let bridges = try XCTUnwrap(o.store.alarms.first?.activeOverride?.bridgeAlarmIDs)
        XCTAssertEqual(bridges.count, SchedulingConstants.bridgeWindowSize)
        return Set(bridges)
    }

    func testModifyNextKeepsBridgesAtCompletion() async throws {
        let o = try await checkWithDefaultsOff(.repeating)
        let bridges = try await modifyNext(o)
        let dates = try bridgeDates(bridges)
        try await stopBackup(o)
        await o.store.completeDisarmChallenge(for: o.id)
        XCTAssertNil(o.store.wakeCheckSessions[o.id])
        XCTAssertNil(persistence.loadWakeCheckSessions()[o.id])
        let rebuilt = try assertKeptDailyBridges(o.store, keeping: bridges, dates: dates)
        await o.store.handleAppOpened()
        XCTAssertEqual(o.store.runtimePhases[o.id], .overrideActive(bridgeAlarmIDs: rebuilt))
    }

    func testBridgeBeforeDeadlineCancelsBackupAndKeepsRemainingBridges() async throws {
        let alarm = UserAlarm(
            trigger: .time(hour: 23, minute: 50), recurrence: .weekly(AlarmWeekday.allCases),
            deleteAfterUse: false
        )
        let store = try await makeStore([alarm])
        var settings = store.defaultSharedSettings
        settings.wakeUpCheckDelayMinutes = 30
        store.updateDefaultSharedSettings(settings)
        await store.settingsRescheduleTask?.value
        try await startCheck(store, alarm.id)

        settings.wakeUpCheckEnabled = false
        store.updateDefaultSharedSettings(settings)
        await store.settingsRescheduleTask?.value
        var draft = AlarmDraft(alarm: alarm)
        draft.time = try XCTUnwrap(Calendar.current.date(bySettingHour: 0, minute: 5, second: 0, of: .now))
        try await store.updateNextAlarmOccurrence(alarm, with: draft)
        var modified = try XCTUnwrap(store.alarms.first)
        let bridges = try XCTUnwrap(modified.activeOverride?.bridgeAlarmIDs)
        XCTAssertEqual(bridges.count, SchedulingConstants.bridgeWindowSize)
        // Advance the simulated first occurrence and keep the rest of the window.
        let firstID = try XCTUnwrap(bridges.first)
        try makeDue(firstID)
        modified.nextTriggerOverrideDate = try XCTUnwrap(references.reference(alarmKitID: firstID)).expectedFireDate
        persistence.saveUserAlarms([modified])
        let dates = try bridgeDates(Set(bridges.dropFirst()))
        let first = Occurrence(kind: .modified, alarm: modified, store: store)
        try await ring(first, observed: false)
        try await stopForTasks(first)
        guard case .wakeCheckBackup(_, let deadline, _, _) = manager.requests[alarm.id] else {
            return XCTFail("Missing backup before bridge completion")
        }
        XCTAssertGreaterThan(deadline, .now)
        await store.completeDisarmChallenge(for: alarm.id)
        XCTAssertNil(persistence.loadWakeCheckSessions()[alarm.id])
        XCTAssertNil(manager.requests[alarm.id])
        try assertKeptDailyBridges(store, keeping: Set(bridges.dropFirst()), dates: dates)
    }

    func testConfirmationCancelsBackupBeforeRemovingSession() async throws {
        let o = try await checking(.repeating)
        var sessionAtCancel: WakeCheckSession?
        manager.onCancel = { [unowned self] id in
            if id == o.id { sessionAtCancel = persistence.loadWakeCheckSessions()[id] }
        }
        await o.store.confirmWakeUpCheck(for: o.id)
        manager.onCancel = nil
        XCTAssertEqual(sessionAtCancel?.cycle, 1)
        XCTAssertNil(persistence.loadWakeCheckSessions()[o.id])
    }

    func testSessionEndsBeforePrimaryRegistration() async throws {
        let o = try await checkWithDefaultsOff(.repeating)
        try await stopBackup(o)
        o.store.wakeUpCheckConfirmationPresentation = WakeUpCheckConfirmationPresentation(id: o.id)
        persistence.savePendingWakeUpCheckShowConfirmUIIDs([o.id])
        AlarmIntentLifecycle.saveGraceAppliedIDs([o.id], defaults: defaults)
        manager.holdID = o.id
        manager.onHold = { [unowned self] in
            defer { manager.releaseSchedule() }
            XCTAssertNil(o.store.wakeCheckSessions[o.id])
            XCTAssertNil(persistence.loadWakeCheckSessions()[o.id])
            XCTAssertNil(o.store.wakeUpCheckConfirmationPresentation)
            XCTAssertTrue(persistence.loadPendingWakeUpCheckShowConfirmUIIDs().isEmpty)
            XCTAssertTrue(AlarmIntentLifecycle.loadGraceAppliedIDs(defaults: defaults).isEmpty)
        }
        await o.store.completeDisarmChallenge(for: o.id)
        manager.onHold = nil
        XCTAssertNil(manager.holdID)
        checkPrimary(o.alarm, "Completion")
    }

    func testCheckStillEnabledStartsCycleTwo() async throws {
        let o = try await checking(.repeating)
        try await stopBackup(o)
        await o.store.completeDisarmChallenge(for: o.id)
        XCTAssertEqual(o.store.wakeCheckSessions[o.id]?.cycle, 2)
        XCTAssertEqual(persistence.loadWakeCheckSessions()[o.id]?.cycle, 2)
        guard case .wakeCheckBackup = manager.requests[o.id] else { return XCTFail("Missing backup") }
    }

    func testDisabledRepeatingAlarmStaysOffAfterBackupTasksAndReopen() async throws {
        let o = try await checking(.repeating)
        try await o.store.setAlarmEnabled(o.alarm, enabled: false, skipNext: false)
        var settings = o.store.defaultSharedSettings
        settings.wakeUpCheckEnabled = false
        o.store.updateDefaultSharedSettings(settings)
        await o.store.settingsRescheduleTask?.value
        try await stopBackup(o)
        await o.store.completeDisarmChallenge(for: o.id)
        XCTAssertNil(persistence.loadWakeCheckSessions()[o.id])
        XCTAssertEqual(persistence.loadUserAlarms().first?.isEnabled, false)
        XCTAssertEqual(o.store.runtimePhases[o.id], .idle)
        XCTAssertTrue(manager.requests.isEmpty)
        await o.store.handleAppOpened()
        XCTAssertEqual(o.store.alarms.first?.isEnabled, false)
        XCTAssertEqual(o.store.runtimePhases[o.id], .idle)
        XCTAssertTrue(manager.requests.isEmpty)
    }

    func testDisabledRepeatingAlarmWithCheckOnStartsCycleTwo() async throws {
        let o = try await checking(.repeating)
        try await o.store.setAlarmEnabled(o.alarm, enabled: false, skipNext: false)
        try await stopBackup(o)
        await o.store.completeDisarmChallenge(for: o.id)
        XCTAssertEqual(o.store.alarms.first?.isEnabled, false)
        XCTAssertEqual(o.store.wakeCheckSessions[o.id]?.cycle, 2)
        guard case .wakeCheckBackup = manager.requests[o.id] else { return XCTFail("Missing backup") }
    }

    func testSkipNextKeepsBridgesAfterBackupTasks() async throws {
        let o = try await checkWithDefaultsOff(.repeating)
        try await o.store.setAlarmEnabled(o.alarm, enabled: false, skipNext: true)
        let bridges = try XCTUnwrap(o.store.alarms.first?.activeOverride?.bridgeAlarmIDs)
        XCTAssertEqual(bridges.count, SchedulingConstants.bridgeWindowSize)
        let dates = try bridgeDates(Set(bridges))
        try await stopBackup(o)
        await o.store.completeDisarmChallenge(for: o.id)
        XCTAssertEqual(o.store.alarms.first?.isSkippingNext, true)
        let rebuilt = try assertKeptDailyBridges(o.store, keeping: Set(bridges), dates: dates)
        await o.store.handleAppOpened()
        XCTAssertEqual(o.store.runtimePhases[o.id], .overrideActive(bridgeAlarmIDs: rebuilt))
        XCTAssertEqual(Set(manager.requests.keys), rebuilt)
    }
}

extension FinishedWakeCheckSessionTests {
    private func setDeadline(_ id: UUID, remaining: TimeInterval = -1200) throws {
        var session = try XCTUnwrap(persistence.loadWakeCheckSessions()[id])
        session.deadlineAt = Date.now.addingTimeInterval(remaining)
        session.checkAt = session.deadlineAt.addingTimeInterval(-60)
        persistence.saveWakeCheckSessions([id: session])
    }

    private func openWithFinishedCheck(_ o: Occurrence) async throws -> AlarmStore {
        try setDeadline(o.id)
        let store = launchStore()
        XCTAssertNotNil(store.wakeCheckSessions[o.id])
        await store.handleAppOpened()
        XCTAssertNil(store.wakeCheckSessions[o.id])
        XCTAssertNil(persistence.loadWakeCheckSessions()[o.id])
        return store
    }

    private func checkNextEdit(_ store: AlarmStore) async throws {
        let next = try await editTime(store, hours: 3)
        checkPrimary(next, "Edit after recovery")
    }

    private func installOldPrimary(_ o: Occurrence) async throws {
        let request = AlarmSchedulingRequest.makeConfiguration(
            for: o.alarm, schedule: .runtimeSchedule(for: o.alarm),
            defaultSharedSettings: o.store.defaultSharedSettings
        )
        try await manager.schedule(id: o.id, configuration: request)
    }

    func testRecoverEditedRepeatingAlarm() async throws {
        let o = try await checkWithDefaultsOff(.repeating)
        try await installOldPrimary(o)
        let edited = try await editTime(o.store, hours: 2)
        checkPrimary(o.alarm, "Before recovery")
        let store = try await openWithFinishedCheck(o)
        checkPrimary(edited, "Recovered")
        try await checkNextEdit(store)
    }

    func testRecoverDisabledRepeatingAlarm() async throws {
        let o = try await checkWithDefaultsOff(.repeating)
        try await installOldPrimary(o)
        try await o.store.setAlarmEnabled(o.alarm, enabled: false, skipNext: false)
        XCTAssertNil(manager.requests[o.id])
        let store = try await openWithFinishedCheck(o)
        XCTAssertEqual(store.alarms.first?.isEnabled, false)
        XCTAssertTrue(manager.requests.isEmpty)
        try await checkNextEdit(store)
    }

    func testRecoverReenabledRepeatingAlarmWithoutRegistration() async throws {
        let o = try await checkWithDefaultsOff(.repeating)
        try await o.store.setAlarmEnabled(o.alarm, enabled: false, skipNext: false)
        try manager.cancel(id: o.id)
        try await o.store.setAlarmEnabled(XCTUnwrap(o.store.alarms.first), enabled: true)
        var saved = try XCTUnwrap(persistence.loadUserAlarms().first)
        saved.lifecycleState = .scheduled
        persistence.saveUserAlarms([saved])
        XCTAssertTrue(manager.requests.isEmpty)
        let store = try await openWithFinishedCheck(o)
        checkPrimary(saved, "Recovered")
        try await checkNextEdit(store)
    }

    func testRecoverCompletedOneTimeAlarm() async throws {
        let o = try await checkWithDefaultsOff(.kept)
        try manager.cancel(id: o.id)
        var saved = o.alarm
        saved.isEnabled = false
        saved.lifecycleState = .completed
        persistence.saveUserAlarms([saved])
        let store = try await openWithFinishedCheck(o)
        XCTAssertEqual(store.alarms.first?.isEnabled, false)
        XCTAssertEqual(store.regularAlarmPresentations.first?.isInteractive, true)
        XCTAssertTrue(manager.requests.isEmpty)
        try await checkNextEdit(store)
    }

    func testRecoverReenabledOneTimeAlarmWithNewTime() async throws {
        let o = try await checkWithDefaultsOff(.kept)
        try manager.cancel(id: o.id)
        try await o.store.setAlarmEnabled(o.alarm, enabled: false)
        let edited = try await editTime(o.store, hours: 2)
        XCTAssertTrue(manager.requests.isEmpty)
        let store = try await openWithFinishedCheck(o)
        checkPrimary(edited, "Recovered")
        try await checkNextEdit(store)
    }

    func testRecoverModifyNextKeepsBridges() async throws {
        let o = try await checkWithDefaultsOff(.repeating)
        let bridges = try await modifyNext(o)
        let dates = try bridgeDates(bridges)
        let calls = manager.calls.count
        let store = try await openWithFinishedCheck(o)
        let rebuilt = try assertKeptDailyBridges(store, keeping: bridges, dates: dates)
        XCTAssertEqual(store.runtimePhases[o.id], .overrideActive(bridgeAlarmIDs: rebuilt))
        let writes = manager.calls.dropFirst(calls)
        XCTAssertEqual(Array(writes.prefix(2)), [.stop(o.id), .cancel(o.id)])
        XCTAssertEqual(writes.count, 2)
        XCTAssertEqual(bridges, rebuilt)
        try await checkNextEdit(store)
    }

    private func storedBackup(remaining: TimeInterval = -1200) async throws -> Occurrence {
        let o = try await checkWithDefaultsOff(.repeating)
        try setDeadline(o.id, remaining: remaining)
        let deadline = try XCTUnwrap(persistence.loadWakeCheckSessions()[o.id]?.deadlineAt)
        references.record(
            AlertReference(expectedFireDate: deadline, ringtoneID: initialSettings.ringtoneID, parentAlarmID: o.id),
            alarmKitID: o.id
        )
        try await manager.schedule(id: o.id, configuration: .wakeCheckBackup(
            o.alarm, deadlineAt: deadline, initialSettings, ringtoneID: initialSettings.ringtoneID
        ))
        return o
    }

    private func assertOpenKeepsCheck(_ o: Occurrence) async throws {
        let session = try XCTUnwrap(persistence.loadWakeCheckSessions()[o.id])
        let calls = manager.calls
        let registrations = Set(manager.requests.keys)
        XCTAssertFalse(registrations.isEmpty)
        let store = launchStore()
        await store.handleAppOpened()
        XCTAssertEqual(store.wakeCheckSessions[o.id], session)
        XCTAssertEqual(persistence.loadWakeCheckSessions()[o.id], session)
        XCTAssertEqual(Set(manager.requests.keys), registrations)
        XCTAssertEqual(manager.calls, calls)
    }

    func testRecoverExpiredCheckEnabledByCustomSettings() async throws {
        let o = try await storedBackup()
        var alarm = try XCTUnwrap(persistence.loadUserAlarms().first)
        alarm.settingsMode = .custom(initialSettings)
        persistence.saveUserAlarms([alarm])
        let store = launchStore()
        await store.handleAppOpened()
        XCTAssertNil(store.wakeCheckSessions[o.id])
        checkPrimary(alarm, "Expired custom check")
    }

    func testPreserveFutureDeadline() async throws {
        try await assertOpenKeepsCheck(storedBackup(remaining: 300))
    }

    func testPreserveDeadlineFiveMinutesAgo() async throws {
        let o = try await storedBackup(remaining: -300)
        references.clear(alarmKitID: o.id)
        try await assertOpenKeepsCheck(o)
    }

    func testPreserveAlertingBackup() async throws {
        let o = try await storedBackup()
        manager.alerting.insert(o.id)
        try await assertOpenKeepsCheck(o)
    }

    func testPreserveAlertingBridge() async throws {
        let o = try await checkWithDefaultsOff(.repeating)
        let bridges = try await modifyNext(o)
        try setDeadline(o.id)
        manager.alerting.insert(try XCTUnwrap(bridges.first))
        try await assertOpenKeepsCheck(o)
    }

    func testPreserveBackupSnoozedForAnHour() async throws {
        let o = try await storedBackup()
        var settings = o.store.defaultSharedSettings
        settings.snoozeDurationMinutes = 60
        o.store.updateDefaultSharedSettings(settings)
        await o.store.settingsRescheduleTask?.value
        try await ring(o, observed: false)
        let date = try await snooze(o, observed: false)
        XCTAssertEqual(date.timeIntervalSinceNow, 3600, accuracy: 5)
        try await assertOpenKeepsCheck(o)
    }

    func testPreserveOpenTasks() async throws {
        let o = try await storedBackup()
        try await ring(o, observed: false)
        try await stopForTasks(o)
        references.clear(alarmKitID: o.id)
        try await assertOpenKeepsCheck(o)
    }

    func testPreservePendingBridgeTasks() async throws {
        let o = try await checkWithDefaultsOff(.repeating)
        let bridges = try await modifyNext(o)
        try setDeadline(o.id)
        visible = false
        persistence.savePendingDisarmAlarmIDs([try XCTUnwrap(bridges.first)])
        try await assertOpenKeepsCheck(o)
    }

    func testPreserveBackupOnReadFailure() async throws {
        let o = try await storedBackup()
        manager.failRead = true
        try await assertOpenKeepsCheck(o)
    }
}

extension FinishedWakeCheckSessionTests {
    private var blockedConfirmations: Int {
        IntentDiagnostics.entries(defaults: defaults).filter { $0.contains("wake-check presentation blocked") }.count
    }

    // iOS delivers the tap before the app becomes visible.
    private func tapNotification(_ o: Occurrence) async {
        let blocked = blockedConfirmations
        visible = false
        persistence.savePendingWakeUpCheckShowConfirmUIIDs([o.id])
        NotificationCenter.default.post(name: .wakeUpCheckConfirmationRequested, object: nil)
        await waitForUpdate { blockedConfirmations > blocked }
        visible = true
        await o.store.handleAppOpened()
    }

    private func assertNoConfirmation(_ o: Occurrence, _ step: String, line: UInt = #line) {
        XCTAssertNil(o.store.wakeUpCheckConfirmationPresentation, "\(step) shows the confirmation", line: line)
        XCTAssertTrue(
            persistence.loadPendingWakeUpCheckShowConfirmUIIDs().isEmpty, "\(step) keeps the request", line: line
        )
    }

    private func assertNextCheckWaits(_ o: Occurrence, line: UInt = #line) throws {
        let session = try XCTUnwrap(o.store.wakeCheckSessions[o.id], line: line)
        XCTAssertEqual(session.cycle, 2, line: line)
        XCTAssertGreaterThan(session.checkAt, .now, line: line)
        assertNoConfirmation(o, "Next check", line: line)
    }

    private func firstNotificationWasCancelled(_ o: Occurrence) -> Bool {
        notifications.changes.contains(WakeUpCheckNotificationConstants.notificationID(alarmID: o.id, cycle: 1))
    }

    func testMissedCheckTapDuringTasksDoesNotOpenNextCheck() async throws {
        let o = try await checking(.repeating)
        XCTAssertFalse(firstNotificationWasCancelled(o))
        try await stopBackup(o)
        XCTAssertTrue(firstNotificationWasCancelled(o), "Tasks keep the notification of the missed check")
        await tapNotification(o)
        assertNoConfirmation(o, "Tap during tasks")
        XCTAssertEqual(o.store.disarmPresentation?.id, o.id)
        await o.store.completeDisarmChallenge(for: o.id)
        try assertNextCheckWaits(o)
        await o.store.handleAppOpened()
        try assertNextCheckWaits(o)
    }

    func testConfirmationOnScreenClosesWhenMissedCheckTasksOpen() async throws {
        let o = try await checking(.repeating)
        try setDeadline(o.id, remaining: 30)
        await o.store.handleAppOpened()
        XCTAssertEqual(o.store.wakeUpCheckConfirmationPresentation?.id, o.id)
        try await stopBackup(o)
        assertNoConfirmation(o, "Tasks of the missed check")
        XCTAssertEqual(o.store.disarmPresentation?.id, o.id)
        await o.store.completeDisarmChallenge(for: o.id)
        try assertNextCheckWaits(o)
    }

    func testExpiredCheckTapShowsNothing() async throws {
        let o = try await checking(.repeating)
        try setDeadline(o.id, remaining: -60)
        await tapNotification(o)
        assertNoConfirmation(o, "Tap after the deadline")
        XCTAssertNil(o.store.disarmPresentation)
        XCTAssertEqual(o.store.wakeCheckSessions[o.id]?.cycle, 1)
        XCTAssertEqual(persistence.loadWakeCheckSessions()[o.id]?.cycle, 1)
    }

    func testTapDuringOpenTasksInsideWindowShowsNothing() async throws {
        let o = try await checking(.repeating)
        try setDeadline(o.id, remaining: 30)
        try await ring(o, observed: false)
        try await stopForTasks(o)
        assertNoConfirmation(o, "Opening the tasks")
        XCTAssertFalse(firstNotificationWasCancelled(o))
        await tapNotification(o)
        assertNoConfirmation(o, "Tap during tasks")
        await o.store.handleAppOpened()
        assertNoConfirmation(o, "App open during tasks")
        XCTAssertEqual(o.store.disarmPresentation?.id, o.id)
        XCTAssertEqual(o.store.wakeCheckSessions[o.id]?.cycle, 1)
    }

    func testNewSessionClosesOldConfirmation() async throws {
        let o = try await checking(.repeating)
        try await stopBackup(o)
        o.store.wakeUpCheckConfirmationPresentation = WakeUpCheckConfirmationPresentation(id: o.id)
        await o.store.completeDisarmChallenge(for: o.id)
        try assertNextCheckWaits(o)
    }
}
