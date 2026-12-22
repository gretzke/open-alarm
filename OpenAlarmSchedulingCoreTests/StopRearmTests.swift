import XCTest

@testable import OpenAlarmSchedulingCore

extension StopWithoutAppTests {
    func readyToStop(lastBridge: Bool = false) async throws -> Occurrence {
        visible = false
        var occurrence = try await prepare(lastBridge ? .modified : .repeating, age: 120)
        if lastBridge {
            let ids = try XCTUnwrap(occurrence.alarm.activeOverride?.bridgeAlarmIDs)
            for index in ids.indices {
                occurrence.bridgeIndex = index
                if index > 0 { try makeDue(occurrence.id) }
                if index == ids.count - 1 { break }
                try await ring(occurrence, observed: false)
                try await performStopIntent(occurrence.id)
                // Each stopped bridge belongs to a day before the final ring.
                let ref = try XCTUnwrap(references.reference(alarmKitID: occurrence.id))
                references.record(.init(
                    expectedFireDate: .now.addingTimeInterval(-SchedulingConstants.dueBridgeGraceSeconds),
                    ringtoneID: ref.ringtoneID, parentAlarmID: ref.parentAlarmID, isSnooze: ref.isSnooze
                ), alarmKitID: occurrence.id)
            }
        }
        try await ringAfterSnoozes(occurrence, count: 1)
        return occurrence
    }

    func openChallenge(_ id: UUID) async -> AlarmStore {
        visible = true
        let store = launchStore()
        activeStore = store
        await store.handleAppOpened()
        XCTAssertEqual(store.disarmPresentation?.id, id)
        return store
    }

    func assertBackup(_ id: UUID) throws {
        let session = try XCTUnwrap(persistence.loadWakeCheckSessions()[id])
        XCTAssertEqual(Set(manager.requests.keys), [id])
        guard case .wakeCheckBackup(let alarm, let date, _, let tone) = manager.requests[id] else {
            return XCTFail("Missing backup")
        }
        XCTAssertEqual(alarm.id, id)
        XCTAssertEqual(date, session.deadlineAt)
        XCTAssertEqual(tone, session.ringtoneID)
    }

    func testRearmAfterReadOrWriteFailure() async throws {
        for failures in 0...2 {
            let o = try await readyToStop()
            let start = manager.calls.count
            let reference = references.reference(alarmKitID: o.id)
            manager.failRead = failures == 0
            manager.failScheduleID = failures > 0 ? o.id : nil
            manager.onScheduleFailure = { [manager] _ in
                if failures == 1 { manager.failScheduleID = nil }
            }
            try await performStopIntent(o.id)
            manager.onScheduleFailure = nil
            manager.failScheduleID = nil
            XCTAssertEqual(manager.calls.dropFirst(start).filter { $0 == .schedule(o.id) }.count, failures == 0 ? 1 : 2)
            XCTAssertEqual(references.reference(alarmKitID: o.id), reference)
            XCTAssertEqual(persistence.loadPendingDisarmAlarmIDs(), [o.id])
            if failures == 2 { XCTAssertTrue(manager.requests.isEmpty) }
            else { assertWeekly(o.alarm, "failures=\(failures)") }
        }
    }

    func testRetryStopsWhenChallengeEnded() async throws {
        let o = try await readyToStop()
        manager.failScheduleID = o.id
        manager.onScheduleFailure = { [persistence] _ in persistence.savePendingDisarmAlarmIDs([]) }
        let start = manager.calls.count
        try await performStopIntent(o.id)
        XCTAssertEqual(manager.calls.dropFirst(start).filter { $0 == .schedule(o.id) }.count, 1)
        XCTAssertTrue(manager.requests.isEmpty)
    }

