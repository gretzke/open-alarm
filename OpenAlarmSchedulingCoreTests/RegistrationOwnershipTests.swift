import XCTest
@testable import OpenAlarmSchedulingCore

extension StopWithoutAppTests {
    func testRound4LaterWeeklyRingSingleReadFailure() async throws {
        // This daily registration has carried over from yesterday without a new reference.
        let o = try await prepare(.repeating, age: 24 * 3600 + 60)
        try await ring(o)
        XCTAssertEqual(o.store.runtimePhases[o.id], .alerting(alarmKitID: o.id))
        let start = manager.calls.count
        let reads = manager.readCount
        manager.failNextRead = true
        try await changeSettings(o)
        XCTAssertEqual(manager.readCount - reads, 2)
        XCTAssertTrue(manager.alerting.contains(o.id), "Alarm silenced by defaults: \(manager.calls.dropFirst(start))")
    }

    func testLaterWeeklyRingSurvivesSettingsWithFailedReads() async throws {
        // Two failed reads, then an outage for the whole settings change.
        for outage in [false, true] {
            let o = try await prepare(.repeating, age: 24 * 3600 + 60)
            try await ring(o)
            XCTAssertEqual(o.store.runtimePhases[o.id], .alerting(alarmKitID: o.id))
            let start = manager.calls.count
            manager.failRead = outage
            manager.failReadCount = outage ? 0 : 2
            try await changeSettings(o)
            manager.failRead = false
            XCTAssertEqual(manager.failReadCount, 0)
            XCTAssertEqual(manager.calls.count, start)
            XCTAssertTrue(manager.alerting.contains(o.id))
            XCTAssertTrue(try XCTUnwrap(persistence.loadUserAlarms().first).changedWhileRunning)
        }
    }

    func testBridgeRebuildKeepsObservedRingOfAnotherAlarm() async throws {
        let o = try await prepare(.repeating, age: 24 * 3600 + 60)
        try XCTSkipIf(o.alarm.hour == 0 && o.alarm.minute == 0, "Need a time before this alarm")
        var earlier = UserAlarm(trigger: .time(hour: 0, minute: 0),
                                recurrence: .weekly(AlarmWeekday.allCases), deleteAfterUse: false)
        let plan = BridgeDateCalculator.bridgeDates(hour: 0, minute: 0, repeatDays: earlier.repeatDays,
            overrideKind: .modifyNext, modifiedTime: (0, 5), referenceDate: .now)
        let ids = plan.bridgeDates.map { _ in UUID() }
        earlier.nextTriggerOverrideDate = plan.bridgeDates[0]
        earlier.activeOverride = OverrideState(kind: .modifyNext, bridgeAlarmIDs: ids,
                                               restoreAnchorDate: plan.restoreAnchorDate)
        for (id, date) in zip(ids, plan.bridgeDates) {
            try await register(earlier, id: id, date: date, schedule: .fixed(date), settings: initialSettings)
        }
        persistence.saveUserAlarms([earlier, o.alarm])
        try await ring(o)
        XCTAssertEqual(o.store.alarms.map(\.id), [earlier.id, o.id])
        XCTAssertEqual(o.store.runtimePhases[o.id], .alerting(alarmKitID: o.id))
        manager.failRead = true
        defer { manager.failRead = false }
        let start = manager.calls.count
        try await changeSettings(o)
        XCTAssertTrue(manager.alerting.contains(o.id), "Alarm silenced: \(manager.calls.dropFirst(start).suffix(3))")
    }

    func testRound4LegacyUpgradeDuringReadOutage() async throws {
        let o = try await prepare(.repeating)
        try await ring(o, observed: false)
        let date = try await snooze(o, observed: false)
        // The build 114-116 reference did not include isSnooze.
        let ref = try XCTUnwrap(references.reference(alarmKitID: o.id))
        references.record(AlertReference(expectedFireDate: date, ringtoneID: ref.ringtoneID, parentAlarmID: o.id), alarmKitID: o.id)
        manager.failRead = true
        let store = launchStore()
        await store.handleAppOpened()
        try await changeSettings(Occurrence(kind: .repeating, alarm: o.alarm, store: store))
        manager.failRead = false
        XCTAssertEqual(try manager.alarms.first { $0.id == o.id }?.schedule, .fixed(date))
    }
}

