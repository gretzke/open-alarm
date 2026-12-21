import XCTest

@testable import OpenAlarmSchedulingCore

@MainActor
final class AlarmDiagnosticsTests: WakeCheckFinishTestCase {
    private var entries: [String] { IntentDiagnostics.entries(defaults: defaults) }

    func testStoredAlarmLinesIncludeHiddenAlarmWithoutPrivateFields() async throws {
        var kept = makeAlarm(.kept, hour: 7)
        kept.isEnabled = false
        let repeating = makeAlarm(.repeating)
        let nap = makeAlarm(.nap)
        var hidden = makeAlarm(.disposable)
        hidden.name = "Private title"
        let store = try await makeStore([kept, repeating, nap, hidden])
        try await startCheck(store, hidden.id)
        XCTAssertFalse(store.regularAlarms.contains { $0.id == hidden.id })

        let lines = store.storedAlarmDiagnostics
        XCTAssertEqual(lines.count, 4)
        for (alarm, fields) in [
            (kept, "enabled=false recurrence=one-time time=07:00 deleteAfterUse=false"),
            (repeating, "enabled=true recurrence=repeating days=2,6 time=11:00 deleteAfterUse=false"),
            (nap, "enabled=true recurrence=one-time time=\(try XCTUnwrap(nap.fixedTriggerDate).ISO8601Format()) deleteAfterUse=true"),
            (hidden, "enabled=true recurrence=one-time time=11:00 deleteAfterUse=true")
        ] {
            XCTAssertTrue(lines.contains("id=\(alarm.id) createdAt=\(alarm.createdAt.ISO8601Format()) \(fields)"))
        }
        await store.confirmWakeUpCheck(for: hidden.id)
        for text in [hidden.name, "mug", "scanObject", store.defaultSharedSettings.ringtoneID] {
            XCTAssertFalse((lines + entries).contains { $0.contains(text) })
        }
        XCTAssertTrue(entries.contains { $0.contains("Alarm schedule id=\(hidden.id) reason=wake-check-backup at=") })
        XCTAssertTrue(entries.contains { $0.hasSuffix("Alarm cancel id=\(hidden.id) reason=wake-check-confirmed result=ok") })
        XCTAssertTrue(entries.contains { $0.hasSuffix("Alarm delete id=\(hidden.id) reason=wake-check-ended result=ok") })
    }

    func testCancelFailureStillSchedulesAndSettingsReplacementUsesOneLine() async throws {
        let alarm = makeAlarm(.kept)
        let store = try await makeStore([alarm])
        manager.failCancelIDs = [alarm.id]
        try await store.updateAlarm(alarm, with: AlarmDraft(alarm: alarm))
        XCTAssertTrue(entries.contains {
            $0.hasSuffix("Alarm cancel id=\(alarm.id) reason=updated result=error(FinishTests:42)")
        })
        XCTAssertTrue(entries.contains { $0.hasSuffix("Alarm schedule id=\(alarm.id) reason=updated at=11:00 result=ok") })
        IntentDiagnostics.clear(defaults: defaults)
        await removePhoto(store)
        XCTAssertEqual(entries.count, 1)
        XCTAssertTrue(try XCTUnwrap(entries.first).hasSuffix(
            "Alarm schedule id=\(alarm.id) reason=settings-changed at=11:00 result=ok replaced=error(FinishTests:42)"
        ))
        XCTAssertEqual(Array(manager.calls.suffix(3)), [.stop(alarm.id), .cancel(alarm.id), .schedule(alarm.id)])
    }

    private func changeDefaults(_ store: AlarmStore) async {
        var settings = store.defaultSharedSettings
        settings.snoozeEnabled.toggle()
        store.updateDefaultSharedSettings(settings)
        await store.settingsRescheduleTask?.value
    }

    func testRapidSettingsChangesLimitSuccessfulLogLinesPerAlarm() async throws {
        try await checkRapidSettingsChanges(cancelFails: false)
    }

    func testRapidSettingsChangesLimitRepeatedCancelFailuresPerAlarm() async throws {
        try await checkRapidSettingsChanges(cancelFails: true)
    }

    private func checkRapidSettingsChanges(cancelFails: Bool) async throws {
        let alarms = [makeAlarm(.kept, hour: 7), makeAlarm(.repeating)]
        let store = try await makeStore(alarms)
        if cancelFails { manager.failCancelIDs = Set(alarms.map(\.id)) }
        IntentDiagnostics.log("Earlier schedule", defaults: defaults)
        let start = manager.calls.count
        let expected: [FinishAlarmManager.Call] = alarms.flatMap { [.stop($0.id), .cancel($0.id), .schedule($0.id)] }
        for _ in 0..<151 { await changeDefaults(store) }

        XCTAssertEqual(Array(manager.calls.dropFirst(start)), Array(repeating: expected, count: 151).flatMap { $0 })
        XCTAssertTrue(entries.first?.hasSuffix("Earlier schedule") == true)
        for alarm in alarms {
            let lines = entries.filter { $0.contains("id=\(alarm.id) reason=settings-changed ") }
            XCTAssertEqual(lines.count, 1)
            let cancelResult = cancelFails ? "error(FinishTests:42)" : "ok"
            XCTAssertTrue(lines.first?.hasSuffix("result=ok replaced=\(cancelResult)") == true)
        }
    }

