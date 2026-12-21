import XCTest

@testable import OpenAlarmSchedulingCore

@MainActor
final class RunningAlarmEditTests: ActiveOccurrenceTestCase {
    private enum Stage { case ring, snooze, tasks, check }

    private func exercise(_ stage: Stage, toggle: Bool) async throws {
        for kind in [AlarmKind.kept, .disposable, .repeating] {
            let o = try await prepare(kind)
            let store = o.store
            try await ring(o, observed: false)
            let snoozeDate = stage == .snooze ? try await snooze(o, observed: false) : nil
            if stage == .tasks || stage == .check { try await stopForTasks(o) }
            if stage == .check { await store.completeDisarmChallenge(for: o.id) }
            let session = store.wakeCheckSessions[o.id]
            let slot = BackstopSlotStore.backstopID(forParent: o.id, defaults: defaults)
            let current = try XCTUnwrap(store.alarms.first)
            let before = manager.calls
            if toggle {
                try await store.setAlarmEnabled(current, enabled: false, skipNext: false)
                XCTAssertFalse(try XCTUnwrap(store.alarms.first).isEnabled)
                if stage == .tasks { XCTAssertNil(manager.requests[o.id]) }
                else { XCTAssertEqual(manager.calls, before) }
                let afterOff = manager.calls
                try await store.setAlarmEnabled(XCTUnwrap(store.alarms.first), enabled: true)
                if stage == .tasks && current.isRepeating {
                    assertRegistration(o, schedule: .runtimeSchedule(for: current), settings: initialSettings)
                } else {
                    XCTAssertEqual(manager.calls, afterOff, "\(kind)")
                }
            } else {
                var draft = AlarmDraft(alarm: current)
                draft.time = current.isRepeating ? weeklyEditTime() : Date.now.addingTimeInterval(7200)
                try await store.updateAlarm(current, with: draft)
                XCTAssertEqual(manager.calls, before, "\(kind)")
                XCTAssertEqual(store.alarms.first?.hour, Calendar.current.component(.hour, from: draft.time))
                XCTAssertEqual(store.alarms.first?.minute, Calendar.current.component(.minute, from: draft.time))
                if stage == .ring { XCTAssertTrue(manager.alerting.contains(o.id)) }
                if let snoozeDate {
                    XCTAssertEqual(persistence.loadUserAlarms().first?.snoozeCount, 1)
                    assertRegistration(o, schedule: .fixed(snoozeDate), settings: initialSettings)
                }
            }
            let saved = try XCTUnwrap(persistence.loadUserAlarms().first)
            XCTAssertTrue(saved.isEnabled)
            XCTAssertEqual(saved.deleteAfterUse, o.alarm.deleteAfterUse)
            XCTAssertEqual(saved.recurrence, o.alarm.recurrence)
            XCTAssertEqual(slot, BackstopSlotStore.backstopID(forParent: o.id, defaults: defaults))
            if stage == .check {
                XCTAssertEqual(manager.calls, before)
                guard case .wakeCheckBackup(_, let deadline, _, _) = manager.requests[o.id] else {
                    return XCTFail("Missing backup for \(kind)")
                }
                XCTAssertEqual(deadline, session?.deadlineAt)
                await store.confirmWakeUpCheck(for: o.id)
            } else {
                if stage == .snooze { try await ring(o, observed: false) }
                if stage != .tasks { try await stopForTasks(o) }
                XCTAssertEqual(store.disarmPresentation?.id, o.id)
                var settings = initialSettings
                settings.wakeUpCheckEnabled = false
                store.updateDefaultSharedSettings(settings)
                await store.settingsRescheduleTask?.value
                await store.completeDisarmChallenge(for: o.id)
            }
            await store.handleAppOpened()
            if toggle && !saved.isRepeating {
                assertOutcome(kind.outcome, store, o.id)
                continue
            }
            XCTAssertEqual(Set(manager.requests.keys), [o.id], "\(kind)")
            assertRegistration(o, schedule: .runtimeSchedule(for: saved), settings: store.defaultSharedSettings)
            assertOutcome(.rearmed, store, o.id)
            XCTAssertEqual(store.alarms.first?.snoozeCount, 0)
            XCTAssertEqual(store.alarms.first?.lifecycleState, .scheduled)
        }
    }

    func testEditRing() async throws { try await exercise(.ring, toggle: false) }
    func testEditSnooze() async throws { try await exercise(.snooze, toggle: false) }
    func testEditTasks() async throws { try await exercise(.tasks, toggle: false) }
    func testEditCheck() async throws { try await exercise(.check, toggle: false) }
    func testToggleRing() async throws { try await exercise(.ring, toggle: true) }
    func testToggleSnooze() async throws { try await exercise(.snooze, toggle: true) }
    func testToggleTasks() async throws { try await exercise(.tasks, toggle: true) }
    func testToggleCheck() async throws { try await exercise(.check, toggle: true) }