    func testLastBridgeSurvivesSweepAndStartsCheckWithStrictIDs() async throws {
        tasks = true
        check = true
        manager.rejectDuplicateID = true
        let o = try await readyToStop(lastBridge: true)
        let id = o.alarm.id
        manager.retainStoppedID = o.id
        try await performStopIntent(o.id)
        assertWeekly(o.alarm, "consumed bridge", backstop: try backstop(for: id))
        let stored = try XCTUnwrap(persistence.loadUserAlarms().first)
        XCTAssertNil(stored.activeOverride)
        XCTAssertNil(stored.nextTriggerOverrideDate)
        references.sweep(keeping: [id], existingParentAlarmIDs: [id], now: .now.addingTimeInterval(2 * 86400))
        let store = await openChallenge(id)
        XCTAssertEqual(store.disarmPresentation?.tasks, initialSettings.tasks)
        await store.completeDisarmChallenge(for: id)
        XCTAssertTrue(persistence.loadPendingDisarmAlarmIDs().isEmpty)
        try assertBackup(id)
        await store.confirmWakeUpCheck(for: id)
        assertWeekly(stored, "confirmed")
    }

    func testStopThenCheckConfirmationFromAppAndNotification() async throws {
        tasks = true
        check = true
        for notification in [false, true] {
            let o = try await readyToStop()
            try await performStopIntent(o.id)
            assertWeekly(o.alarm, "before check", backstop: try backstop(for: o.id))
            let store = await openChallenge(o.id)
            XCTAssertEqual(store.disarmPresentation?.tasks, initialSettings.tasks)
            await store.completeDisarmChallenge(for: o.id)
            try assertBackup(o.id)
            var sessions = persistence.loadWakeCheckSessions()
            sessions[o.id]?.checkAt = .now.addingTimeInterval(-1)
            if notification {
                sessions[o.id]?.deadlineAt = .now.addingTimeInterval(10)
                persistence.savePendingWakeUpCheckShowConfirmUIIDs([o.id])
            }
            persistence.saveWakeCheckSessions(sessions)
            await store.handleAppOpened()
            XCTAssertEqual(store.wakeUpCheckConfirmationPresentation?.id, o.id)
            if notification {
                _ = await store.applyWakeUpCheckGracePeriodIfNeeded(for: o.id)
                try assertBackup(o.id)
            }
            await store.confirmWakeUpCheck(for: o.id)
            assertWeekly(o.alarm, "confirmed")
            XCTAssertTrue(persistence.loadWakeCheckSessions().isEmpty)
        }
    }

    func testFullAllowanceAndOccurrenceTone() async throws {
        tasks = true
        shuffle = true
        let o = try await prepare(.repeating)
        let id = o.id
        let other = initialSettings.ringtoneID
        let tone = try XCTUnwrap(initialSettings.ringtoneIDs.first { $0 != other })
        let date = Date.now.addingTimeInterval(-60)
        references.record(AlertReference(expectedFireDate: date, ringtoneID: tone, parentAlarmID: id), alarmKitID: id)
        try await register(o.alarm, id: id, date: date, schedule: .runtimeSchedule(for: o.alarm), settings: initialSettings)
        assertRegistration(o, schedule: .runtimeSchedule(for: o.alarm), settings: initialSettings, tone: tone)
        try await ringAfterSnoozes(o, count: 1)
        XCTAssertEqual(references.reference(alarmKitID: id)?.ringtoneID, tone)
        LastRingtoneStore.set(other, forAlarm: id, defaults: defaults)
        try await performStopIntent(id)
        XCTAssertEqual(LastRingtoneStore.lastRingtoneID(forAlarm: id, defaults: defaults), other)
        guard case .primary(let alarm, _, _, _, let regularTone) = manager.requests[id] else {
            return XCTFail("Missing weekly registration")
        }
        XCTAssertEqual(regularTone, tone)
        XCTAssertEqual(alarm.snoozeCount, 0)
        XCTAssertEqual(persistence.loadUserAlarms().first?.snoozeCount, 0)
        let slot = try backstop(for: id)
        guard case .forceClose(_, _, _, let backstopTone) = manager.requests[slot] else { return XCTFail() }
        XCTAssertEqual(backstopTone, tone)
        let store = await openChallenge(id)
        XCTAssertEqual(store.disarmPresentation?.ringtone.id, tone)
        await store.completeDisarmChallenge(for: id)
        assertWeekly(alarm, "tasks done")
    }
}

