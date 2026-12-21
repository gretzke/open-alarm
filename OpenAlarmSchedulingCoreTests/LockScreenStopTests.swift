import XCTest

@testable import OpenAlarmSchedulingCore

extension StopWithoutAppTests {
    private func editTime(_ o: Occurrence, offset: TimeInterval = 7200) async throws -> UserAlarm {
        let saved = try XCTUnwrap(persistence.loadUserAlarms().first)
        var draft = AlarmDraft(alarm: saved)
        draft.time = saved.isRepeating ? weeklyEditTime() : Date.now.addingTimeInterval(offset)
        try await o.store.updateAlarm(saved, with: draft)
        return try XCTUnwrap(persistence.loadUserAlarms().first)
    }

    private func armedDate() throws -> Date {
        try XCTUnwrap(persistence.loadUserAlarms().first?.armedEditDate)
    }

    private func passArmedDate() throws {
        var alarm = try XCTUnwrap(persistence.loadUserAlarms().first)
        alarm.armedEditDate = .now.addingTimeInterval(-60)
        persistence.saveUserAlarms([alarm])
    }

    private func stopEdited(_ kind: AlarmKind, snoozed: Bool, offset: TimeInterval = 7200) async throws -> Occurrence {
        visible = false
        let o = try await prepare(kind)
        try await ring(o, observed: false)
        if snoozed { try await snooze(o, observed: false) }
        let edited = try await editTime(o, offset: offset)
        if snoozed { try await ring(o, observed: false) }
        let before = manager.calls.count
        try await performStopIntent(o.id)
        assertRegistration(o, schedule: .runtimeSchedule(for: edited), settings: initialSettings)
        XCTAssertEqual(manager.calls.dropFirst(before).filter { $0 == .schedule(o.id) }.count, 1)
        XCTAssertGreaterThan(try armedDate(), .now)
        return Occurrence(kind: kind, alarm: edited, store: o.store)
    }

    private func finishStopped(_ o: Occurrence) async throws -> AlarmStore {
        let opened = await openChallenge(o.id)
        await opened.completeDisarmChallenge(for: o.id)
        if check {
            XCTAssertNotNil(opened.wakeCheckSessions[o.id])
            await opened.confirmWakeUpCheck(for: o.id)
        }
        return opened
    }

    func testLockedOneTimeEditArmedOnceBeforeOpeningAndThroughCompletion() async throws {
        for kind in [AlarmKind.kept, .disposable] {
            for needsTasks in [true, false] {
                for needsCheck in [false, true] {
                    tasks = needsTasks
                    check = needsCheck
                    let o = try await stopEdited(kind, snoozed: needsTasks)
                    let date = try armedDate()
                    let before = manager.calls.count
                    if tasks || check {
                        let slot = try backstop(for: o.id)
                        manager.alerting.insert(slot)
                        try await performStopIntent(slot)
                        XCTAssertEqual(try armedDate(), date)
                    }
                    assertRegistration(o, schedule: .runtimeSchedule(for: o.alarm), settings: initialSettings)
                    let opened = await openChallenge(o.id)
                    await opened.completeDisarmChallenge(for: o.id)
                    if check {
                        XCTAssertNotNil(opened.wakeCheckSessions[o.id])
                        XCTAssertTrue(manager.requests.values.contains { if case .wakeCheckBackup = $0 { true } else { false } })
                        assertRegistration(o, schedule: .runtimeSchedule(for: o.alarm), settings: initialSettings)
                        await opened.confirmWakeUpCheck(for: o.id)
                    }
                    XCTAssertFalse(manager.calls.dropFirst(before).contains(.schedule(o.id)))
                    XCTAssertFalse(manager.calls.dropFirst(before).contains(.cancel(o.id)))
                    XCTAssertEqual(Set(manager.requests.keys), [o.id])
                    assertOutcome(.rearmed, opened, o.id)
                }
            }
        }
    }

    func testLockedOneTimeEditUsedUpBeforeOpeningEvenAfterSnooze() async throws {
        for kind in [AlarmKind.kept, .disposable] {
            for snoozed in [false, true] {
                tasks = snoozed
                check = !snoozed
                let o = try await stopEdited(kind, snoozed: false)
                try passArmedDate()
                try await ring(o, observed: false)
                if snoozed {
                    try await snooze(o, observed: false)
                    try await ring(o, observed: false)
                }
                let before = manager.calls.count
                try await performStopIntent(o.id)
                XCTAssertNil(manager.requests[o.id])
                XCTAssertFalse(manager.calls.dropFirst(before).contains(.schedule(o.id)))
                let opened = try await finishStopped(o)
                assertOutcome(kind.outcome, opened, o.id)
                XCTAssertTrue(manager.requests.isEmpty)
            }
        }
    }