    func testModifyNextDuringRingOrSnooze() async throws {
        for kind in [AlarmKind.repeating, .modified] {
            for snoozed in [false, true] {
                let o = try await prepare(kind)
                try await ring(o, observed: false)
                let date = snoozed ? try await snooze(o, observed: false) : o.alarm.nextTriggerOverrideDate
                var draft = AlarmDraft(alarm: o.alarm)
                draft.time = Date.now.addingTimeInterval(7200)
                let before = manager.calls.count
                try await o.store.updateNextAlarmOccurrence(o.alarm, with: draft)
                let calls = manager.calls.dropFirst(before)
                XCTAssertFalse(calls.contains(.stop(o.id)) || calls.contains(.cancel(o.id)) || calls.contains(.schedule(o.id)))
                XCTAssertEqual(manager.alerting.contains(o.id), !snoozed)
                XCTAssertEqual(persistence.loadUserAlarms().first?.snoozeCount, snoozed ? 1 : 0)
                assertRegistration(o, schedule: date.map(AlarmSchedule.fixed) ?? .runtimeSchedule(for: o.alarm),
                                   settings: initialSettings)
                let bridges = try XCTUnwrap(o.store.alarms.first?.activeOverride).bridgeAlarmIDs
                XCTAssertFalse(bridges.contains(o.alarm.id))
                XCTAssertEqual(Set(bridges), Set(manager.requests.keys).subtracting([o.alarm.id]))
                let next = try XCTUnwrap(o.store.alarms.first?.nextTriggerOverrideDate)
                XCTAssertEqual(Calendar.current.component(.hour, from: next), Calendar.current.component(.hour, from: draft.time))
                XCTAssertEqual(Calendar.current.component(.minute, from: next), Calendar.current.component(.minute, from: draft.time))
                XCTAssertEqual(Set(manager.requests.keys).subtracting([o.id]).count, SchedulingConstants.bridgeWindowSize)
            }
        }
    }

    func testBridgeDuringCheck() async throws {
        for snoozed in [false, true] {
            let o = try await prepare(.repeating)
            try await startCheck(o.store, o.id)
            var draft = AlarmDraft(alarm: o.alarm)
            draft.time = Date.now.addingTimeInterval(120)
            try await o.store.updateNextAlarmOccurrence(o.alarm, with: draft)
            let bridge = Occurrence(kind: .modified, alarm: try XCTUnwrap(o.store.alarms.first), store: o.store)
            try await ring(bridge, observed: false)
            let date = snoozed ? try await snooze(bridge, observed: false) : try XCTUnwrap(bridge.alarm.nextTriggerOverrideDate)
            try await checkPreserved(bridge, schedule: .fixed(date), alerting: !snoozed)
            guard case .wakeCheckBackup = manager.requests[o.id] else { return XCTFail("Missing backup") }
        }
    }

    func testPhoneOffAcrossDeadline() async throws {
        let o = try await prepare(.repeating)
        try await startCheck(o.store, o.id)
        var sessions = persistence.loadWakeCheckSessions()
        sessions[o.id]?.checkAt = .now.addingTimeInterval(-2400)
        sessions[o.id]?.deadlineAt = .now.addingTimeInterval(-1800)
        persistence.saveWakeCheckSessions(sessions)
        try manager.cancel(id: o.id)
        let reopened = launchStore()
        await reopened.handleAppOpened()
        assertRegistration(o, schedule: .runtimeSchedule(for: o.alarm), settings: initialSettings)
        XCTAssertNil(reopened.wakeCheckSessions[o.id])
        persistence.savePendingWakeUpCheckShowConfirmUIIDs([o.id])
        await reopened.handleAppOpened()
        XCTAssertNil(reopened.wakeUpCheckConfirmationPresentation)
        try await reopened.setAlarmEnabled(o.alarm, enabled: false, skipNext: false)
        await reopened.handleAppOpened()
        XCTAssertTrue(manager.requests.isEmpty)
    }

    func testSettingsNearNextRingAfterFailedSnooze() async throws {
        let yesterday = try XCTUnwrap(Calendar.current.date(byAdding: .day, value: -1,
                                                            to: Date.now.addingTimeInterval(1800)))
        let o = try await prepare(.repeating, age: -yesterday.timeIntervalSinceNow)
        try await ring(o)
        manager.failScheduleID = o.id
        manager.onScheduleFailure = { [manager] _ in manager.failScheduleID = nil }
        do {
            try await snooze(o)
            XCTFail("Expected failure")
        } catch { XCTAssertEqual((error as NSError).code, 43) }
        manager.onScheduleFailure = nil
        await o.store.handleAppOpened()
        XCTAssertEqual(o.store.disarmPresentation?.id, o.id)
        try await changeSettings(o)
        assertRegistration(o, schedule: .runtimeSchedule(for: o.alarm), settings: initialSettings)
        await o.store.completeDisarmChallenge(for: o.id)
        await o.store.confirmWakeUpCheck(for: o.id)
        assertRegistration(o, schedule: .runtimeSchedule(for: o.alarm), settings: effectiveDefaults(o))
        var settings = effectiveDefaults(o)
        settings.snoozeEnabled = false
        o.store.updateDefaultSharedSettings(settings)
        await o.store.settingsRescheduleTask?.value
        assertRegistration(o, schedule: .runtimeSchedule(for: o.alarm), settings: settings)
    }

