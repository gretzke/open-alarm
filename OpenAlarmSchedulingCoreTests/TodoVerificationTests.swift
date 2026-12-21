import XCTest

@testable import OpenAlarmSchedulingCore

@MainActor
final class TodoVerificationTests: ActiveOccurrenceTestCase {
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

    // Advance the persisted session clock as in ringAndStop, then deliver
    // either a notification tap or the actual StopIntent pending ID and backstop.
    private func advance(_ o: Occurrence, remaining: TimeInterval) async throws {
        var sessions = persistence.loadWakeCheckSessions()
        var session = try XCTUnwrap(sessions[o.id])
        let timeout = session.deadlineAt.timeIntervalSince(session.checkAt)
        session.deadlineAt = Date.now.addingTimeInterval(remaining)
        session.checkAt = session.deadlineAt.addingTimeInterval(-timeout)
        sessions[o.id] = session
        persistence.saveWakeCheckSessions(sessions)
        if remaining > 0 {
            persistence.savePendingWakeUpCheckShowConfirmUIIDs([o.id])
            await o.store.handleAppOpened()
            XCTAssertEqual(o.store.wakeUpCheckConfirmationPresentation?.id, o.id)
        } else {
            try await ring(o, observed: false)
            try await stopForTasks(o)
        }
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

    @discardableResult
    private func editTime(_ store: AlarmStore, hours: Int, days: Set<AlarmWeekday>? = nil,
                          disposable: Bool = false) async throws -> UserAlarm {
        let alarm = try XCTUnwrap(store.alarms.first)
        var draft = AlarmDraft(alarm: alarm)
        draft.time = Date.now.addingTimeInterval(Double(hours) * 3600)
        if let days { draft.repeatDays = days }
        if disposable { draft.setDeleteAfterUse(true) }
        let scope = AlarmSaveScopePolicy.shouldPrompt(existing: alarm, draft: draft, defaults: store.defaultSharedSettings)
        try await store.updateAlarm(alarm, with: draft, clearNextOverride: scope)
        let updated = try XCTUnwrap(store.alarms.first)
        XCTAssertEqual(updated.hour, Calendar.autoupdatingCurrent.component(.hour, from: draft.time))
        XCTAssertEqual(Set(updated.repeatDays), draft.repeatDays)
        XCTAssertTrue(updated.isEnabled)
        return updated
    }

    private func checkSecondCycle(_ kind: AlarmKind, reenable: Bool = false, delete: Bool = false) async throws {
        let o = try await checking(kind)
        let expected: UserAlarm
        if reenable {
            try await o.store.setAlarmEnabled(XCTUnwrap(o.store.alarms.first), enabled: false)
            try await o.store.setAlarmEnabled(XCTUnwrap(o.store.alarms.first), enabled: true)
            expected = try XCTUnwrap(o.store.alarms.first)
        } else {
            expected = try await editTime(o.store, hours: 3, days: [], disposable: delete)
        }
        XCTAssertTrue(expected.isEnabled)
        XCTAssertFalse(expected.isRepeating)
        XCTAssertEqual(o.store.hasPendingEdit(o.id), !reenable)
        try await advance(o, remaining: -1)
        await o.store.completeDisarmChallenge(for: o.id)
        XCTAssertEqual(o.store.wakeCheckSessions[o.id]?.cycle, 2)
        XCTAssertEqual(o.store.hasPendingEdit(o.id), !reenable)
        try await advance(o, remaining: 120)
        await o.store.confirmWakeUpCheck(for: o.id)
        if reenable {
            assertOutcome(kind.outcome, o.store, o.id)
            return
        }
        let saved = persistence.loadUserAlarms().first
        XCTAssertEqual(saved?.isEnabled, true, saved == nil ? "One-time alarm deleted" : "One-time alarm switched off")
        checkPrimary(expected, "Cycle 2 confirmation")
    }

    func testKeptEdit() async throws { try await checkSecondCycle(.kept) }
    func testDisposableEdit() async throws { try await checkSecondCycle(.disposable) }
    func testKeptReenable() async throws { try await checkSecondCycle(.kept, reenable: true) }
    func testDisposableReenable() async throws { try await checkSecondCycle(.disposable, reenable: true) }
    func testConvertToKept() async throws { try await checkSecondCycle(.repeating) }
    func testConvertToDisposable() async throws { try await checkSecondCycle(.repeating, delete: true) }

    private func graceRace(_ kind: AlarmKind) async throws {
        let o = try await checking(kind)
        try await advance(o, remaining: 20)
        let held = expectation(description: "Grace schedule suspended")
        manager.holdID = o.id
        manager.onHold = { held.fulfill() }
        let grace = Task { await o.store.applyWakeUpCheckGracePeriodIfNeeded(for: o.id) }
        let result = await XCTWaiter.fulfillment(of: [held], timeout: 2)
        XCTAssertEqual(result, .completed)
        await o.store.confirmWakeUpCheck(for: o.id)
        XCTAssertNil(o.store.wakeCheckSessions[o.id])
        if kind == .repeating { checkPrimary(o.alarm, "Before release") }
        else { XCTAssertTrue(manager.requests.isEmpty) }
        manager.releaseSchedule()
        let deadline = await grace.value
        XCTAssertGreaterThan(try XCTUnwrap(deadline), .now)
        if kind == .repeating { checkPrimary(o.alarm, "After release") }
        else { XCTAssertTrue(manager.requests.isEmpty, "Grace backup survived confirmation") }
        await o.store.handleAppOpened()
        if kind == .repeating { checkPrimary(o.alarm, "After reopen") }
        else { XCTAssertTrue(manager.requests.isEmpty) }
    }

    func testGraceKept() async throws { try await graceRace(.kept) }
    func testGraceDisposable() async throws { try await graceRace(.disposable) }
    func testGraceRepeating() async throws { try await graceRace(.repeating) }

    func testSliderRetriesOnceUnlessSnoozeClaimedTheID() async throws {
        for claimed in [false, true] {
            let o = try await prepare(.repeating, age: 600)
            let start = manager.calls.count
            let snooze = AlertReference(expectedFireDate: .now.addingTimeInterval(60),
                                        ringtoneID: initialSettings.ringtoneID, parentAlarmID: o.id, isSnooze: true)
            manager.failNextSchedule = true
            manager.onScheduleFailure = { [references] id in
                if claimed { references.record(snooze, alarmKitID: id) }
            }
            await volumeStep(o.store)
            let attempt: [FinishAlarmManager.Call] = [.stop(o.id), .cancel(o.id), .schedule(o.id)]
            XCTAssertEqual(Array(manager.calls.dropFirst(start)), claimed ? attempt : attempt + attempt)
            if claimed {
                XCTAssertEqual(references.reference(alarmKitID: o.id), snooze)
            } else {
                assertRegistration(o, schedule: .runtimeSchedule(for: o.alarm), settings: o.store.defaultSharedSettings)
            }
        }
    }

    func testSliderFailure() async throws {
        let alarm = makeAlarm(.repeating)
        let store = try await makeStore([alarm])
        let initialCount = manager.calls.count
        await volumeStep(store)
        XCTAssertEqual(Array(manager.calls.dropFirst(initialCount)), [.stop(alarm.id), .cancel(alarm.id), .schedule(alarm.id)])
        checkPrimary(alarm, "Successful slider step")
        let before = manager.calls.count
        manager.failScheduleID = alarm.id
        await volumeStep(store)
        manager.failScheduleID = nil
        let calls = Array(manager.calls.dropFirst(before))
        XCTAssertTrue(calls.contains(.cancel(alarm.id)))
        XCTAssertEqual(calls.filter { $0 == .schedule(alarm.id) }.count, 2)
        XCTAssertEqual(store.alarms.first?.isEnabled, true)
        XCTAssertNil(manager.requests[alarm.id])
        XCTAssertNil(references.reference(alarmKitID: alarm.id))
        await store.handleAppOpened()
        checkPrimary(alarm, "Reopen")
        let relaunched = launchStore()
        await relaunched.handleAppOpened()
        XCTAssertEqual(relaunched.alarms.first?.isEnabled, true)
        checkPrimary(alarm, "Relaunch")
        await volumeStep(relaunched)
        checkPrimary(alarm, "Next slider step")
        guard case .primary(_, _, let settings, _, _) = manager.requests[alarm.id] else {
            return XCTFail("No replacement after next slider step")
        }
        XCTAssertEqual(settings.volume, relaunched.defaultSharedSettings.volume)
    }

    func testGlobalDisable() async throws {
        let o = try await checking(.repeating)
        try await advance(o, remaining: -1)
        let before = manager.calls
        try await changeSettings(o, .disable)
        XCTAssertEqual(o.store.disarmPresentation?.id, o.id)
        XCTAssertEqual(manager.calls, before)
        XCTAssertNotNil(o.store.wakeCheckSessions[o.id])
        assertRegistration(o, schedule: .runtimeSchedule(for: o.alarm), settings: initialSettings)
        await o.store.completeDisarmChallenge(for: o.id)
        checkPrimary(o.alarm, "Tasks finished")
    }

    func testNapExtension() async throws {
        let o = try await prepare(.nap)
        try await ring(o)
        try await stopForTasks(o)
        let target = try XCTUnwrap(o.alarm.fixedTriggerDate).addingTimeInterval(300)
        let url = try XCTUnwrap(URL(string: "openalarm://nap/extend?minutes=5&id=\(o.id)"))
        await o.store.handleAppOpened()
        await o.store.handleOpenURL(url)
        assertRegistration(o, schedule: .fixed(target), settings: o.store.defaultSharedSettings)
        await o.store.completeDisarmChallenge(for: o.id)
        await o.store.handleAppOpened()
        assertRegistration(o, schedule: .fixed(target), settings: o.store.defaultSharedSettings)
        XCTAssertEqual(Set(manager.requests.keys), [o.id])
    }
}