extension StopWithoutAppTests {
    func failFirstCancel(of target: UUID) {
        manager.onCancel = { [unowned self] id in
            guard id == target else { return }
            if manager.failCancelIDs.remove(id) != nil { manager.onCancel = nil }
            else { manager.failCancelIDs.insert(id) }
        }
    }

    func testRound4OneFailedCancelBackupAfterDelete() async throws {
        for convert in [false, true] {
            check = true
            visible = false
            let o = try await prepare(.kept)
            try await ring(o, observed: false)
            try await snooze(o, observed: false)
            var draft = AlarmDraft(alarm: try XCTUnwrap(persistence.loadUserAlarms().first))
            draft.time = .now.addingTimeInterval(3600)
            try await o.store.updateAlarm(o.alarm, with: draft)
            try await ring(o, observed: false)
            try await performStopIntent(o.id)
            let store = await openChallenge(o.id)
            await store.completeDisarmChallenge(for: o.id)
            let backup = try XCTUnwrap(manager.requests.first { if case .wakeCheckBackup = $0.value { true } else { false } }?.key)
            failFirstCancel(of: backup)
            let start = manager.calls.count
            if convert {
                draft.repeatDays = Set(AlarmWeekday.allCases)
                try await store.updateAlarm(o.alarm, with: draft)
            } else {
                await store.confirmWakeUpCheck(for: o.id)
            }
            XCTAssertEqual(manager.calls.dropFirst(start).filter { $0 == .cancel(backup) }.count, 2)
            XCTAssertNil(manager.requests[backup])
            let row = try XCTUnwrap(store.regularAlarmPresentations.first)
            XCTAssertTrue(row.isInteractive)
            store.deleteAlarm(row.alarm)
            XCTAssertTrue(persistence.loadUserAlarms().isEmpty)
            XCTAssertTrue(manager.requests.isEmpty, "Orphan backup after delete. Convert = \(convert), \(manager.requests.keys)")
        }
    }
}

extension StopWithoutAppTests {
    func testRound4BothBridgeCancellationsFail() async throws {
        enum Action: CaseIterable { case reopen, delete, disable, edit, undo }
        for action in Action.allCases {
            let o = try await prepare(.modified, age: 300)
            try await ring(o, observed: false)
            try await snooze(o, observed: false)
            let nextID = try XCTUnwrap(o.alarm.activeOverride?.bridgeAlarmIDs[1])
            let next = try XCTUnwrap(references.reference(alarmKitID: nextID)).expectedFireDate
            manager.beforeWrite = { [unowned self] id in
                manager.beforeWrite = nil
                manager.failCancelIDs = [nextID, id]
            }
            try await changeSettings(o)
            let rejected = manager.failCancelIDs
            XCTAssertEqual(rejected.count, 2)
            let saved = try XCTUnwrap(persistence.loadUserAlarms().first)
            XCTAssertTrue(rejected.isSubset(of: try XCTUnwrap(saved.activeOverride).bridgeAlarmIDs))
            XCTAssertEqual(try manager.alarms.filter { $0.schedule == .fixed(next) }.count, 2)
            if action == .reopen {
                try await changeSettings(o)
                let stored = try XCTUnwrap(persistence.loadUserAlarms().first?.activeOverride)
                XCTAssertTrue(rejected.isSubset(of: stored.bridgeAlarmIDs))
            }
            manager.failCancelIDs = []
            switch action {
            case .reopen:
                await o.store.handleAppOpened()
                let ids = try XCTUnwrap(persistence.loadUserAlarms().first?.activeOverride).bridgeAlarmIDs
                XCTAssertEqual(Set(manager.requests.keys), Set(ids))
                XCTAssertEqual(try manager.alarms.filter { $0.schedule == .fixed(next) }.count, 1)
                o.store.deleteAlarm(saved)
            case .delete: o.store.deleteAlarm(saved)
            case .disable: try await o.store.setAlarmEnabled(saved, enabled: false)
            case .edit: try await o.store.updateAlarm(saved, with: AlarmDraft(alarm: saved))
            case .undo: try await o.store.removeNextOccurrenceOverride(saved)
            }
            XCTAssertEqual(Set(manager.requests.keys), [.disable, .edit, .undo].contains(action) ? [o.id] : [], "\(action)")
        }
    }

