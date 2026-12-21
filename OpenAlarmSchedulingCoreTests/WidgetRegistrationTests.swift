import XCTest

@testable import OpenAlarmSchedulingCore

extension StopWithoutAppTests {
    // No save observer or AlarmKit stream. Only a registration write can request a read.
    @MainActor private final class ReadProbe {
        let readFinalRevision = XCTestExpectation(description: "Read the final AlarmKit registration")
        var observed: Int?
        var target: Int?

        func check() {
            if let target, observed == target {
                self.target = nil
                readFinalRevision.fulfill()
            }
        }
    }

    private func expectWidgetRead(
        failing: Bool = false, file: StaticString = #filePath, line: UInt = #line,
        during action: () async throws -> Void
    ) async throws {
        let before = manager.registrationRevision
        let probe = ReadProbe()
        let previous = WidgetSnapshotPublisher.installed
        defer { WidgetSnapshotPublisher.installed = previous }
        WidgetSnapshotPublisher.installed = WidgetSnapshotPublisher(
            store: WidgetSnapshotStore(defaults: defaults),
            read: { [manager, persistence] in
                try await MainActor.run {
                    probe.observed = manager.registrationRevision
                    probe.check()
                    if failing { throw CocoaError(.fileReadUnknown) }
                    return try persistence.widgetSnapshot(registrations: manager.alarms, now: .now)
                }
            },
            reload: {}
        )
        try await action()
        XCTAssertGreaterThan(manager.registrationRevision, before, file: file, line: line)
        probe.target = manager.registrationRevision
        probe.check()
        let result = await XCTWaiter.fulfillment(of: [probe.readFinalRevision], timeout: 3)
        XCTAssertEqual(result, .completed, file: file, line: line)
    }

    func testWidgetReadsAfterBothSettingsLoops() async throws {
        for kind in [AlarmKind.repeating, .nap] {
            let o = try await prepare(kind, age: -3600, napDefaults: kind == .nap)
            try await expectWidgetRead { try await changeSettings(o) }
            assertRegistration(o, schedule: .runtimeSchedule(for: o.alarm), settings: effectiveDefaults(o))
        }
    }

    func testWidgetReadsAfterDeferredEditAndWakeCheck() async throws {
        tasks = true
        check = true
        let o = try await readyToStop()
        try await performStopIntent(o.id)
        let store = await openChallenge(o.id)
        let before = manager.registrationRevision
        var draft = AlarmDraft(alarm: o.alarm)
        draft.time = .now.addingTimeInterval(7200)
        try await store.updateAlarm(o.alarm, with: draft)
        XCTAssertEqual(manager.registrationRevision, before)
        try await expectWidgetRead { await store.completeDisarmChallenge(for: o.id) }
        try assertBackup(o.id)
        try await expectWidgetRead { await store.confirmWakeUpCheck(for: o.id) }
        let saved = try XCTUnwrap(store.alarms.first)
        XCTAssertNotEqual(o.alarm.trigger, saved.trigger)
        assertRegistration(o, schedule: .runtimeSchedule(for: saved), settings: initialSettings)
    }

    func testWidgetReadsAfterStopAndSnoozeDisarm() async throws {
        for viaSnooze in [false, true] {
            let o = try await readyToStop()
            try await expectWidgetRead {
                if viaSnooze {
                    await AlarmIntentLifecycle.routeLimitReachedToDisarm(
                        intentID: o.id, alarms: persistence.loadUserAlarms(), persistence: persistence,
                        alarmManager: manager, defaults: defaults
                    )
                } else {
                    try await performStopIntent(o.id)
                }
            }
            assertWeekly(o.alarm, "restored")
        }
    }

    func testWidgetReadsAfterReplacingAndRebuildingWeeklyRingDuringTasks() async throws {
        tasks = true
        for skip in [false, true] {
            let o = try await readyToStop()
            try await performStopIntent(o.id)
            let store = await openChallenge(o.id)
            try await expectWidgetRead {
                if skip {
                    try await store.setAlarmEnabled(o.alarm, enabled: false, skipNext: true)
                } else {
                    var draft = AlarmDraft(alarm: o.alarm)
                    draft.time = .now.addingTimeInterval(7200)
                    try await store.updateNextAlarmOccurrence(o.alarm, with: draft)
                }
            }
            XCTAssertNil(manager.requests[o.id])
            try await expectWidgetRead { await store.completeDisarmChallenge(for: o.id) }
            XCTAssertEqual(manager.requests.count, SchedulingConstants.bridgeWindowSize)
        }
    }

    func testWidgetReadsAfterLateParentAndBridgeCancellation() async throws {
        for bridge in [false, true] {
            let o = try await prepare(.repeating, age: -3600)
            manager.beforeWrite = { [manager] _ in
                manager.beforeWrite = nil
                let alarm = try XCTUnwrap(o.store.alarms.first)
                try await o.store.setAlarmEnabled(alarm, enabled: false, skipNext: false)
            }
            try await expectWidgetRead {
                if bridge {
                    try await o.store.setAlarmEnabled(o.alarm, enabled: false, skipNext: true)
                } else {
                    try await changeSettings(o)
                }
            }
            XCTAssertNil(manager.beforeWrite)
            XCTAssertTrue(manager.requests.isEmpty)
        }
    }

    func testWidgetReadsAfterBackstopStartAndStop() async throws {
        let o = try await prepare(.repeating)
        let backstop = ForceCloseAlarmManager(
            alarm: o.alarm, resolvedSettings: initialSettings, alarmManager: manager, defaults: defaults
        )
        let scheduled = XCTestExpectation(description: "Scheduled the backstop")
        manager.beforeWrite = { [manager] _ in
            manager.beforeWrite = nil
            scheduled.fulfill()
        }
        try await expectWidgetRead {
            backstop.start()
            let result = await XCTWaiter.fulfillment(of: [scheduled], timeout: 3)
            XCTAssertEqual(result, .completed)
        }
        XCTAssertEqual(manager.requests.count, 2)
        try await expectWidgetRead { backstop.stop() }
        XCTAssertEqual(Set(manager.requests.keys), [o.id])
    }

    func testFailedWidgetReadDoesNotPreventCancelOrSchedule() async throws {
        let o = try await prepare(.repeating, age: -3600)
        try await expectWidgetRead(failing: true) {
            try await o.store.setAlarmEnabled(o.alarm, enabled: false)
        }
        XCTAssertTrue(manager.requests.isEmpty)
        let disabled = try XCTUnwrap(o.store.alarms.first)
        try await expectWidgetRead(failing: true) {
            try await o.store.setAlarmEnabled(disabled, enabled: true)
        }
        assertWeekly(o.alarm, "enabled")
    }
}
