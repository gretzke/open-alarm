import XCTest

@testable import OpenAlarmSchedulingCore

extension StopWithoutAppTests {
    func testRepairAfterEditToOneTimeOrCustomSettings() async throws {
        for once in [false, true] {
            let o = try await readyToStop()
            manager.beforeWrite = { [unowned self] id in
                manager.beforeWrite = nil
                let store = await openChallenge(id)
                let alarm = try XCTUnwrap(store.alarms.first)
                var draft = AlarmDraft(alarm: alarm)
                if once { draft.repeatDays = [] }
                draft.useDefaultSharedSettings = false
                draft.customSharedSettings.snoozeDurationMinutes = 11
                try await store.updateAlarm(alarm, with: draft)
            }
            try await performStopIntent(o.id)
            guard case .primary(let alarm, let schedule, _, _, _) = manager.requests[o.id] else {
                return XCTFail("Missing edited alarm")
            }
            XCTAssertEqual(alarm.isRepeating, !once)
            XCTAssertEqual(schedule, .runtimeSchedule(for: alarm))
            XCTAssertEqual(alarm.customSharedSettings.snoozeDurationMinutes, 11)
        }
    }

    func testRepairRetriesBackupAndRespectsDeletionDuringRepair() async throws {
        for delete in [false, true] {
            check = !delete
            let o = try await readyToStop()
            manager.beforeWrite = { [unowned self] id in
                guard id == o.id else { return }
                manager.beforeWrite = nil
                let store = await openChallenge(id)
                await store.completeDisarmChallenge(for: id)
                if delete {
                    manager.beforeWrite = { [unowned self] _ in
                        manager.beforeWrite = nil
                        store.deleteAlarm(try XCTUnwrap(store.alarms.first))
                    }
                } else {
                    manager.failScheduleID = id
                    manager.onScheduleFailure = { [unowned self] _ in manager.failScheduleID = nil }
                }
            }
            try await performStopIntent(o.id)
            if delete {
                XCTAssertTrue(persistence.loadUserAlarms().isEmpty)
                XCTAssertTrue(manager.requests.isEmpty)
                XCTAssertNil(LastRingtoneStore.lastRingtoneID(forAlarm: o.id, defaults: defaults))
                XCTAssertNil(references.reference(alarmKitID: o.id))
            } else {
                try assertBackup(o.id)
            }
        }
    }

    func testRepairRetriesAfterFailedWriteAndFailedRead() async throws {
        for withCheck in [false, true] {
            check = withCheck
            let o = try await readyToStop()
            manager.beforeWrite = { [unowned self] id in
                guard id == o.id else { return }
                manager.beforeWrite = nil
                let store = await openChallenge(id)
                await store.completeDisarmChallenge(for: id)
                manager.failScheduleID = id
                manager.onScheduleFailure = { [unowned self] _ in
                    manager.failScheduleID = nil
                    manager.failRead = true
                }
            }
            try await performStopIntent(o.id)
            XCTAssertNil(manager.failScheduleID)
            XCTAssertTrue(manager.failRead)
            manager.failRead = false
            if withCheck { try assertBackup(o.id) } else { assertWeekly(o.alarm, "failed write and read") }
        }
    }

    func testRepairRetiresExhaustedOverrideFromOlderSave() async throws {
        let o = try await readyToStop(lastBridge: true)
        let stale = persistence.loadUserAlarms()
        manager.beforeWrite = { [unowned self] _ in
            manager.beforeWrite = nil
            persistence.saveUserAlarms(stale)
        }
        try await performStopIntent(o.id)
        XCTAssertNil(persistence.loadUserAlarms().first?.activeOverride)
        assertWeekly(o.alarm, "older override")
    }

    func testReadFailureAndFirstWriteFailureStillRetry() async throws {
        for bridge in [false, true] {
            let o = try await readyToStop(lastBridge: bridge)
            manager.failRead = true
            manager.failScheduleID = o.alarm.id
            manager.onScheduleFailure = { [unowned self] _ in manager.failScheduleID = nil }
            let start = manager.calls.count
            try await performStopIntent(o.id)
            XCTAssertEqual(manager.calls.dropFirst(start).filter { $0 == .schedule(o.alarm.id) }.count, 2)
            assertWeekly(o.alarm, "read and write failure")
        }
    }

