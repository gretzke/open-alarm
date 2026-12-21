import XCTest

@testable import OpenAlarmSchedulingCore

extension StopWithoutAppTests {
    func testRepairAfterSnoozeStopFailedTwice() async throws {
        for protected in [false, true] {
            tasks = protected
            let o = try await readyToStop()
            manager.failScheduleID = o.id
            try await performStopIntent(o.id)
            manager.failScheduleID = nil
            XCTAssertNil(manager.requests[o.id])
            let reopened = launchStore()
            await reopened.handleAppOpened()
            assertWeekly(o.alarm, "reopen", backstop: protected ? try backstop(for: o.id) : nil)
            let calls = manager.calls
            await reopened.handleAppOpened()
            XCTAssertEqual(manager.calls, calls)
            try await reopened.setAlarmEnabled(o.alarm, enabled: false, skipNext: false)
            await reopened.handleAppOpened()
            XCTAssertNil(manager.requests[o.id])
        }
    }

    func testRepairOnlyWhenWeeklySlotIsFree() async throws {
        for state in ["off", "once", "nap", "paused", "tryout", "override", "denied", "unreadable",
                      "snooze", "alerting", "existing", "fixed", "check"] {
            permissions.status = .authorized
            check = state == "check"
            tasks = check
            visible = check
            let o = try await prepare(state == "once" ? .kept : .repeating)
            var alarm = o.alarm
            if !check { try manager.cancel(id: o.id) }
            switch state {
            case "off": alarm.isEnabled = false
            case "nap", "paused": alarm.type = .nap(NapConfig(durationMinutes: 5, pausedRemainingSeconds: state == "paused" ? 5 : nil))
            case "tryout": alarm.type = .tryOut
            case "override":
                alarm.activeOverride = OverrideState(kind: .skipNext, bridgeAlarmIDs: [UUID()], restoreAnchorDate: .now.addingTimeInterval(600))
            case "denied": permissions.status = .denied
            case "unreadable": manager.failRead = true
            case "snooze":
                references.record(AlertReference(expectedFireDate: .now.addingTimeInterval(300), ringtoneID: initialSettings.ringtoneID,
                                                 parentAlarmID: alarm.id, isSnooze: true), alarmKitID: o.id)
            case "alerting", "existing", "fixed":
                let date = Date.now.addingTimeInterval(300)
                try await register(alarm, id: o.id, date: date, schedule: state == "fixed" ? .fixed(date) : .runtimeSchedule(for: alarm),
                                   settings: initialSettings)
                if state == "alerting" {
                    manager.alerting.insert(o.id)
                    alarm.changedWhileRunning = true
                }
            case "check":
                try await startCheck(o.store, o.id)
                try manager.cancel(id: o.id)
            default: break
            }
            if state != "check" {
                XCTAssertTrue(persistence.updateUserAlarms { stored in
                    guard let index = stored.firstIndex(where: { $0.id == o.id }) else { return }
                    stored[index] = alarm
                })
            }
            let calls = manager.calls
            await o.store.handleAppOpened()
            XCTAssertEqual(manager.calls, calls, state)
        }
    }
}