extension StopWithoutAppTests {
    func testRestoreDecisions() {
        let now = Date.now
        let future = now.addingTimeInterval(60)
        let past = now.addingTimeInterval(-60)
        let alarm = makeAlarm(.repeating)
        let id = alarm.id
        let bridge = UUID()
        let live = WakeCheckSession(alarmID: id, cycle: 1, checkAt: now, deadlineAt: future, notificationID: "test")
        var expired = live
        expired.deadlineAt = past
        var disabled = alarm
        disabled.isEnabled = false
        var snoozed = alarm
        snoozed.snoozeCount = 1
        var skipped = disabled
        skipped.activeOverride = OverrideState(kind: .skipNext, bridgeAlarmIDs: [bridge], restoreAnchorDate: past)
        var early = skipped
        early.activeOverride?.restoreAnchorDate = future
        let listed = ScheduledAlarm(id: bridge, state: .scheduled, schedule: .fixed(future))
        func parent(_ schedule: AlarmSchedule?) -> [ScheduledAlarm] {
            [ScheduledAlarm(id: id, state: .scheduled, schedule: schedule)]
        }
        typealias Row = (UserAlarm?, Set<UUID>, WakeCheckSession?, [UUID: Date], [ScheduledAlarm]?,
                         AlarmIntentLifecycle.RestoreDecision)
        let rows: [Row] = [
            (nil, [id], nil, [:], [], .leave),
            (alarm, [], nil, [:], [], .leave),
            (disabled, [id], nil, [:], [], .leave),
            (alarm, [id], live, [:], [], .leave),
            (early, [bridge], nil, [:], [], .resetCount),
            (skipped, [bridge], nil, [bridge: future], [listed], .resetCount),
            (skipped, [bridge], nil, [bridge: future], nil, .resetCount),
            (skipped, [bridge], nil, [bridge: future], [], .register),
            (skipped, [bridge], nil, [bridge: past], [listed], .register),
            (skipped, [bridge], nil, [bridge: past], nil, .register),
            (snoozed, [id], nil, [:], parent(.runtimeSchedule(for: snoozed)), .resetCount),
            (snoozed, [id], nil, [:], parent(.fixed(future)), .leave),
            (alarm, [id], nil, [:], parent(.fixed(past)), .register),
            (alarm, [id], nil, [:], parent(nil), .register),
            (alarm, [id], nil, [:], parent(.relative(hour: 7, minute: 0, repeatDays: [])), .register),
            (alarm, [id], nil, [:], [], .register),
            (alarm, [id], nil, [:], nil, .leave),
            (alarm, [id], expired, [:], nil, .register),
            (snoozed, [id], nil, [:], nil, .register)
        ]
        for (index, row) in rows.enumerated() {
            let (model, pending, session, dates, registrations, expected) = row
            XCTAssertEqual(AlarmIntentLifecycle.restoreDecision(
                alarm: model, intentID: bridge, pending: pending, session: session,
                bridgeDates: dates, registrations: registrations, now: now
            ), expected, "row \(index)")
        }
    }

    private enum Mutation: CaseIterable { case settings, edit, off, skip, delete }

    private func mutate(_ action: Mutation, store: AlarmStore) async throws {
        let alarm = try XCTUnwrap(store.alarms.first)
        switch action {
        case .settings:
            var settings = store.defaultSharedSettings
            settings.snoozeDurationMinutes = 10
            store.updateDefaultSharedSettings(settings)
            await store.settingsRescheduleTask?.value
        case .edit:
            var draft = AlarmDraft(alarm: alarm)
            draft.time = weeklyEditTime()
            try await store.updateAlarm(alarm, with: draft)
        case .off, .skip:
            try await store.setAlarmEnabled(alarm, enabled: false, skipNext: action == .skip)
        case .delete:
            store.deleteAlarm(alarm)
        }
    }

