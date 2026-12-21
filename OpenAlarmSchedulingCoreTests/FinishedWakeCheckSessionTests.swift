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

    private func stopBackup(_ o: Occurrence) async throws {
        var sessions = persistence.loadWakeCheckSessions()
        sessions[o.id]?.checkAt = .now.addingTimeInterval(-90)
        sessions[o.id]?.deadlineAt = .now.addingTimeInterval(-1)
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

    private func afterPlainToggle(_ kind: AlarmKind) async throws -> AlarmStore {
        let o = try await checkWithDefaultsOff(kind)
        try await stopBackup(o)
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
        draft.time = Date.now.addingTimeInterval(Double(hours) * 3600)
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
        let store = try await afterPlainToggle(kind)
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

    func testPlainRepeating() async throws { try await checkLaterChanges(.repeating) }
    func testPlainWeekdays() async throws { try await checkLaterChanges(.repeating, changeDays: true) }
    func testPlainKept() async throws { try await checkLaterChanges(.kept) }

    func testPlainOffBeforeRefresh() async throws {
        let store = try await afterPlainToggle(.repeating)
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
        XCTAssertEqual(o.store.wakeCheckSessions[o.id]?.modifiedDuringSession, true)
        try await stopBackup(o)
        await o.store.completeDisarmChallenge(for: o.id)
        assertOutcome(.off, o.store, o.id)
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
        try await stopBackup(o)
        await o.store.completeDisarmChallenge(for: o.id)
        XCTAssertNil(o.store.wakeCheckSessions[o.id])
        XCTAssertNil(persistence.loadWakeCheckSessions()[o.id])
        XCTAssertEqual(Set(manager.requests.keys), bridges)
        await o.store.handleAppOpened()
        XCTAssertEqual(o.store.runtimePhases[o.id], .overrideActive(bridgeAlarmIDs: bridges))
    }

    func testSessionEndsBeforePrimaryRegistration() async throws {
        let o = try await checkWithDefaultsOff(.repeating)
        persistence.savePendingWakeUpCheckShowConfirmUIIDs([o.id])
        AlarmIntentLifecycle.saveGraceAppliedIDs([o.id], defaults: defaults)
        try await stopBackup(o)
        XCTAssertEqual(o.store.wakeUpCheckConfirmationPresentation?.id, o.id)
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
}
