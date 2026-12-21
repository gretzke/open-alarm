import XCTest

@testable import OpenAlarmSchedulingCore

@MainActor
final class ReviewRegressionTests: ActiveOccurrenceTestCase {
    private func failSnooze(_ o: Occurrence) async throws {
        try await ring(o, observed: false)
        let fired = references.reference(alarmKitID: o.id)
        manager.failScheduleID = o.id
        defer { manager.failScheduleID = nil }
        do {
            try await snooze(o)
            XCTFail("Expected snooze to fail")
        } catch { XCTAssertEqual((error as NSError).code, 43) }
        let repeatingBridge = o.id != o.alarm.id && persistence.loadUserAlarms().first?.isRepeating == true
        XCTAssertEqual(references.reference(alarmKitID: o.id), repeatingBridge ? fired : nil)
    }

    private func changeNext(_ o: Occurrence, skip: Bool) async throws {
        if skip {
            try await o.store.setAlarmEnabled(o.alarm, enabled: false, skipNext: true)
        } else {
            var draft = AlarmDraft(alarm: o.alarm)
            draft.time = .now.addingTimeInterval(7200)
            try await o.store.updateNextAlarmOccurrence(o.alarm, with: draft)
        }
    }

    func testReadFailureDuringRingEdit() async throws {
        for kind in [AlarmKind.repeating, .modified, .kept] {
            let o = try await prepare(kind)
            try await ring(o, observed: false)
            manager.failRead = true
            var draft = AlarmDraft(alarm: o.alarm)
            draft.time = .now.addingTimeInterval(7200)
            try await o.store.updateAlarm(o.alarm, with: draft)
            XCTAssertTrue(manager.alerting.contains(o.id), "\(kind)")
            XCTAssertEqual(Set(manager.requests.keys), [o.id])
            guard manager.alerting.contains(o.id) else { continue }
            manager.failRead = false
            try await stopForTasks(o)
            await o.store.completeDisarmChallenge(for: o.alarm.id)
            await o.store.confirmWakeUpCheck(for: o.alarm.id)
            let edited = try XCTUnwrap(o.store.alarms.first)
            assertRegistration(o, schedule: .runtimeSchedule(for: edited), settings: initialSettings, id: edited.id)
        }
    }

    func testFailedBridgeSnoozeThenEarlierEdit() async throws {
        let o = try await prepare(.modified)
        try await failSnooze(o)
        await o.store.handleAppOpened()
        var draft = AlarmDraft(alarm: o.alarm)
        draft.time = .now.addingTimeInterval(-3600)
        try await o.store.updateAlarm(o.alarm, with: draft)
        XCTAssertEqual(o.store.disarmPresentation?.id, o.alarm.id)
        await o.store.completeDisarmChallenge(for: o.alarm.id)
        await o.store.confirmWakeUpCheck(for: o.alarm.id)
        let edited = try XCTUnwrap(o.store.alarms.first)
        XCTAssertEqual(Set(manager.requests.keys), [edited.id])
        assertRegistration(o, schedule: .runtimeSchedule(for: edited), settings: initialSettings, id: edited.id)
    }

    func testFailedReadRetainsOnlySnoozedBridge() async throws {
        for skip in [true, false] {
            let o = try await prepare(.modified)
            try await ring(o)
            let date = try await snooze(o)
            manager.failRead = true
            try await changeNext(o, skip: skip)
            let ids = try XCTUnwrap(o.store.alarms.first?.activeOverride).bridgeAlarmIDs
            XCTAssertEqual(ids.count, SchedulingConstants.bridgeWindowSize + 1)
            XCTAssertEqual(Set(manager.requests.keys), Set(ids))
            XCTAssertEqual(Set(ids).intersection(try XCTUnwrap(o.alarm.activeOverride).bridgeAlarmIDs), [o.id])
            assertRegistration(o, schedule: .fixed(date), settings: initialSettings)
        }
    }