    private func assertMutation(_ action: Mutation, original: UserAlarm) throws {
        let current = persistence.loadUserAlarms().first
        switch action {
        case .edit, .settings:
            let alarm = try XCTUnwrap(current)
            if action == .edit { XCTAssertNotEqual(alarm.trigger, original.trigger) }
            assertWeekly(alarm, "\(action)")
            if action == .settings {
                guard case .primary(_, _, let settings, _, _) = manager.requests[alarm.id] else { return XCTFail() }
                XCTAssertEqual(settings.snoozeDurationMinutes, 10)
            }
        case .off, .delete:
            XCTAssertTrue(manager.requests.isEmpty)
            if action == .off { XCTAssertEqual(current?.isEnabled, false) }
            else { XCTAssertNil(current) }
        case .skip:
            let override = try XCTUnwrap(current?.activeOverride)
            XCTAssertEqual(override.kind, .skipNext)
            XCTAssertEqual(override.bridgeAlarmIDs.count, 5)
            XCTAssertEqual(Set(manager.requests.keys), Set(override.bridgeAlarmIDs))
            for id in override.bridgeAlarmIDs {
                guard case .bridge(let alarm, let key, .fixed(let date), _, _) = manager.requests[id] else {
                    return XCTFail("Missing bridge")
                }
                XCTAssertEqual(alarm.id, original.id)
                XCTAssertEqual(key, id)
                XCTAssertEqual(date, references.reference(alarmKitID: id)?.expectedFireDate)
            }
        }
    }

    func testChangesAfterStoppedSnoozeAndLastBridge() async throws {
        for bridge in [false, true] {
            for complete in [false, true] {
                for action in Mutation.allCases {
                    let o = try await readyToStop(lastBridge: bridge)
                    try await performStopIntent(o.id)
                    let store = await openChallenge(o.alarm.id)
                    if complete { await store.completeDisarmChallenge(for: o.alarm.id) }
                    assertWeekly(o.alarm, "before \(action)")
                    try await mutate(action, store: store)
                    if !complete && (action == .edit || action == .settings) {
                        assertRegistration(o, schedule: .runtimeSchedule(for: o.alarm),
                                           settings: initialSettings, id: o.alarm.id)
                        await store.completeDisarmChallenge(for: o.alarm.id)
                    }
                    try assertMutation(action, original: o.alarm)
                }
            }
        }
    }

    func testLateWriteAfterStoreChange() async throws {
        for action in Mutation.allCases {
            let o = try await readyToStop()
            manager.beforeWrite = { [unowned self] id in
                manager.beforeWrite = nil
                let store = await openChallenge(id)
                try await mutate(action, store: store)
            }
            try await performStopIntent(o.id)
            XCTAssertNil(manager.beforeWrite)
            try assertMutation(action, original: o.alarm)
        }
    }

    func testLateWriteAfterChallengeCompletion() async throws {
        for enabled in [false, true] {
            check = enabled
            let o = try await readyToStop()
            manager.beforeWrite = { [unowned self] id in
                guard id == o.id else { return }
                manager.beforeWrite = nil
                let store = await openChallenge(id)
                await store.completeDisarmChallenge(for: id)
            }
            try await performStopIntent(o.id)
            XCTAssertNil(manager.beforeWrite)
            XCTAssertTrue(persistence.loadPendingDisarmAlarmIDs().isEmpty)
            if enabled { try assertBackup(o.id) }
            else { assertWeekly(o.alarm, "late completion") }
        }
    }

