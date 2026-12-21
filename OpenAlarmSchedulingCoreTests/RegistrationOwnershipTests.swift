import XCTest
@testable import OpenAlarmSchedulingCore

extension StopWithoutAppTests {
    func testRound4LaterWeeklyRingSingleReadFailure() async throws {
        // This daily registration has carried over from yesterday without a new reference.
        let o = try await prepare(.repeating, age: 24 * 3600 + 60)
        try await ring(o)
        XCTAssertEqual(o.store.runtimePhases[o.id], .alerting(alarmKitID: o.id))
        let start = manager.calls.count
        manager.failRead = true
        manager.beforeWrite = { [unowned self] _ in
            manager.failRead = false
            manager.beforeWrite = nil
        }
        try await changeSettings(o)
        manager.failRead = false
        manager.beforeWrite = nil
        XCTAssertTrue(manager.alerting.contains(o.id), "Alarm silenced by defaults: \(manager.calls.dropFirst(start))")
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