    func testStaleCountAllowsEditAndSettings() async throws {
        let o = try await prepare(.repeating, age: -3600)
        var alarm = o.alarm
        alarm.snoozeCount = 1
        persistence.saveUserAlarms([alarm])
        let store = launchStore()
        var draft = AlarmDraft(alarm: alarm)
        draft.time = .now.addingTimeInterval(1800)
        try await store.updateAlarm(alarm, with: draft)
        let edited = try XCTUnwrap(store.alarms.first)
        assertRegistration(o, schedule: .runtimeSchedule(for: edited), settings: initialSettings)
        try await changeSettings(Occurrence(kind: .repeating, alarm: edited, store: store))
        assertRegistration(o, schedule: .runtimeSchedule(for: edited), settings: store.defaultSharedSettings)
    }

    func testFutureSettingsDuringReadFailure() async throws {
        let o = try await prepare(.repeating, age: -3600)
        manager.failRead = true
        try await changeSettings(o)
        manager.failRead = false
        await o.store.handleAppOpened()
        assertRegistration(o, schedule: .runtimeSchedule(for: o.alarm), settings: effectiveDefaults(o))
    }

    func testSkippedAlarmUsesChangedDefaults() async throws {
        let o = try await prepare(.repeating, age: -3600)
        try await changeNext(o, skip: true)
        try await changeSettings(o)
        try assertFutureBridges(o)
    }

    private func assertFutureBridges(_ o: Occurrence) throws {
        let override = try XCTUnwrap(o.store.alarms.first?.activeOverride)
        XCTAssertEqual(override.bridgeAlarmIDs.count, SchedulingConstants.bridgeWindowSize)
        XCTAssertEqual(Set(manager.requests.keys), Set(override.bridgeAlarmIDs))
        for id in override.bridgeAlarmIDs {
            let date = try XCTUnwrap(references.reference(alarmKitID: id)).expectedFireDate
            XCTAssertGreaterThan(date, .now)
            assertRegistration(o, schedule: .fixed(date), settings: effectiveDefaults(o), id: id)
        }
    }
}

extension ReviewRegressionTests {
    func testBuild114And115CheckWithOverride() async throws {
        // Both builds wrote the same session flag for skip and next-time edits.
        for skip in [true, false] {
            let o = try await prepare(.repeating)
            try await startCheck(o.store, o.id)
            try await changeNext(o, skip: skip)
            let previous = try XCTUnwrap(o.store.alarms.first)
            let key = "OPENALARM_USER_ALARMS_V1"
            let data = try XCTUnwrap(defaults.data(forKey: key))
            var records = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [[String: Any]])
            records[0].removeValue(forKey: "changedWhileRunning")
            defaults.set(try JSONSerialization.data(withJSONObject: records), forKey: key)
            var sessions = persistence.loadWakeCheckSessions()
            sessions[o.id]?.modifiedDuringSession = true
            persistence.saveWakeCheckSessions(sessions)
            let store = launchStore()
            XCTAssertFalse(try XCTUnwrap(store.alarms.first).changedWhileRunning)
            await store.confirmWakeUpCheck(for: o.id)
            let saved = try XCTUnwrap(persistence.loadUserAlarms().first)
            XCTAssertEqual(saved.isSkippingNext, skip)
            XCTAssertEqual(saved.activeOverride?.kind, previous.activeOverride?.kind)
            XCTAssertEqual(saved.activeOverride?.restoreAnchorDate, previous.activeOverride?.restoreAnchorDate)
            XCTAssertEqual(saved.nextTriggerOverrideDate, previous.nextTriggerOverrideDate)
            try assertFutureBridges(Occurrence(kind: .repeating, alarm: saved, store: store))
        }
    }
}