    func testBackupStopDuringRecoveryDisableAndConfirmation() async throws {
        enum Action: CaseIterable { case recovery, disable, confirm }
        for action in Action.allCases {
            visible = false
            let o = try await ringingBackup()
            try await performStopIntent(o.id)
            let slot = try backstop(for: o.id)
            let store = launchStore()
            switch action {
            case .recovery:
                var sessions = persistence.loadWakeCheckSessions()
                sessions[o.id]?.deadlineAt = .now.addingTimeInterval(-1800)
                persistence.saveWakeCheckSessions(sessions)
                var settings = initialSettings
                settings.wakeUpCheckEnabled = false
                persistence.saveDefaultSharedSettings(settings)
                let recovery = launchStore()
                await recovery.handleAppOpened()
                XCTAssertEqual(persistence.loadWakeCheckSessions(), sessions, "Pending tasks block recovery")
            case .disable:
                await store.disableWakeUpCheckFeatureGlobally()
                await store.settingsRescheduleTask?.value
            case .confirm:
                await store.confirmWakeUpCheck(for: o.id)
            }
            XCTAssertEqual(persistence.loadWakeCheckSessions().isEmpty, action == .confirm)
            XCTAssertEqual(try backstop(for: o.id), slot)
            assertWeekly(o.alarm, "\(action)", backstop: slot)
        }
    }
}

extension StopWithoutAppTests {
    func testOlderReconciliationResumesDuringRearm() async throws {
        for bridge in [false, true] {
            let o = try await readyToStop(lastBridge: bridge)
            var other = makeAlarm(.repeating)
            other.activeOverride = OverrideState(
                kind: .modifyNext, bridgeAlarmIDs: [UUID()], restoreAnchorDate: .now.addingTimeInterval(-3600)
            )
            persistence.saveUserAlarms(persistence.loadUserAlarms() + [other])
            let store = launchStore()
            let (started, signal) = AsyncStream<Void>.makeStream()
            manager.holdID = other.id
            manager.onHold = { signal.yield(()) }
            let reconciliation = Task {
                await store.handleAppOpened()
                signal.finish()
            }
            for await _ in started { break }
            XCTAssertNil(manager.holdID)
            manager.beforeWrite = { [manager] id in
                guard id == o.alarm.id else { return }
                manager.beforeWrite = nil
                manager.releaseSchedule()
                await reconciliation.value
            }
            try await performStopIntent(o.id)
            manager.releaseSchedule()
            await reconciliation.value
            XCTAssertNil(manager.beforeWrite)
            let saved = try XCTUnwrap(persistence.loadUserAlarms().first { $0.id == o.alarm.id })
            print("Stale save bridge=\(bridge) count=\(saved.snoozeCount) override=\(saved.activeOverride != nil)")
            XCTAssertEqual(saved.snoozeCount, 0)
            XCTAssertNil(saved.activeOverride)
            XCTAssertEqual(Set(manager.requests.keys), [o.alarm.id, other.id])
            assertRegistration(o, schedule: .runtimeSchedule(for: o.alarm), settings: initialSettings, id: o.alarm.id)
        }
    }
}

extension StopWithoutAppTests {
    func testStoppedBridgeSnoozeResetsCountWhileLaterBridgesRemain() async throws {
        for failedRead in [false, true] {
            let o = try await prepare(.modified, age: 120, overrideKind: .skipNext)
            try await ringAfterSnoozes(o, count: 3)
            manager.failRead = failedRead
            try await performStopIntent(o.id)
            let saved = try XCTUnwrap(persistence.loadUserAlarms().first)
            XCTAssertEqual(saved.snoozeCount, 0)
            XCTAssertEqual(saved.activeOverride, o.alarm.activeOverride)
            XCTAssertTrue(saved.isSkippingNext)
            XCTAssertEqual(Set(manager.requests.keys), Set(try XCTUnwrap(saved.activeOverride).bridgeAlarmIDs.dropFirst()))
        }
    }