    func testLockedOneTimeEditExpiresWithoutSecondStop() async throws {
        for kind in [AlarmKind.kept, .disposable] {
            let o = try await stopEdited(kind, snoozed: true)
            try passArmedDate()
            try await ring(o, observed: false)
            manager.expireUnansweredOneShot(o.id)
            let opened = try await finishStopped(o)
            assertOutcome(kind.outcome, opened, o.id)
            XCTAssertTrue(manager.requests.isEmpty)
        }
    }

    func testLockedOneTimeSecondEditAndPastTime() async throws {
        tasks = true
        let o = try await stopEdited(.kept, snoozed: true, offset: -3600)
        XCTAssertGreaterThan(try armedDate().timeIntervalSinceNow, 20 * 3600)
        let updated = try await editTime(o, offset: 10800)
        XCTAssertEqual(try armedDate().timeIntervalSinceNow, 10800, accuracy: 61)
        assertRegistration(o, schedule: .runtimeSchedule(for: updated), settings: initialSettings)
        let before = manager.calls.count
        try await performStopIntent(o.id)
        _ = try await finishStopped(o)
        XCTAssertFalse(manager.calls.dropFirst(before).contains(.schedule(o.id)))
        assertRegistration(o, schedule: .runtimeSchedule(for: updated), settings: initialSettings)
    }

    func testLockedEditDuringCheckAndStopOfBackup() async throws {
        check = true
        for kind in [AlarmKind.kept, .disposable] {
            let o = try await prepare(kind)
            try await ring(o, observed: false)
            try await performStopIntent(o.id)
            let store = await openChallenge(o.id)
            await store.completeDisarmChallenge(for: o.id)
            let edited = try await editTime(Occurrence(kind: kind, alarm: o.alarm, store: store))
            var sessions = persistence.loadWakeCheckSessions()
            sessions[o.id]?.deadlineAt = .now.addingTimeInterval(-1)
            persistence.saveWakeCheckSessions(sessions)
            visible = false
            try await ring(o, observed: false)
            try await performStopIntent(o.id)
            assertRegistration(o, schedule: .runtimeSchedule(for: edited), settings: initialSettings)
            let before = manager.calls.count
            let opened = try await finishStopped(o)
            assertOutcome(.rearmed, opened, o.id)
            XCTAssertFalse(manager.calls.dropFirst(before).contains(.schedule(o.id)))
        }
    }

    func testLockedEditOrUndoOfRingingBridgeBeforeAnchor() async throws {
        for kind in [OverrideKind.modifyNext, .skipNext] {
            for edit in [true, false] {
                let o = try await prepare(.modified, overrideKind: kind)
                var alarm = o.alarm
                alarm.activeOverride?.restoreAnchorDate = .now.addingTimeInterval(3600)
                persistence.saveUserAlarms([alarm])
                try await ring(o, observed: false)
                if edit {
                    _ = try await editTime(o)
                } else if kind == .skipNext {
                    try await o.store.setAlarmEnabled(alarm, enabled: true)
                } else {
                    try await o.store.removeNextOccurrenceOverride(alarm)
                }
                try await performStopIntent(o.id)
                let saved = try XCTUnwrap(persistence.loadUserAlarms().first)
                XCTAssertNil(saved.activeOverride)
                assertWeekly(saved, "before anchor")
                XCTAssertEqual(persistence.loadPendingDisarmAlarmIDs(), [saved.id])
            }
        }
    }

    func testLockedOverrideDuringWeeklyRingRemovesOnlyRecurringParent() async throws {
        for skip in [true, false] {
            let o = try await prepare(.repeating)
            try await ring(o, observed: false)
            if skip {
                try await o.store.setAlarmEnabled(o.alarm, enabled: false, skipNext: true)
            } else {
                var draft = AlarmDraft(alarm: o.alarm)
                draft.time = .now.addingTimeInterval(7200)
                try await o.store.updateNextAlarmOccurrence(o.alarm, with: draft)
            }
            try await performStopIntent(o.id)
            let saved = try XCTUnwrap(persistence.loadUserAlarms().first)
            XCTAssertEqual(Set(manager.requests.keys), Set(try XCTUnwrap(saved.activeOverride).bridgeAlarmIDs))
            let date = Date.now.addingTimeInterval(600)
            try await manager.schedule(id: o.id, configuration: .wakeCheckBackup(saved, deadlineAt: date, initialSettings, ringtoneID: nil))
            try await performStopIntent(o.id)
            guard case .wakeCheckBackup = manager.requests[o.id] else { return XCTFail("Backup lost") }
        }
    }