    func testNextSnoozeClearsExpiredCheckAndBackstopOnlyWithPendingStop() async throws {
        for pending in [false, true] {
            let o = try await ringingBackup()
            if pending {
                try await performStopIntent(o.id)
                try await ring(o, observed: false)
            }
            let other = UUID()
            AlarmIntentLifecycle.saveGraceAppliedIDs([o.id, other], defaults: defaults)
            persistence.savePendingWakeUpCheckShowConfirmUIIDs([o.id, other])
            let date = try await snooze(o, observed: false)
            let expected: Set<UUID> = pending ? [other] : [o.id, other]
            XCTAssertEqual(AlarmIntentLifecycle.loadGraceAppliedIDs(defaults: defaults), expected)
            XCTAssertEqual(persistence.loadPendingWakeUpCheckShowConfirmUIIDs(), expected)
            XCTAssertEqual(persistence.loadWakeCheckSessions()[o.id] == nil, pending)
            XCTAssertNil(BackstopSlotStore.backstopID(forParent: o.id, defaults: defaults))
            XCTAssertEqual(Set(manager.requests.keys), [o.id])
            assertRegistration(o, schedule: .fixed(date), settings: initialSettings)
        }
    }

    func testFailedSnoozeUsesDisarmOnlyForRepeatingAlarms() async throws {
        tasks = true
        for kind in [AlarmKind.kept, .nap, .repeating, .modified] {
            let o = try await prepare(kind, age: 120)
            try await ring(o, observed: false)
            manager.failScheduleID = o.id
            manager.onScheduleFailure = { [unowned self] _ in manager.failScheduleID = nil }
            do {
                try await snooze(o, observed: false)
                XCTFail("Expected snooze failure")
            } catch {
                XCTAssertEqual((error as NSError).code, 43)
            }
            guard o.alarm.isRepeating else {
                XCTAssertTrue(manager.requests.isEmpty)
                XCTAssertTrue(persistence.loadPendingDisarmAlarmIDs().isEmpty)
                continue
            }
            XCTAssertEqual(persistence.loadPendingDisarmAlarmIDs(), [o.id])
            let slot = try backstop(for: o.alarm.id)
            if let override = o.alarm.activeOverride {
                XCTAssertEqual(Set(manager.requests.keys), Set(override.bridgeAlarmIDs.dropFirst()).union([slot]))
            } else {
                assertWeekly(o.alarm, "failed snooze", backstop: slot)
            }
        }
    }

    func testCompletionWhileLastBridgeBackstopIsSuspended() async throws {
        tasks = true
        let o = try await readyToStop(lastBridge: true)
        manager.beforeWrite = { [unowned self] _ in
            manager.beforeWrite = nil
            let store = await openChallenge(o.alarm.id)
            await store.completeDisarmChallenge(for: o.alarm.id)
        }
        try await performStopIntent(o.id)
        XCTAssertTrue(persistence.loadPendingDisarmAlarmIDs().isEmpty)
        XCTAssertNil(persistence.loadUserAlarms().first?.activeOverride)
        assertWeekly(o.alarm, "completion during backstop")
    }

    func testConfirmDuringBackupTasksKeepsRegularRing() async throws {
        let o = try await ringingBackup()
        try await performStopIntent(o.id)
        let store = await openChallenge(o.id)
        await store.confirmWakeUpCheck(for: o.id)
        XCTAssertTrue(store.wakeCheckSessions.isEmpty)
        XCTAssertEqual(store.disarmPresentation?.id, o.id)
        assertWeekly(o.alarm, "tasks still open", backstop: try backstop(for: o.id))
    }

    func testMovedBridgeReferenceAndOpenChallengeWithStrictIDs() async throws {
        tasks = true
        check = true
        shuffle = true
        manager.rejectDuplicateID = true
        let o = try await readyToStop(lastBridge: true)
        let id = o.alarm.id
        let tone = try XCTUnwrap(initialSettings.ringtoneIDs.first { $0 != initialSettings.ringtoneID })
        let reference = AlertReference(expectedFireDate: .now.addingTimeInterval(-15), ringtoneID: tone, parentAlarmID: id)
        references.record(reference, alarmKitID: o.id)
        manager.beforeWrite = { [unowned self] _ in
            manager.beforeWrite = nil
            let store = await openChallenge(id)
            XCTAssertEqual(store.disarmPresentation?.ringtone.id, tone)
        }
        try await performStopIntent(o.id)
        XCTAssertEqual(references.reference(alarmKitID: id), reference)
        XCTAssertEqual(persistence.loadPendingDisarmAlarmIDs(), [id])
        assertRegistration(o, schedule: .runtimeSchedule(for: o.alarm), settings: initialSettings, id: id, tone: tone)
        let store = try XCTUnwrap(activeStore)
        await store.completeDisarmChallenge(for: id)
        try assertBackup(id)
        XCTAssertNil(persistence.loadUserAlarms().first?.activeOverride)
        await store.confirmWakeUpCheck(for: id)
        assertWeekly(o.alarm, "strict bridge check")
    }
}