    func testLateStopWithFailedReadKeepsMarkedSnooze() async throws {
        for kind in [AlarmKind.repeating, .modified] {
            tasks = true
            let o = try await prepare(kind)
            try await ring(o, observed: false)
            let date = try await snooze(o, observed: false)
            manager.failRead = true
            try await performStopIntent(o.id)
            XCTAssertEqual(persistence.loadUserAlarms().first?.snoozeCount, 1)
            XCTAssertEqual(references.reference(alarmKitID: o.id)?.isSnooze, true)
            assertRegistration(o, schedule: .fixed(date), settings: initialSettings)
        }
    }

    func testLateStopLeavesFutureFixedRegistrationAndCount() async throws {
        let o = try await prepare(.repeating)
        try await ring(o, observed: false)
        let date = try await snooze(o, observed: false)
        let start = manager.calls.count
        try await performStopIntent(o.id)
        XCTAssertEqual(Array(manager.calls.dropFirst(start)), [.stop(o.id)])
        XCTAssertEqual(persistence.loadUserAlarms().first?.snoozeCount, 1)
        assertRegistration(o, schedule: .fixed(date), settings: initialSettings)
    }
}

extension StopWithoutAppTests {
    func testSixthRingSnoozeSurvivesLaunch() async throws {
        let last = try await readyToStop(lastBridge: true)
        try await performStopIntent(last.id)
        let alarm = try XCTUnwrap(persistence.loadUserAlarms().first)
        let sixth = Occurrence(kind: .repeating, alarm: alarm, store: launchStore())
        try await ring(sixth, observed: false)
        let date = try await snooze(sixth, observed: false)
        visible = true
        let store = launchStore()
        await store.handleAppOpened()
        XCTAssertNil(store.disarmPresentation)
        XCTAssertTrue(persistence.loadPendingDisarmAlarmIDs().isEmpty)
        XCTAssertEqual(Set(manager.requests.keys), [alarm.id])
        assertRegistration(sixth, schedule: .fixed(date), settings: initialSettings)
    }

    func testSnoozeClearsOnlyThisParentsPendingIDs() async throws {
        let o = try await prepare(.modified)
        let retired = UUID()
        let other = makeAlarm(.repeating)
        let unknown = UUID()
        var alarm = o.alarm
        alarm.lifecycleState = .awaitingDisarmChallenge
        persistence.saveUserAlarms([alarm, other])
        references.record(AlertReference(
            expectedFireDate: .now, ringtoneID: initialSettings.ringtoneID, parentAlarmID: alarm.id
        ), alarmKitID: retired)
        persistence.savePendingDisarmAlarmIDs([alarm.id, o.id, retired, other.id, unknown])
        try await ring(o, observed: false)
        try await snooze(o, observed: false)
        XCTAssertEqual(persistence.loadPendingDisarmAlarmIDs(), [other.id, unknown])
        XCTAssertEqual(persistence.loadUserAlarms().first?.lifecycleState, .scheduled)
    }

    func testNextRegularRingHasThreeSnoozes() async throws {
        shuffle = true
        let o = try await readyToStop()
        try await performStopIntent(o.id)
        let reference = try XCTUnwrap(references.reference(alarmKitID: o.id))
        assertRegistration(o, schedule: .runtimeSchedule(for: o.alarm), settings: initialSettings, tone: reference.ringtoneID)
        try await ringAfterSnoozes(o, count: 3)
        XCTAssertEqual(persistence.loadUserAlarms().first?.snoozeCount, 3)
        XCTAssertTrue(persistence.loadPendingDisarmAlarmIDs().isEmpty)
        try await performStopIntent(o.id)
        XCTAssertEqual(persistence.loadPendingDisarmAlarmIDs(), [o.id])
        assertWeekly(o.alarm, "next day")
    }
}