    func testLockedWeeklyEditOrDefaultsWhileRinging() async throws {
        for edit in [true, false] {
            let o = try await prepare(.repeating)
            try await ring(o, observed: false)
            if edit { _ = try await editTime(o) } else { try await changeSettings(o) }
            try await performStopIntent(o.id)
            let saved = try XCTUnwrap(persistence.loadUserAlarms().first)
            assertRegistration(o, schedule: .runtimeSchedule(for: saved), settings: effectiveDefaults(o))
        }
    }

    func testLockedVisibleChallengeCanFinishDespiteCheckPhase() async throws {
        tasks = true
        check = true
        let o = try await prepare(.repeating)
        try await ring(o, observed: false)
        try await performStopIntent(o.id)
        let store = await openChallenge(o.id)
        // Simulate a check phase that arrived while the screen was still presented.
        await store.process(event: .challengeCompleted(alarmKitID: o.id), for: o.id)
        XCTAssertEqual(store.runtimePhases[o.id], .awaitingWakeCheck)
        XCTAssertNotNil(store.disarmPresentation)
        await store.completeDisarmChallenge(for: o.id)
        XCTAssertNil(store.disarmPresentation)
        XCTAssertFalse(persistence.loadPendingDisarmAlarmIDs().contains(o.id))
    }

    func testLockedBridgeSettingsBeforeStopAndNoRewriteAtFinish() async throws {
        for snoozed in [true, false] {
            let o = try await prepare(.modified)
            try await ring(o, observed: false)
            if snoozed { try await snooze(o, observed: false) }
            let before = manager.calls.count
            try await changeSettings(o)
            XCTAssertFalse(manager.calls.dropFirst(before).contains(.cancel(o.id)))
            let ids = Set(manager.requests.keys).subtracting([o.id])
            XCTAssertFalse(ids.isEmpty)
            for id in ids {
                let date = try XCTUnwrap(references.reference(alarmKitID: id)).expectedFireDate
                assertRegistration(o, schedule: .fixed(date), settings: effectiveDefaults(o), id: id)
            }
            if snoozed { try await ring(o, observed: false) }
            try await performStopIntent(o.id)
            XCTAssertEqual(Set(manager.requests.keys).subtracting([try backstop(for: o.alarm.id)]), ids)
            let store = await openChallenge(o.alarm.id)
            await store.completeDisarmChallenge(for: o.alarm.id)
            XCTAssertEqual(Set(manager.requests.keys), ids)
        }
    }

    func testLockedLegacySnoozeMigration() async throws {
        for kind in [AlarmKind.repeating, .kept, .modified, .nap] {
            let o = try await prepare(kind, age: 300)
            try await ring(o, observed: false)
            let date = try await snooze(o, observed: false)
            var ref = try XCTUnwrap(references.reference(alarmKitID: o.id))
            ref.isSnooze = nil
            references.record(ref, alarmKitID: o.id)
            let opened = launchStore()
            for id in (o.alarm.activeOverride?.bridgeAlarmIDs ?? []).dropFirst() {
                XCTAssertNil(references.reference(alarmKitID: id)?.isSnooze)
            }
            await opened.handleAppOpened()
            if kind == .nap {
                XCTAssertNil(references.reference(alarmKitID: o.id)?.isSnooze)
            } else {
                XCTAssertEqual(references.reference(alarmKitID: o.id)?.isSnooze, true)
                try await changeSettings(Occurrence(kind: kind, alarm: o.alarm, store: opened))
                assertRegistration(o, schedule: .fixed(date), settings: initialSettings)
            }
        }
    }
}

extension StopWithoutAppTests {
    func testLockedEditedRingArrivesDuringPreviousCheck() async throws {
        check = true
        for snoozed in [false, true] {
            let o = try await stopEdited(.kept, snoozed: false)
            let store = await openChallenge(o.id)
            await store.completeDisarmChallenge(for: o.id)
            let previousBackup = try XCTUnwrap(store.wakeCheckSessions[o.id]?.backupID)
            XCTAssertNotEqual(previousBackup, o.id)
            failFirstCancel(of: previousBackup)
            try passArmedDate()
            visible = false
            try await ring(o, observed: false)
            if snoozed {
                try await snooze(o, observed: false)
                XCTAssertNil(manager.requests[previousBackup])
                try await ring(o, observed: false)
            }
            try await performStopIntent(o.id)
            XCTAssertNil(manager.requests[previousBackup])
            let reopened = try await finishStopped(o)
            assertOutcome(.off, reopened, o.id)
            XCTAssertTrue(manager.requests.isEmpty)
        }
    }
}