extension ReviewRegressionTests {
    func testBridgeConvertedToOneTimeAfterFailedSecondSnooze() async throws {
        let o = try await prepare(.modified)
        try await ring(o)
        try await snooze(o)
        var draft = AlarmDraft(alarm: o.alarm)
        draft.repeatDays = []
        draft.time = .now.addingTimeInterval(7200)
        try await o.store.updateAlarm(o.alarm, with: draft)
        try await failSnooze(o)
        try await changeSettings(o)
        let edited = try XCTUnwrap(o.store.alarms.first)
        XCTAssertFalse(edited.isRepeating)
        XCTAssertNil(edited.activeOverride)
        XCTAssertEqual(Set(manager.requests.keys), [edited.id])
        assertRegistration(o, schedule: .runtimeSchedule(for: edited), settings: effectiveDefaults(o), id: edited.id)
    }
}

extension ReviewRegressionTests {
    func testOffOrDeleteDuringRegistration() async throws {
        enum Write: CaseIterable { case bridge, retry, settings, bridgeSettings }
        for write in Write.allCases {
            for delete in [false, true] {
                let o = try await prepare(.repeating, age: -3600)
                if write == .bridgeSettings { try await changeNext(o, skip: false) }
                let before = manager.calls.count
                manager.holdNextSchedule = true
                manager.failNextSchedule = write == .retry
                manager.onHold = { [unowned self] in
                    Task { @MainActor in
                        defer { self.manager.releaseSchedule() }
                        do {
                            let alarm = try XCTUnwrap(o.store.alarms.first)
                            if delete {
                                o.store.deleteAlarm(alarm)
                            } else {
                                try await o.store.setAlarmEnabled(alarm, enabled: false, skipNext: false)
                            }
                        } catch { XCTFail("\(error)") }
                    }
                }
                if write == .settings || write == .bridgeSettings {
                    try await changeSettings(o)
                } else {
                    try await changeNext(o, skip: false)
                }
                manager.onHold = nil
                XCTAssertFalse(manager.holdNextSchedule)
                XCTAssertTrue(manager.requests.isEmpty, "\(write), delete \(delete)")
                let scheduled = manager.calls.dropFirst(before).filter { if case .schedule = $0 { true } else { false } }
                XCTAssertEqual(scheduled.count, write == .retry ? 2 : 1)
            }
        }
    }
}

extension ReviewRegressionTests {
    func testNewOverrideReplacesSuspendedRegistration() async throws {
        for bridge in [true, false] {
            let o = try await prepare(.repeating, age: -3600)
            manager.holdNextSchedule = true
            manager.onHold = { [unowned self] in
                Task { @MainActor in
                    defer { self.manager.releaseSchedule() }
                    do { try await self.changeNext(o, skip: true) } catch { XCTFail("\(error)") }
                }
            }
            if bridge {
                try await changeNext(o, skip: false)
            } else {
                try await changeSettings(o)
            }
            manager.onHold = nil
            XCTAssertTrue(try XCTUnwrap(o.store.alarms.first).isSkippingNext)
            try assertFutureBridges(o)
        }
    }
}

extension ReviewRegressionTests {
    func testDefaultsChangeAfterOverrideDuringCheckOrSnooze() async throws {
        for skip in [false, true] {
            for check in [false, true] {
                let o = try await prepare(.repeating)
                try await ring(o)
                if check {
                    try await stopForTasks(o)
                    await o.store.completeDisarmChallenge(for: o.id)
                } else {
                    try await snooze(o)
                }
                try await changeNext(o, skip: skip)
                try await changeSettings(o)
                if check {
                    await o.store.confirmWakeUpCheck(for: o.id)
                } else {
                    try await changeSettings(o, .disable)
                    try await ring(o, observed: false)
                    try await stopForTasks(o)
                    await o.store.completeDisarmChallenge(for: o.id)
                }
                XCTAssertNil(o.store.wakeCheckSessions[o.id])
                try assertFutureBridges(o)
            }
        }
    }
}