    func testDuplicateCleanupProtectsActiveBridges() async throws {
        enum State: CaseIterable { case ringing, snooze, pending, cannotCancel }
        for state in State.allCases {
            let o = try await prepare(.modified, age: -3600)
            var saved = o.alarm
            let id = o.id, duplicate = UUID()
            var ref = try XCTUnwrap(references.reference(alarmKitID: id))
            try await register(saved, id: duplicate, date: ref.expectedFireDate,
                               schedule: .fixed(ref.expectedFireDate), settings: initialSettings)
            saved.activeOverride?.bridgeAlarmIDs.append(duplicate)
            persistence.saveUserAlarms([saved])
            switch state {
            case .ringing: manager.alerting.insert(id)
            case .snooze:
                ref.isSnooze = true
                references.record(ref, alarmKitID: id)
            case .pending: persistence.savePendingDisarmAlarmIDs([id])
            case .cannotCancel: manager.failCancelIDs = [id, duplicate]
            }
            let start = manager.calls.count
            let store = launchStore()
            await store.handleAppOpened()
            if state != .cannotCancel {
                XCTAssertFalse(manager.calls.dropFirst(start).contains(.cancel(id)))
                XCTAssertFalse(manager.calls.dropFirst(start).contains(.stop(id)))
            }
            let ids = try XCTUnwrap(persistence.loadUserAlarms().first?.activeOverride).bridgeAlarmIDs
            XCTAssertTrue(ids.contains(id))
            XCTAssertEqual(Set(manager.requests.keys), Set(ids))
            manager.failCancelIDs = []
        }
    }

    func testRound4TerminationBetweenWriteAndCancel() async throws {
        let o = try await prepare(.modified, age: 300)
        try await ring(o, observed: false)
        try await snooze(o, observed: false)
        let nextID = try XCTUnwrap(o.alarm.activeOverride?.bridgeAlarmIDs[1])
        let next = try XCTUnwrap(references.reference(alarmKitID: nextID)).expectedFireDate
        var liveAtExit: FinishAlarmManager?
        var savedAtExit: [String: Any]?
        // The schedule has returned. Stop on a nonalerting old bridge leaves it registered.
        manager.onCancel = { [unowned self] id in
            guard id == nextID else { return }
            liveAtExit = manager.copyForAppOpen()
            savedAtExit = defaults.persistentDomain(forName: suite)
        }
        try await changeSettings(o)
        manager.onCancel = nil
        defaults.setPersistentDomain(try XCTUnwrap(savedAtExit), forName: suite)
        manager.resetRegistrations()
        for (id, request) in try XCTUnwrap(liveAtExit).requests {
            try await manager.schedule(id: id, configuration: request)
        }
        XCTAssertEqual(try manager.alarms.filter { $0.schedule == .fixed(next) }.count, 2)
        let relaunched = launchStore()
        XCTAssertEqual(try manager.alarms.filter { $0.schedule == .fixed(next) }.count, 1)
        await relaunched.handleAppOpened()
        try makeDue(o.id)
        try await ring(o, observed: false)
        try await performStopIntent(o.id)
        let regs = try manager.alarms
        XCTAssertEqual(regs.filter { $0.schedule == .fixed(next) }.count, 1)
    }
}

extension StopWithoutAppTests {
    func testRound5EditAfterUnansweredBeforeUpdate() async throws {
        let o = try await prepare(.kept, age: 1200)
        try await ring(o)
        var draft = AlarmDraft(alarm: o.alarm)
        draft.time = .now.addingTimeInterval(3600)
        // The system stops reporting this alarm before the store receives that update.
        manager.expireUnansweredOneShot(o.id)
        XCTAssertEqual(o.store.runtimePhases[o.id], .alerting(alarmKitID: o.id))
        manager.failNextRead = true
        try await o.store.updateAlarm(o.alarm, with: draft)
        XCTAssertFalse(manager.failNextRead)
        await o.store.handleAppOpened()
        let store = launchStore()
        await store.handleAppOpened()
        let saved = try XCTUnwrap(store.alarms.first)
        XCTAssertTrue(saved.isEnabled)
        XCTAssertNotEqual(o.alarm.trigger, saved.trigger)
        XCTAssertEqual(try manager.alarms.first { $0.id == o.id }?.schedule, .runtimeSchedule(for: saved))
    }