extension StopWithoutAppTests {
    func testReviewLegacyFirstReadFails() async throws {
        let o = try await prepare(.repeating)
        try await ring(o, observed: false)
        let date = try await snooze(o, observed: false)
        var ref = try XCTUnwrap(references.reference(alarmKitID: o.id))
        ref.isSnooze = nil
        references.record(ref, alarmKitID: o.id)
        manager.failRead = true
        let store = launchStore()
        manager.failRead = false
        await store.handleAppOpened()
        try await changeSettings(Occurrence(kind: o.kind, alarm: o.alarm, store: store))
        XCTAssertEqual(try manager.alarms.first { $0.id == o.id }?.schedule, .fixed(date))
    }

    func testReviewDistantBridgeIsNotALegacySnooze() async throws {
        let o = try await prepare(.modified)
        var saved = o.alarm
        saved.snoozeCount = 1
        persistence.saveUserAlarms([saved])
        let date = Date.now.addingTimeInterval(7200)
        try await register(saved, id: o.id, date: date, schedule: .fixed(date), settings: initialSettings)
        _ = launchStore()
        XCTAssertNil(references.reference(alarmKitID: o.id)?.isSnooze)
    }
}

extension StopWithoutAppTests {
    func testReviewFirstReplacementFails() async throws {
        let o = try await prepare(.modified, age: 300)
        try await ring(o, observed: false)
        try await snooze(o, observed: false)
        let nextID = try XCTUnwrap(o.alarm.activeOverride?.bridgeAlarmIDs[1])
        let next = try XCTUnwrap(references.reference(alarmKitID: nextID)).expectedFireDate
        manager.failNextSchedule = true
        manager.onScheduleFailure = { [manager] id in manager.failScheduleID = id }
        try await changeSettings(o)
        manager.failScheduleID = nil
        manager.onScheduleFailure = nil
        try await ring(o, observed: false)
        try await performStopIntent(o.id)
        let regs = try manager.alarms
        XCTAssertEqual(regs.filter { $0.schedule == .fixed(next) }.map(\.id), [nextID])
        XCTAssertFalse(regs.contains { $0.schedule?.isRecurring == true })
    }

    func testReviewReplacementFailureWithoutRunningRing() async throws {
        let o = try await prepare(.modified, age: -3600)
        let previous = Set(manager.requests.keys)
        manager.failAllSchedules = true
        try await changeSettings(o)
        manager.failAllSchedules = false
        XCTAssertEqual(Set(manager.requests.keys), previous)
        XCTAssertEqual(Set(try XCTUnwrap(persistence.loadUserAlarms().first?.activeOverride).bridgeAlarmIDs), previous)
    }

    func testReviewBridgeChangeWhileReplacing() async throws {
        enum Action: CaseIterable { case stop, snooze, edit }
        for action in Action.allCases {
            let o = try await prepare(.modified, age: -3600)
            let original = try XCTUnwrap(o.alarm.activeOverride).bridgeAlarmIDs
            let first = try XCTUnwrap(original.first)
            let date = try XCTUnwrap(references.reference(alarmKitID: first)).expectedFireDate
            manager.beforeWrite = { [unowned self] id in
                manager.beforeWrite = nil
                let stored = try XCTUnwrap(persistence.loadUserAlarms().first?.activeOverride)
                XCTAssertTrue(stored.bridgeAlarmIDs.contains(id))
                XCTAssertTrue(stored.bridgeAlarmIDs.contains(first))
                XCTAssertNotNil(manager.requests[first])
                if action == .edit {
                    _ = try await editTime(o)
                } else {
                    try makeDue(first)
                    try await ring(o, observed: false)
                    if action == .stop { try await performStopIntent(first) }
                    else { try await snooze(o, observed: false) }
                }
            }
            try await changeSettings(o)
            XCTAssertNil(manager.beforeWrite)
            let saved = try XCTUnwrap(persistence.loadUserAlarms().first)
            if action == .edit {
                XCTAssertNil(saved.activeOverride)
                XCTAssertEqual(Set(manager.requests.keys), [o.alarm.id])
            } else {
                let ids = Set(try XCTUnwrap(saved.activeOverride).bridgeAlarmIDs)
                let live = try manager.alarms.filter { ids.contains($0.id) }
                XCTAssertFalse(live.contains { $0.schedule == .fixed(date) })
                XCTAssertEqual(live.count, action == .stop ? 4 : 5)
                XCTAssertTrue(Set(manager.requests.keys).subtracting(ids).isSubset(of:
                    Set([BackstopSlotStore.backstopID(forParent: saved.id, defaults: defaults)].compactMap { $0 })))
                if action == .snooze {
                    XCTAssertEqual(saved.snoozeCount, 1)
                    XCTAssertNotNil(manager.requests[first])
                }
            }
        }
    }
}