    func testEditScheduledAlarmOnReadFailure() async throws {
        let o = try await prepare(.kept, age: -3600)
        var draft = AlarmDraft(alarm: o.alarm)
        draft.time = Date.now.addingTimeInterval(7200)
        manager.failRead = true
        try await o.store.updateAlarm(o.alarm, with: draft)
        manager.failRead = false
        await o.store.handleAppOpened()
        let edited = try XCTUnwrap(persistence.loadUserAlarms().first)
        assertRegistration(o, schedule: .runtimeSchedule(for: edited), settings: initialSettings)
    }
}

extension RunningAlarmEditTests {
    func testReadFailureDuringEnableModifyAndSkip() async throws {
        let o = try await prepare(.repeating, age: -3600)
        let store = o.store
        manager.failRead = true
        try await store.setAlarmEnabled(o.alarm, enabled: false, skipNext: false)
        try await store.setAlarmEnabled(XCTUnwrap(store.alarms.first), enabled: true)
        assertRegistration(o, schedule: .runtimeSchedule(for: o.alarm), settings: initialSettings)

        var draft = AlarmDraft(alarm: o.alarm)
        draft.time = .now.addingTimeInterval(7200)
        try await store.updateNextAlarmOccurrence(o.alarm, with: draft)
        let modified = try XCTUnwrap(store.alarms.first)
        XCTAssertEqual(Set(manager.requests.keys), Set(try XCTUnwrap(modified.activeOverride).bridgeAlarmIDs))
        try await store.setAlarmEnabled(modified, enabled: false, skipNext: true)
        let skipped = try XCTUnwrap(store.alarms.first)
        XCTAssertTrue(skipped.isSkippingNext)
        XCTAssertEqual(Set(manager.requests.keys), Set(try XCTUnwrap(skipped.activeOverride).bridgeAlarmIDs))
        try await store.setAlarmEnabled(skipped, enabled: true)
        XCTAssertEqual(Set(manager.requests.keys), [o.id])
        assertRegistration(o, schedule: .runtimeSchedule(for: o.alarm), settings: initialSettings)
    }

    func testReadFailureDuringSnoozeEdit() async throws {
        let o = try await prepare(.kept)
        try await ring(o, observed: false)
        let date = try await snooze(o, observed: false)
        manager.failRead = true
        let calls = manager.calls
        try await o.store.updateAlarm(o.alarm, with: AlarmDraft(alarm: o.alarm))
        XCTAssertEqual(manager.calls, calls)
        assertRegistration(o, schedule: .fixed(date), settings: initialSettings)
        XCTAssertEqual(persistence.loadUserAlarms().first?.snoozeCount, 1)
    }
}