extension StopWithoutAppTests {
    func testLateWriteWithoutStoreCancelsOnlyDeletedOrDisabledAlarms() async throws {
        for action in ["delete", "disable", "complete"] {
            let o = try await readyToStop()
            AlarmIntentLifecycle.repairAfterStop = nil
            manager.beforeWrite = { [unowned self] _ in
                manager.beforeWrite = nil
                var alarm = o.alarm
                alarm.isEnabled = action != "disable"
                persistence.saveUserAlarms(action == "delete" ? [] : [alarm])
                persistence.savePendingDisarmAlarmIDs([])
            }
            try await performStopIntent(o.id)
            if action == "complete" { assertWeekly(o.alarm, "completed") }
            else { XCTAssertTrue(manager.requests.isEmpty) }
        }
    }

    func testSnoozeFailureOnLastBridgeRestoresParent() async throws {
        let o = try await readyToStop(lastBridge: true)
        manager.failScheduleID = o.id
        do {
            try await snooze(o, observed: false)
            XCTFail("Expected snooze failure")
        } catch {
            XCTAssertEqual((error as NSError).code, 43)
        }
        XCTAssertEqual(persistence.loadPendingDisarmAlarmIDs(), [o.alarm.id])
        assertWeekly(o.alarm, "failed final bridge snooze")
    }
}

extension StopWithoutAppTests {
    private enum DuringWrite: CaseIterable {
        case complete, check, checkWhileOff, off, delete, skip, modify
    }

    func testChangesDuringStopAndRepair() async throws {
        tasks = true
        for strict in [false, true] {
            manager.rejectDuplicateID = strict
            for repair in [false, true] {
                for action in DuringWrite.allCases {
                    check = action == .check || action == .checkWhileOff
                    let o = try await readyToStop()
                    let id = o.id
                    let store = o.store
                    let label = "\(action) repair=\(repair) strict=\(strict)"
                    var first = true
                    var afterCompletion: Int?
                    manager.beforeWrite = { [unowned self] written in
                        guard written == id else { return }
                        if first && repair {
                            first = false
                            // A new name requires a fresh configuration without a competing write.
                            var edited = try XCTUnwrap(persistence.loadUserAlarms().first)
                            edited.name = "Changed"
                            persistence.saveUserAlarms([edited])
                            return
                        }
                        manager.beforeWrite = nil
                        visible = true
                        await store.handleAppOpened()
                        XCTAssertEqual(store.disarmPresentation?.id, id, label)
                        let alarm = try XCTUnwrap(store.alarms.first)
                        switch action {
                        case .complete, .check, .checkWhileOff:
                            await store.completeDisarmChallenge(for: id)
                            if action == .checkWhileOff {
                                try await store.setAlarmEnabled(alarm, enabled: false)
                                manager.failRead = strict
                            }
                            afterCompletion = manager.calls.count
                        case .off, .skip:
                            try await store.setAlarmEnabled(alarm, enabled: false, skipNext: action == .skip)
                        case .delete:
                            store.deleteAlarm(alarm)
                        case .modify:
                            var draft = AlarmDraft(alarm: alarm)
                            draft.time = .now.addingTimeInterval(7200)
                            try await store.updateNextAlarmOccurrence(alarm, with: draft)
                        }
                    }
                    try await performStopIntent(id)
                    XCTAssertNil(manager.beforeWrite, label)
                    if strict, let start = afterCompletion {
                        XCTAssertFalse(manager.calls.dropFirst(start).contains(.cancel(id)), label)
                        XCTAssertFalse(manager.calls.dropFirst(start).contains(.schedule(id)), label)
                    }
                    switch action {
                    case .complete:
                        assertWeekly(o.alarm, label)
                    case .check, .checkWhileOff:
                        try assertBackup(id)
                    case .off, .delete:
                        XCTAssertNil(manager.requests[id], label)
                    case .skip, .modify:
                        let plan = try XCTUnwrap(store.alarms.first?.activeOverride, label)
                        XCTAssertEqual(plan.kind, action == .skip ? .skipNext : .modifyNext, label)
                        XCTAssertEqual(Set(manager.requests.keys), Set(plan.bridgeAlarmIDs).union([try backstop(for: id)]), label)
                    }
                }
            }
        }
    }