extension StopWithoutAppTests {
    func testReviewWeeklyAfterSettings() async throws {
        for needsTasks in [false, true] {
            tasks = needsTasks
            visible = false
            let o = try await prepare(.repeating)
            try await ring(o)
            var settings = initialSettings
            settings.selectRingtone(try XCTUnwrap(RingtoneCatalog.all.first { $0.id != settings.ringtoneID }).id)
            o.store.updateDefaultSharedSettings(settings)
            await o.store.settingsRescheduleTask?.value
            manager.failScheduleID = o.id
            try await performStopIntent(o.id)
            XCTAssertNil(manager.requests[o.id])
            XCTAssertTrue(try XCTUnwrap(persistence.loadUserAlarms().first).changedWhileRunning)
            let opened = await openChallenge(o.id)
            XCTAssertTrue(try XCTUnwrap(persistence.loadUserAlarms().first).changedWhileRunning)
            manager.failScheduleID = nil
            await opened.completeDisarmChallenge(for: o.id)
            assertRegistration(o, schedule: .runtimeSchedule(for: o.alarm), settings: settings)
            XCTAssertFalse(try XCTUnwrap(persistence.loadUserAlarms().first).changedWhileRunning)
        }
    }

    func testReviewFailedWeeklyWriteRecoversOnOpen() async throws {
        for protected in [false, true] {
            tasks = protected
            visible = false
            let o = try await prepare(.repeating)
            try await ring(o, observed: false)
            var settings = initialSettings
            settings.selectRingtone(try XCTUnwrap(RingtoneCatalog.all.first { $0.id != settings.ringtoneID }).id)
            o.store.updateDefaultSharedSettings(settings)
            await o.store.settingsRescheduleTask?.value
            manager.failScheduleID = o.id
            let before = manager.calls.count
            try await performStopIntent(o.id)
            manager.failScheduleID = nil
            let calls = manager.calls.dropFirst(before)
            XCTAssertEqual(calls.filter { $0 == .schedule(o.id) }.count, 2)
            XCTAssertLessThan(try XCTUnwrap(calls.firstIndex(of: .cancel(o.id))),
                              try XCTUnwrap(calls.firstIndex(of: .schedule(o.id))))
            XCTAssertTrue(try XCTUnwrap(persistence.loadUserAlarms().first).changedWhileRunning)
            let reopened = await openChallenge(o.id)
            assertRegistration(o, schedule: .runtimeSchedule(for: o.alarm), settings: settings)
            await reopened.completeDisarmChallenge(for: o.id)
            assertRegistration(o, schedule: .runtimeSchedule(for: o.alarm), settings: settings)
            XCTAssertEqual(Set(manager.requests.keys), [o.id])
        }
    }
}

extension StopWithoutAppTests {
    func testReviewLateBackupAfterSnooze() async throws {
        check = true
        let o = try await stopEdited(.kept, snoozed: true, offset: 120)
        let store = await openChallenge(o.id)
        manager.beforeWrite = { [unowned self] id in
            manager.beforeWrite = nil
            XCTAssertNotEqual(o.id, id)
            try passArmedDate()
            visible = false
            try await ring(o, observed: false)
            try await snooze(o, observed: false)
            failFirstCancel(of: id)
        }
        await store.completeDisarmChallenge(for: o.id)
        XCTAssertNil(persistence.loadWakeCheckSessions()[o.id])
        XCTAssertEqual(Set(manager.requests.keys), [o.id])
    }

    func testReviewLateGraceAfterSnooze() async throws {
        check = true
        let o = try await stopEdited(.kept, snoozed: true, offset: 120)
        let store = await openChallenge(o.id)
        await store.completeDisarmChallenge(for: o.id)
        var sessions = persistence.loadWakeCheckSessions()
        sessions[o.id]?.checkAt = .now.addingTimeInterval(-15)
        sessions[o.id]?.deadlineAt = .now.addingTimeInterval(10)
        persistence.saveWakeCheckSessions(sessions)
        persistence.savePendingWakeUpCheckShowConfirmUIIDs([o.id])
        await store.handleAppOpened()
        manager.beforeWrite = { [unowned self] id in
            manager.beforeWrite = nil
            XCTAssertNotEqual(o.id, id)
            try passArmedDate()
            visible = false
            try await ring(o, observed: false)
            try await snooze(o, observed: false)
            failFirstCancel(of: id)
        }
        let d = await store.applyWakeUpCheckGracePeriodIfNeeded(for: o.id)
        XCTAssertNotNil(d)
        XCTAssertNil(persistence.loadWakeCheckSessions()[o.id])
        XCTAssertEqual(Set(manager.requests.keys), [o.id])
    }