extension RunningAlarmEditTests {
    private func exerciseSkip(_ stage: Stage) async throws {
        for kind in [AlarmKind.repeating, .modified] {
            for undo in [false, true] {
                let o = try await prepare(kind, age: 180)
                let store = o.store
                let parent = o.alarm.id
                try await ring(o, observed: false)
                let snooze = stage == .snooze ? try await snooze(o, observed: false) : nil
                if stage == .tasks || stage == .check { try await stopForTasks(o) }
                if stage == .check { await store.completeDisarmChallenge(for: parent) }
                let session = store.wakeCheckSessions[parent]
                let slot = BackstopSlotStore.backstopID(forParent: parent, defaults: defaults)
                let before = manager.calls.count
                try await store.setAlarmEnabled(o.alarm, enabled: false, skipNext: true)
                let skipped = try XCTUnwrap(persistence.loadUserAlarms().first)
                XCTAssertTrue(skipped.isSkippingNext)
                let plan = try XCTUnwrap(skipped.activeOverride)
                let calendar = Calendar.autoupdatingCurrent
                let next = try XCTUnwrap(calendar.nextDate(after: .now, matching: DateComponents(
                    hour: o.alarm.hour, minute: o.alarm.minute, second: 0), matchingPolicy: .nextTime))
                XCTAssertEqual(plan.restoreAnchorDate, next)
                let future = plan.bridgeAlarmIDs.filter { $0 != o.id }
                XCTAssertEqual(future.count, SchedulingConstants.bridgeWindowSize)
                for (offset, id) in future.enumerated() {
                    let date = try XCTUnwrap(calendar.date(byAdding: .day, value: offset + 1, to: next))
                    assertRegistration(o, schedule: .fixed(date), settings: initialSettings, id: id)
                }
                let dates = try bridgeDates(Set(future))
                if undo {
                    try await store.setAlarmEnabled(skipped, enabled: true)
                    XCTAssertFalse(try XCTUnwrap(store.alarms.first).isSkippingNext)
                    for id in future { XCTAssertNil(manager.requests[id]) }
                }
                let active = stage == .check ? parent : o.id
                let calls = manager.calls.dropFirst(before)
                let changes = calls.filter { $0 == .stop(active) || $0 == .cancel(active) || $0 == .schedule(active) }
                if stage == .tasks && kind == .repeating {
                    XCTAssertEqual(changes, [.stop(parent), .cancel(parent)])
                    XCTAssertNil(manager.requests[parent])
                } else {
                    XCTAssertTrue(changes.isEmpty)
                }
                XCTAssertEqual(store.wakeCheckSessions[parent], session)
                XCTAssertEqual(BackstopSlotStore.backstopID(forParent: parent, defaults: defaults), slot)
                if let snooze {
                    assertRegistration(o, schedule: .fixed(snooze), settings: initialSettings)
                    XCTAssertEqual(persistence.loadUserAlarms().first?.snoozeCount, 1)
                    try await ring(o, observed: false)
                }
                if stage == .ring || stage == .snooze {
                    guard manager.alerting.contains(o.id) else {
                        XCTFail("Skip interrupted the current ring")
                        continue
                    }
                    try await stopForTasks(o)
                }
                if stage != .check {
                    XCTAssertEqual(store.disarmPresentation?.id, parent)
                    await store.completeDisarmChallenge(for: parent)
                }
                guard case .wakeCheckBackup = manager.requests[parent] else {
                    XCTFail("Skip lost the check")
                    continue
                }
                await store.confirmWakeUpCheck(for: parent)
                if undo {
                    XCTAssertEqual(Set(manager.requests.keys), [parent])
                    assertRegistration(o, schedule: .runtimeSchedule(for: o.alarm), settings: initialSettings, id: parent)
                } else {
                    try assertKeptDailyBridges(store, keeping: Set(future), dates: dates)
                    XCTAssertTrue(try XCTUnwrap(store.alarms.first).isSkippingNext)
                }
            }
        }
    }

    func testSkipAndUndoDuringRing() async throws { try await exerciseSkip(.ring) }
    func testSkipAndUndoDuringSnooze() async throws { try await exerciseSkip(.snooze) }
    func testSkipAndUndoDuringTasks() async throws { try await exerciseSkip(.tasks) }
    func testSkipAndUndoDuringCheck() async throws { try await exerciseSkip(.check) }
}

extension RunningAlarmEditTests {
    func testRelaunchWithoutPendingDisarmAllowsLaterEdit() async throws {
        for kind in [AlarmKind.kept, .repeating] {
            let o = try await prepare(kind)
            try await ring(o)
            try await stopForTasks(o)
            XCTAssertEqual(persistence.loadUserAlarms().first?.lifecycleState, .awaitingDisarmChallenge)
            // Completion removed the pending ID just before the process died.
            persistence.savePendingDisarmAlarmIDs([])
            let reopened = launchStore()
            await reopened.handleAppOpened()
            XCTAssertNil(reopened.disarmPresentation)
            XCTAssertNotEqual(persistence.loadUserAlarms().first?.lifecycleState, .awaitingDisarmChallenge)
            let current = try XCTUnwrap(reopened.alarms.first)
            var draft = AlarmDraft(alarm: current)
            draft.time = current.isRepeating ? weeklyEditTime() : .now.addingTimeInterval(7200)
            try await reopened.updateAlarm(current, with: draft)
            let edited = try XCTUnwrap(persistence.loadUserAlarms().first)
            XCTAssertEqual(edited.lifecycleState, .scheduled)
            assertRegistration(o, schedule: .runtimeSchedule(for: edited), settings: initialSettings)
        }
    }

    func testRelaunchWithPendingBridgeStillRequiresTasks() async throws {
        let o = try await prepare(.modified)
        try await ring(o)
        try await stopForTasks(o)
        let reopened = launchStore()
        await reopened.handleAppOpened()
        XCTAssertEqual(reopened.disarmPresentation?.id, o.alarm.id)
        XCTAssertEqual(reopened.runtimePhases[o.alarm.id], .awaitingDisarmChallenge(alarmKitID: o.id))
        XCTAssertEqual(persistence.loadPendingDisarmAlarmIDs(), [o.id])
    }
}