extension ReviewRegressionTests {
    func testFutureBridgesGetFreshSnoozeLimit() async throws {
        let o = try await prepare(.repeating)
        var settings = initialSettings
        settings.maxSnoozes = 1
        o.store.updateDefaultSharedSettings(settings)
        await o.store.settingsRescheduleTask?.value
        try await ring(o)
        try await snooze(o)
        try await changeNext(o, skip: false)
        XCTAssertEqual(persistence.loadUserAlarms().first?.snoozeCount, 1)
        for id in try XCTUnwrap(o.store.alarms.first?.activeOverride).bridgeAlarmIDs {
            guard case .bridge(let alarm, _, _, let config, _) = manager.requests[id] else {
                return XCTFail("Missing bridge")
            }
            XCTAssertTrue(config.canSnoozeAgain(currentCount: alarm.snoozeCount))
        }
    }
}

extension ReviewRegressionTests {
    func testPendingChallengeSurvivesFailedReadAfterChecksDisabled() async throws {
        let o = try await prepare(.kept)
        try await startCheck(o.store, o.id)
        try await changeSettings(o, .disable)
        try ringAndStop(o.id)
        await o.store.handleAppOpened()
        XCTAssertEqual(o.store.disarmPresentation?.id, o.id)
        manager.failRead = true
        await o.store.handleAppOpened()
        XCTAssertEqual(o.store.runtimePhases[o.id], .awaitingDisarmChallenge(alarmKitID: o.id))
        await o.store.completeDisarmChallenge(for: o.id)
        assertOutcome(.off, o.store, o.id)
    }
}

extension ReviewRegressionTests {
    func testDuplicateChallengeCompletionDoesNotRestartCheck() async throws {
        let o = try await prepare(.repeating)
        try await startCheck(o.store, o.id)
        let session = try XCTUnwrap(o.store.wakeCheckSessions[o.id])
        let calls = manager.calls
        await o.store.completeDisarmChallenge(for: o.id)
        XCTAssertEqual(o.store.wakeCheckSessions[o.id], session)
        XCTAssertEqual(manager.calls, calls)
    }
}

extension ReviewRegressionTests {
    func testReplacementConsumesOneTimeEditAfterFailedSnooze() async throws {
        let o = try await prepare(.kept)
        try await ring(o)
        try await snooze(o)
        var draft = AlarmDraft(alarm: o.alarm)
        draft.time = .now.addingTimeInterval(7200)
        try await o.store.updateAlarm(o.alarm, with: draft)
        try await failSnooze(o)
        try await changeSettings(o)
        let edited = try XCTUnwrap(o.store.alarms.first)
        XCTAssertFalse(edited.changedWhileRunning)
        assertRegistration(o, schedule: .runtimeSchedule(for: edited), settings: effectiveDefaults(o))
        try await ring(o)
        try await stopForTasks(o)
        await o.store.completeDisarmChallenge(for: o.id)
        await o.store.confirmWakeUpCheck(for: o.id)
        assertOutcome(.off, o.store, o.id)
    }
}

extension ReviewRegressionTests {
    func testRestoreConsumesOneTimeEditAfterFailedBridgeSnooze() async throws {
        let o = try await prepare(.modified, age: 180)
        try await ring(o)
        try await snooze(o)
        var draft = AlarmDraft(alarm: o.alarm)
        draft.repeatDays = []
        draft.time = .now.addingTimeInterval(7200)
        try await o.store.updateAlarm(o.alarm, with: draft)
        try await failSnooze(o)
        await o.store.handleAppOpened()
        let edited = try XCTUnwrap(o.store.alarms.first)
        XCTAssertFalse(edited.changedWhileRunning)
        XCTAssertNil(edited.activeOverride)
        assertRegistration(o, schedule: .runtimeSchedule(for: edited), settings: initialSettings, id: edited.id)
        let next = Occurrence(kind: .kept, alarm: edited, store: o.store)
        try await ring(next)
        try await stopForTasks(next)
        await o.store.completeDisarmChallenge(for: edited.id)
        await o.store.confirmWakeUpCheck(for: edited.id)
        assertOutcome(.off, o.store, edited.id)
    }
}