    func testReviewConfirmationAfterSnooze() async throws {
        check = true
        let o = try await stopEdited(.kept, snoozed: true, offset: 360)
        let store = await openChallenge(o.id)
        await store.completeDisarmChallenge(for: o.id)
        var sessions = persistence.loadWakeCheckSessions()
        sessions[o.id]?.checkAt = .now.addingTimeInterval(-15)
        sessions[o.id]?.deadlineAt = .now.addingTimeInterval(120)
        persistence.saveWakeCheckSessions(sessions)
        await store.handleAppOpened()
        XCTAssertNotNil(store.wakeUpCheckConfirmationPresentation)
        try passArmedDate()
        try await ring(o, observed: false)
        try await snooze(o, observed: false)
        await store.handleAppOpened()
        XCTAssertNil(store.wakeCheckSessions[o.id])
        XCTAssertNil(store.wakeUpCheckConfirmationPresentation)
        await store.confirmWakeUpCheck(for: o.id)
        XCTAssertNil(store.wakeUpCheckConfirmationPresentation)
    }
}

extension StopWithoutAppTests {
    func testReviewArmedEditDisplayedOff() async throws {
        check = true
        for kind in [AlarmKind.kept, .disposable] {
            let o = try await stopEdited(kind, snoozed: true, offset: 120)
            let store = await openChallenge(o.id)
            await store.completeDisarmChallenge(for: o.id)
            XCTAssertNotNil(manager.requests[o.id])
            let row = try XCTUnwrap(store.regularAlarmPresentations.first)
            XCTAssertTrue(row.alarm.isEnabled)
            XCTAssertFalse(row.isInteractive)
            XCTAssertEqual(row.alarm.trigger, o.alarm.trigger)
            let backup = try XCTUnwrap(store.wakeCheckSessions[o.id]?.separateBackupID)
            try await store.setAlarmEnabled(row.alarm, enabled: false)
            XCTAssertEqual(Set(manager.requests.keys), [backup])
        }
    }

    func testReviewDisableAfterConvertingToWeekly() async throws {
        check = true
        let o = try await stopEdited(.kept, snoozed: true)
        let store = await openChallenge(o.id)
        await store.completeDisarmChallenge(for: o.id)
        let backup = try XCTUnwrap(store.wakeCheckSessions[o.id]?.separateBackupID)
        var draft = AlarmDraft(alarm: try XCTUnwrap(store.alarms.first))
        draft.repeatDays = Set(AlarmWeekday.allCases)
        try await store.updateAlarm(try XCTUnwrap(store.alarms.first), with: draft)
        try await store.setAlarmEnabled(try XCTUnwrap(store.alarms.first), enabled: false)
        XCTAssertNil(manager.requests[backup])
        XCTAssertNil(persistence.loadWakeCheckSessions()[o.id])
        await store.confirmWakeUpCheck(for: o.id)
        XCTAssertFalse(try XCTUnwrap(store.alarms.first).isEnabled)
        XCTAssertTrue(manager.requests.isEmpty, "weekly survives confirmation: \(manager.requests.keys)")
    }
}

extension StopWithoutAppTests {
    func testReviewArmedWidgetDuringTasksAndCheck() async throws {
        tasks = true
        check = true
        let o = try await stopEdited(.disposable, snoozed: true)
        let date = try armedDate()
        let store = await openChallenge(o.id)
        for inCheck in [false, true] {
            if inCheck { await store.completeDisarmChallenge(for: o.id) }
            let now = Date.now
            let snapshot = try persistence.widgetSnapshot(registrations: manager.alarms, now: now)
            XCTAssertEqual(NextRingResolver.rings(in: snapshot, after: now, calendar: .current).map(\.date), [date])
            XCTAssertTrue(try persistence.widgetSnapshot(registrations: manager.alarms, now: date).rings.isEmpty)
        }
    }
}

extension StopWithoutAppTests {
    private func converted() async throws -> Occurrence {
        check = true
        let o = try await stopEdited(.kept, snoozed: true, offset: 180)
        let store = await openChallenge(o.id)
        await store.completeDisarmChallenge(for: o.id)
        let row = try XCTUnwrap(store.regularAlarmPresentations.first)
        let backup = try XCTUnwrap(store.wakeCheckSessions[o.id]?.separateBackupID)
        var draft = AlarmDraft(alarm: row.alarm)
        draft.repeatDays = Set(AlarmWeekday.allCases)
        try await store.updateAlarm(row.alarm, with: draft)
        let newRow = try XCTUnwrap(store.regularAlarmPresentations.first)
        XCTAssertNil(store.wakeCheckSessions[o.id])
        XCTAssertNil(persistence.loadWakeCheckSessions()[o.id])
        XCTAssertNil(manager.requests[backup])
        assertRegistration(o, schedule: .runtimeSchedule(for: newRow.alarm), settings: initialSettings)
        return Occurrence(kind: .repeating, alarm: newRow.alarm, store: store)
    }