extension StopWithoutAppTests {
    func testChangesWithOpenTasksBeforeAndAfterRelaunch() async throws {
        enum Change: CaseIterable { case settings, edit, modify, skip }
        tasks = true
        for change in Change.allCases {
            let o = try await readyToStop()
            try await performStopIntent(o.id)
            let store = await openChallenge(o.id)
            let slot = try backstop(for: o.id)
            assertWeekly(o.alarm, "Stop", backstop: slot)
            let before = manager.calls
            var draft = AlarmDraft(alarm: o.alarm)
            draft.time = change == .edit ? weeklyEditTime() : .now.addingTimeInterval(7200)
            switch change {
            case .settings:
                try await changeSettings(Occurrence(kind: .repeating, alarm: o.alarm, store: store))
            case .edit:
                try await store.updateAlarm(o.alarm, with: draft)
            case .modify:
                try await store.updateNextAlarmOccurrence(o.alarm, with: draft)
            case .skip:
                try await store.setAlarmEnabled(o.alarm, enabled: false, skipNext: true)
            }

            // These are the only registrations available if the app never reopens.
            let saved = try XCTUnwrap(persistence.loadUserAlarms().first)
            XCTAssertEqual(persistence.loadPendingDisarmAlarmIDs(), [o.id])
            XCTAssertEqual(try backstop(for: o.id), slot)
            XCTAssertEqual(store.disarmPresentation?.id, o.id)
            let ids = Set(saved.activeOverride?.bridgeAlarmIDs ?? [])
            let dates = try bridgeDates(ids)
            if change == .settings || change == .edit {
                XCTAssertEqual(manager.calls, before)
                assertWeekly(o.alarm, "before finish", backstop: slot)
                assertRegistration(o, schedule: .runtimeSchedule(for: o.alarm), settings: initialSettings)
                if change == .edit { XCTAssertNotEqual(saved.trigger, o.alarm.trigger) }
            } else {
                XCTAssertEqual(Set(manager.requests.keys), ids.union([slot]))
                XCTAssertEqual(ids.count, SchedulingConstants.bridgeWindowSize)
                XCTAssertEqual(Set(dates).count, ids.count)
                let first = try XCTUnwrap(dates.first)
                if change == .modify {
                    XCTAssertEqual(first, saved.nextTriggerOverrideDate)
                    let components: Set<Calendar.Component> = [.hour, .minute]
                    XCTAssertEqual(Calendar.current.dateComponents(components, from: first),
                                   Calendar.current.dateComponents(components, from: draft.time))
                } else {
                    let anchor = try XCTUnwrap(saved.activeOverride).restoreAnchorDate
                    XCTAssertEqual(first, Calendar.current.date(byAdding: .day, value: 1, to: anchor))
                }
            }

            let reopened = await openChallenge(o.id)
            await reopened.completeDisarmChallenge(for: o.id)
            XCTAssertTrue(persistence.loadPendingDisarmAlarmIDs().isEmpty)
            XCTAssertNil(manager.requests[slot])
            if ids.isEmpty {
                assertWeekly(saved, "finished")
                assertRegistration(o, schedule: .runtimeSchedule(for: saved), settings: store.defaultSharedSettings)
            } else {
                try assertKeptDailyBridges(reopened, keeping: ids, dates: dates)
            }
        }
    }

    func testStoredChallengeProtectsRegistrationBetweenPendingAndLifecycleWrites() async throws {
        let o = try await prepare(.kept)
        var stored = o.alarm
        stored.lifecycleState = .awaitingDisarmChallenge
        persistence.saveUserAlarms([stored])
        try manager.cancel(id: o.id)
        try await changeSettings(o)
        XCTAssertNil(manager.requests[o.id])
    }

    func testPresentedChallengeSurvivesOlderStoredState() async throws {
        tasks = true
        let o = try await prepare(.kept)
        try await ring(o, observed: false)
        try await performStopIntent(o.id)
        let store = await openChallenge(o.id)
        persistence.savePendingDisarmAlarmIDs([])
        persistence.saveUserAlarms([o.alarm])
        let before = manager.calls
        try await store.updateAlarm(o.alarm, with: AlarmDraft(alarm: o.alarm))
        XCTAssertEqual(manager.calls, before)
        XCTAssertEqual(store.disarmPresentation?.id, o.id)
    }
}