    func testVisibleChallengePreservesToneDuringOpenRepair() async throws {
        tasks = true
        shuffle = true
        let o = try await readyToStop()
        let tone = try XCTUnwrap(references.reference(alarmKitID: o.id)?.ringtoneID)
        LastRingtoneStore.set(tone, forAlarm: o.id, defaults: defaults)
        manager.beforeWrite = { [unowned self] id in
            guard id == o.id else { return }
            manager.beforeWrite = nil
            let store = await openChallenge(id)
            XCTAssertEqual(store.disarmPresentation?.ringtone.id, tone)
        }
        let start = manager.calls.count
        try await performStopIntent(o.id)
        // Open sees the empty ID before Stop's write lands. Both writes target the same weekly slot.
        XCTAssertEqual(manager.calls.dropFirst(start).filter { $0 == .schedule(o.id) }.count, 2)
        assertWeekly(o.alarm, "concurrent open", backstop: try backstop(for: o.id))
        assertRegistration(o, schedule: .runtimeSchedule(for: o.alarm), settings: initialSettings, tone: tone)
        let calls = manager.calls
        await activeStore?.handleAppOpened()
        XCTAssertEqual(manager.calls, calls)
    }

    func testOlderOverrideSavePreservesOpenChallengePhase() async throws {
        tasks = true
        check = true
        let o = try await readyToStop(lastBridge: true)
        let parent = o.alarm.id
        var stale: [UserAlarm] = []
        manager.beforeWrite = { [unowned self] written in
            if written != parent {
                _ = await openChallenge(parent)
                stale = persistence.loadUserAlarms()
            } else {
                manager.beforeWrite = nil
                persistence.saveUserAlarms(stale)
            }
        }
        try await performStopIntent(o.id)
        let store = try XCTUnwrap(activeStore)
        XCTAssertEqual(store.runtimePhases[parent], .awaitingDisarmChallenge(alarmKitID: o.id))
        XCTAssertEqual(store.alarms.first?.lifecycleState, .awaitingDisarmChallenge)
        XCTAssertNil(store.alarms.first?.activeOverride)
        await store.completeDisarmChallenge(for: parent)
        try assertBackup(parent)
    }

    func testFailedBridgeSnoozeKeepsOriginalReferenceAndTone() async throws {
        tasks = true
        shuffle = true
        let o = try await prepare(.modified)
        let tone = try XCTUnwrap(initialSettings.ringtoneIDs.first { $0 != initialSettings.ringtoneID })
        let fired = AlertReference(expectedFireDate: .now.addingTimeInterval(-15), ringtoneID: tone, parentAlarmID: o.alarm.id)
        references.record(fired, alarmKitID: o.id)
        try await ring(o, observed: false)
        manager.failScheduleID = o.id
        do {
            try await snooze(o, observed: false)
            XCTFail("Expected failure")
        } catch { XCTAssertEqual((error as NSError).code, 43) }
        XCTAssertEqual(references.reference(alarmKitID: o.id), fired)
        let store = await openChallenge(o.alarm.id)
        XCTAssertEqual(store.disarmPresentation?.ringtone.id, tone)
        let slot = try backstop(for: o.alarm.id)
        guard case .forceClose(_, _, _, let actual) = manager.requests[slot] else { return XCTFail() }
        XCTAssertEqual(actual, tone)
    }

    func testConfirmWithOpenTasksAndFailedReadKeepsWeekly() async throws {
        let o = try await ringingBackup()
        try await performStopIntent(o.id)
        let store = await openChallenge(o.id)
        manager.failRead = true
        await store.confirmWakeUpCheck(for: o.id)
        XCTAssertTrue(store.wakeCheckSessions.isEmpty)
        assertWeekly(o.alarm, "failed read", backstop: try backstop(for: o.id))
    }

    func testConfirmAfterLastBridgeCompletionDuringBackstop() async throws {
        tasks = true
        check = true
        let o = try await readyToStop(lastBridge: true)
        let parent = o.alarm.id
        manager.beforeWrite = { [unowned self] _ in
            manager.beforeWrite = nil
            let store = await openChallenge(parent)
            await store.completeDisarmChallenge(for: parent)
        }
        try await performStopIntent(o.id)
        try assertBackup(parent)
        let store = try XCTUnwrap(activeStore)
        await store.confirmWakeUpCheck(for: parent)
        XCTAssertNil(persistence.loadUserAlarms().first?.activeOverride)
        assertWeekly(o.alarm, "confirmed without reopening")
    }
}