    func testRound3ConvertedThenSnoozed() async throws {
        let o = try await converted()
        let store = o.store
        try makeDue(o.id)
        try await ring(o, observed: false)
        let snoozed = try await snooze(o, observed: false)
        var sessions = persistence.loadWakeCheckSessions()
        sessions[o.id]?.checkAt = .now.addingTimeInterval(-1)
        sessions[o.id]?.deadlineAt = .now.addingTimeInterval(175)
        persistence.saveWakeCheckSessions(sessions)
        await store.handleAppOpened()
        if store.wakeUpCheckConfirmationPresentation != nil {
            await store.confirmWakeUpCheck(for: o.id)
        }
        XCTAssertEqual(Set(manager.requests.keys), [o.id])
        XCTAssertEqual(try manager.alarms.first { $0.id == o.id }?.schedule, .fixed(snoozed))
    }

    func testRound3ConvertedThenMoved() async throws {
        let o = try await converted()
        let saved = try await editTime(o, offset: 3600)
        let requests = try manager.alarms
        assertRegistration(o, schedule: .runtimeSchedule(for: saved), settings: initialSettings)
        XCTAssertFalse(requests.contains { $0.schedule == .runtimeSchedule(for: o.alarm) && $0.id == saved.id })
    }

    func testOpenEditorConvertsWhileSeparateBackupIsWritten() async throws {
        check = true
        let o = try await stopEdited(.disposable, snoozed: true)
        let store = await openChallenge(o.id)
        var draft = AlarmDraft(alarm: o.alarm)
        draft.repeatDays = Set(AlarmWeekday.allCases)
        manager.beforeWrite = { [unowned self] id in
            manager.beforeWrite = nil
            XCTAssertNotEqual(id, o.id)
            try await store.updateAlarm(o.alarm, with: draft)
        }
        await store.completeDisarmChallenge(for: o.id)
        XCTAssertNil(manager.beforeWrite)
        XCTAssertNil(persistence.loadWakeCheckSessions()[o.id])
        let saved = try XCTUnwrap(persistence.loadUserAlarms().first)
        XCTAssertTrue(saved.isRepeating)
        XCTAssertEqual(Set(manager.requests.keys), [o.id])
        assertRegistration(o, schedule: .runtimeSchedule(for: saved), settings: initialSettings)
    }
}

extension StopWithoutAppTests {
    func testRound3BridgeDeleteOldRow() async throws {
        let o = try await prepare(.modified, age: 300)
        try await ring(o, observed: false)
        try await snooze(o, observed: false)
        var count = 0
        var swipeRow: UserAlarm?
        manager.beforeWrite = { [unowned self] id in
            count += 1
            if count == 1 { swipeRow = o.store.regularAlarmPresentations.first?.alarm }
            if count == 3 {
                manager.beforeWrite = nil
                o.store.deleteAlarm(try XCTUnwrap(swipeRow))
            }
        }
        try await changeSettings(o)
        XCTAssertEqual(count, 3)
        XCTAssertTrue(persistence.loadUserAlarms().isEmpty)
        XCTAssertTrue(manager.requests.isEmpty, "orphan \(manager.requests.keys)")
    }