    func testStaleRingEndedOutsideIntents() async throws {
        for kind in [AlarmKind.repeating, .kept] {
            let o = try await prepare(kind, age: 24 * 3600 + 60)
            try await ring(o)
            manager.alerting.remove(o.id)
            manager.failRead = true
            o.store.rebuildRuntimePhases()
            XCTAssertNil(o.store.runtimePhases[o.id])
            var draft = AlarmDraft(alarm: o.alarm)
            draft.time = o.alarm.isRepeating ? weeklyEditTime() : .now.addingTimeInterval(7200)
            try await o.store.updateAlarm(o.alarm, with: draft)
            manager.failRead = false
            await o.store.handleAppOpened()
            let saved = try XCTUnwrap(persistence.loadUserAlarms().first)
            XCTAssertFalse(saved.changedWhileRunning)
            XCTAssertNotEqual(o.alarm.trigger, saved.trigger)
            assertRegistration(o, schedule: .runtimeSchedule(for: saved), settings: initialSettings)
        }
    }
}

extension StopWithoutAppTests {
    func testRound5NearSiblingDuringInitialReadOutage() async throws {
        let o = try await prepare(.modified, age: 300)
        // Yesterday's occurrence was moved to five minutes ago. Today's regular one is still ahead.
        let cal = Calendar.autoupdatingCurrent
        let now = Date.now
        let next = try XCTUnwrap(cal.dateInterval(of: .minute, for: now.addingTimeInterval(1200))?.start)
        let fired = try XCTUnwrap(o.alarm.nextTriggerOverrideDate)
        var alarm = o.alarm
        alarm.trigger = .time(hour: cal.component(.hour, from: next), minute: cal.component(.minute, from: next))
        alarm.activeOverride?.restoreAnchorDate = fired
        let ids = try XCTUnwrap(alarm.activeOverride?.bridgeAlarmIDs)
        for (i, id) in ids.dropFirst().enumerated() {
            let date = try XCTUnwrap(cal.date(byAdding: .day, value: i, to: next))
            try await register(alarm, id: id, date: date, schedule: .fixed(date), settings: initialSettings)
        }
        persistence.saveUserAlarms([alarm])
        let ringStore = launchStore()
        let active = Occurrence(kind: .modified, alarm: alarm, store: ringStore)
        try await ring(active, observed: false)
        _ = try await snooze(active, observed: false)
        manager.failRead = true
        let reopened = launchStore()
        await reopened.handleAppOpened()
        try await changeSettings(Occurrence(kind: .modified, alarm: alarm, store: reopened))
        manager.failRead = false
        try makeDue(active.id)
        try await ring(active, observed: false)
        try await performStopIntent(active.id)
        XCTAssertEqual(try manager.alarms.filter { $0.schedule == .fixed(next) }.map(\.id), [ids[1]])
        assertRegistration(active, schedule: .fixed(next), settings: initialSettings, id: ids[1])
    }

    func testDuplicateKeptAfterBothCancelsFail() async throws {
        let o = try await prepare(.modified, age: -3600)
        let oldIDs = Set(try XCTUnwrap(o.alarm.activeOverride).bridgeAlarmIDs)
        manager.onCancel = { [unowned self] id in manager.failCancelIDs.insert(id) }
        try await changeSettings(o)
        manager.onCancel = nil
        manager.failCancelIDs = []
        let replacements = Set(manager.requests.keys).subtracting(oldIDs)
        XCTAssertEqual(replacements.count, oldIDs.count)
        await o.store.handleAppOpened()
        let ids = try XCTUnwrap(persistence.loadUserAlarms().first?.activeOverride).bridgeAlarmIDs
        XCTAssertEqual(Set(manager.requests.keys), Set(ids))
        XCTAssertEqual(Set(ids), replacements)
        for id in ids {
            let date = try XCTUnwrap(references.reference(alarmKitID: id)).expectedFireDate
            assertRegistration(o, schedule: .fixed(date), settings: effectiveDefaults(o), id: id)
        }
    }
}