    func testSettingsFailuresAndFirstSuccessAfterEachAreLogged() async throws {
        let alarm = makeAlarm(.kept)
        let store = try await makeStore([alarm])
        await changeDefaults(store)
        manager.failCancelIDs = [alarm.id]
        await changeDefaults(store)
        XCTAssertTrue(entries.last?.hasSuffix("result=ok replaced=error(FinishTests:42)") == true)
        manager.failCancelIDs = []
        await changeDefaults(store)
        XCTAssertTrue(entries.last?.hasSuffix("result=ok replaced=ok") == true)

        let registration = try XCTUnwrap(manager.requests[alarm.id])
        manager.failScheduleID = alarm.id
        await changeDefaults(store)
        XCTAssertTrue(entries.dropLast().last?.hasSuffix("result=error(FinishTests:43) replaced=ok") == true)
        XCTAssertTrue(entries.last?.contains("reason=settings-retry") == true)
        // Restore the registration before each attempt so only the schedule result varies.
        manager.failScheduleID = nil
        try await manager.schedule(id: alarm.id, configuration: registration)
        manager.failScheduleID = alarm.id
        await changeDefaults(store)
        XCTAssertEqual(entries.filter { $0.contains("reason=settings-changed") }.count, 4)
        manager.failScheduleID = nil
        try await manager.schedule(id: alarm.id, configuration: registration)
        await changeDefaults(store)
        XCTAssertTrue(entries.last?.hasSuffix("result=ok replaced=ok") == true)
        await changeDefaults(store)
        XCTAssertEqual(entries.filter { $0.contains("reason=settings-changed") }.count, 5)
    }

    func testNapDeleteLogsOnlyTheFirstRemoval() async throws {
        let nap = makeAlarm(.nap)
        _ = try await makeStore([nap])
        for _ in 0..<2 {
            await AlarmIntentLifecycle.deleteNap(
                napID: nap.id, persistence: persistence, alarmManager: manager, defaults: defaults,
                cancelNotification: { _ in }
            )
        }
        XCTAssertEqual(entries.filter { $0.hasSuffix("Alarm delete id=\(nap.id) reason=nap-delete result=ok") }.count, 1)
        XCTAssertEqual(entries.filter { $0.contains("Alarm cancel id=\(nap.id) reason=nap-delete ") }.count, 2)
    }

    func testDeletionDuringBackupStartupLogsCompensatingCancel() async throws {
        let alarm = makeAlarm(.disposable)
        let store = try await makeStore([alarm])
        let held = expectation(description: "Backup schedule suspended")
        manager.holdID = alarm.id
        manager.onHold = { held.fulfill() }
        let task = Task {
            await store.startWakeCheckSession(for: alarm.id, alarm: alarm, settings: store.defaultSharedSettings)
        }
        let result = await XCTWaiter.fulfillment(of: [held], timeout: 2)
        XCTAssertEqual(result, .completed)
        store.deleteAlarm(alarm)
        manager.releaseSchedule()
        await task.value
        XCTAssertTrue(entries.contains { $0.hasSuffix("Alarm cancel id=\(alarm.id) reason=deleted-during-start result=ok") })
    }

    func testUnusableLogDoesNotChangeCreateConfirmOrDeleteCalls() async throws {
        let store = try await makeStore([])
        func exercise(unusable: Bool) async throws -> [String] {
            func prepareLog() {
                if unusable { defaults.set(42, forKey: OpenAlarmSharedDefaults.Key.diagnosticsLog) }
            }
            let start = manager.calls.count
            prepareLog()
            try await store.createAlarm(from: AlarmDraft(repeatDays: [.monday]))
            let alarm = try XCTUnwrap(store.alarms.first)
            XCTAssertTrue(entries.contains { $0.contains("Alarm schedule id=\(alarm.id) reason=created ") })
            try ringAndStop(alarm.id)
            prepareLog()
            await store.handleAppOpened()
            XCTAssertEqual(store.disarmPresentation?.id, alarm.id)
            prepareLog()
            await store.completeDisarmChallenge(for: alarm.id)
            XCTAssertEqual(store.wakeCheckSessions[alarm.id]?.cycle, 1)
            guard case .wakeCheckBackup = manager.requests[alarm.id] else {
                XCTFail("Missing backup")
                return []
            }
            prepareLog()
            await store.confirmWakeUpCheck(for: alarm.id)
            assertOutcome(.rearmed, store, alarm.id)
            prepareLog()
            store.deleteAlarm(alarm)
            XCTAssertTrue(entries.contains { $0.hasSuffix("Alarm delete id=\(alarm.id) reason=user-delete result=ok") })
            return manager.calls.dropFirst(start).map { call in
                switch call {
                case .schedule(alarm.id): "schedule"
                case .stop(alarm.id): "stop"
                case .cancel(alarm.id): "cancel"
                default: "unexpected ID"
                }
            }
        }
        let normal = try await exercise(unusable: false)
        let unusable = try await exercise(unusable: true)
        XCTAssertEqual(normal, [
            "schedule", "stop", "stop", "cancel", "stop", "cancel", "schedule",
            "stop", "cancel", "schedule", "stop", "cancel"
        ])
        XCTAssertEqual(normal, unusable)
    }

    func testErrorDescriptionIsExcluded() {
        let error = NSError(domain: "Failure", code: 123, userInfo: [NSLocalizedDescriptionKey: "Private title"])
        IntentDiagnostics.alarm(.schedule, id: UUID(), reason: "created", error: error, defaults: defaults)
        XCTAssertTrue(entries.last?.hasSuffix("result=error(Failure:123)") == true)
        XCTAssertFalse(entries.contains { $0.contains("Private title") })
    }
}