    func testRound3BridgeActions() async throws {
        enum Action: CaseIterable { case edit, delete, disable, undo, skip, moveNext, unskip }
        for action in Action.allCases {
            let o = try await prepare(.modified, age: -3600, overrideKind: action == .unskip ? .skipNext : .modifyNext)
            let row = try XCTUnwrap(o.store.regularAlarmPresentations.first).alarm
            var count = 0
            manager.beforeWrite = { [unowned self] _ in
                count += 1
                guard count == 3 else { return }
                manager.beforeWrite = nil
                var draft = AlarmDraft(alarm: row)
                draft.time = .now.addingTimeInterval(7200)
                switch action {
                case .edit: try await o.store.updateAlarm(row, with: draft)
                case .delete: o.store.deleteAlarm(row)
                case .disable: try await o.store.setAlarmEnabled(row, enabled: false)
                case .undo: try await o.store.removeNextOccurrenceOverride(row)
                case .skip: try await o.store.setAlarmEnabled(row, enabled: false, skipNext: true)
                case .moveNext: try await o.store.updateNextAlarmOccurrence(row, with: draft)
                case .unskip: try await o.store.setAlarmEnabled(row, enabled: true)
                }
            }
            try await changeSettings(o)
            XCTAssertEqual(count, 3, "\(action)")
            let saved = persistence.loadUserAlarms().first
            switch action {
            case .skip, .moveNext:
                let ids = try XCTUnwrap(saved?.activeOverride).bridgeAlarmIDs
                XCTAssertEqual(ids.count, SchedulingConstants.bridgeWindowSize)
                XCTAssertEqual(Set(manager.requests.keys), Set(ids), "\(action)")
            case .edit, .undo, .unskip:
                XCTAssertEqual(Set(manager.requests.keys), [row.id], "\(action)")
                XCTAssertEqual(try manager.alarms.first?.schedule, .runtimeSchedule(for: try XCTUnwrap(saved)))
            case .delete, .disable: XCTAssertTrue(manager.requests.isEmpty, "\(action)")
            }
        }
    }
}

extension StopWithoutAppTests {
    func testRound3BridgeCancelFailureDuringSnooze() async throws {
        let o = try await prepare(.modified, age: 300)
        try await ring(o, observed: false)
        try await snooze(o, observed: false)
        let nextID = try XCTUnwrap(o.alarm.activeOverride?.bridgeAlarmIDs[1])
        let next = try XCTUnwrap(references.reference(alarmKitID: nextID)).expectedFireDate
        manager.failCancelIDs = [nextID]
        try await changeSettings(o)
        manager.failCancelIDs = []
        let regs = try manager.alarms
        XCTAssertEqual(regs.filter { $0.schedule == .fixed(next) }.map(\.id), [nextID])
        let saved = try XCTUnwrap(persistence.loadUserAlarms().first)
        XCTAssertTrue(saved.activeOverride?.bridgeAlarmIDs.contains(nextID) == true)
        o.store.deleteAlarm(saved)
        XCTAssertTrue(manager.requests.isEmpty, "orphan \(manager.requests.keys)")
    }

    func testBridgeReplacementWhileReadsFail() async throws {
        let o = try await prepare(.modified, age: -3600)
        let dates = Set(try manager.alarms.compactMap { registration -> Date? in
            if case .fixed(let date) = registration.schedule { return date }
            return nil
        })
        manager.failRead = true
        try await changeSettings(o)
        manager.failRead = false
        let live = try manager.alarms
        let saved = try XCTUnwrap(persistence.loadUserAlarms().first?.activeOverride)
        XCTAssertEqual(Set(live.map(\.id)), Set(saved.bridgeAlarmIDs))
        for date in dates {
            XCTAssertEqual(live.filter { $0.schedule == .fixed(date) }.count, 1)
        }
    }
}

extension StopWithoutAppTests {
    func testRejectedCheckBackupRemainsReachable() async throws {
        enum Recovery: CaseIterable { case delete, sweep, occupied }
        for recovery in Recovery.allCases {
            check = true
            let o = try await stopEdited(.kept, snoozed: true)
            let store = await openChallenge(o.id)
            await store.completeDisarmChallenge(for: o.id)
            let backup = try XCTUnwrap(store.wakeCheckSessions[o.id]?.separateBackupID)
            let occupied = UUID()
            if recovery == .occupied {
                BackstopSlotStore.set(backstopID: occupied, forParent: o.id, defaults: defaults)
            }
            manager.failCancelIDs = [backup]
            let before = manager.calls.count
            await store.confirmWakeUpCheck(for: o.id)
            XCTAssertEqual(manager.calls.dropFirst(before).filter { $0 == .cancel(backup) }.count, 2)
            XCTAssertNotNil(manager.requests[backup])
            XCTAssertEqual(BackstopSlotStore.backstopID(forParent: o.id, defaults: defaults),
                           recovery == .occupied ? occupied : backup)
            if recovery == .sweep {
                await store.handleAppOpened()
                XCTAssertEqual(BackstopSlotStore.backstopID(forParent: o.id, defaults: defaults), backup)
            }
            manager.failCancelIDs = []
            switch recovery {
            case .occupied: continue
            case .delete:
                store.deleteAlarm(o.alarm)
                XCTAssertTrue(manager.requests.isEmpty)
            case .sweep:
                await store.handleAppOpened()
                XCTAssertEqual(Set(manager.requests.keys), [o.id])
            }
            XCTAssertNil(BackstopSlotStore.backstopID(forParent: o.id, defaults: defaults))
        }
    }
}
