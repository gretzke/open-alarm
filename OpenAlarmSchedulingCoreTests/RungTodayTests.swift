import XCTest

@testable import OpenAlarmSchedulingCore

@MainActor
final class RungTodayTests: ActiveOccurrenceTestCase {
    let calendar = Calendar.autoupdatingCurrent
    var checks = false

    override var initialSettings: SharedAlarmSettings {
        var settings = super.initialSettings
        settings.wakeUpCheckEnabled = checks
        return settings
    }

    private func edit(_ o: Occurrence, minutes: Int = 10, days: Set<AlarmWeekday>? = nil) async throws {
        let alarm = try XCTUnwrap(o.store.alarms.first)
        var draft = AlarmDraft(alarm: alarm)
        draft.time = .now.addingTimeInterval(Double(minutes * 60))
        if let days { draft.repeatDays = days }
        try await o.store.updateAlarm(alarm, with: draft, clearNextOverride: true)
    }

    private func assertNext(_ o: Occurrence, days: Int, weekly: Bool, line: UInt = #line) throws {
        let saved = try XCTUnwrap(persistence.loadUserAlarms().first)
        let now = Date.now
        let date = try XCTUnwrap(calendar.date(byAdding: .day, value: days, to: now))
        let expected = try XCTUnwrap(calendar.date(bySettingHour: saved.hour, minute: saved.minute, second: 0, of: date))
        let snapshot = try persistence.widgetSnapshot(registrations: manager.alarms, now: now)
        let next = NextRingResolver.rings(in: snapshot, after: now, calendar: calendar).first?.date
        XCTAssertEqual(next, expected, line: line)
        XCTAssertEqual(BridgeDateCalculator.nextRunDate(for: saved, after: now), next, line: line)
        if weekly {
            XCTAssertNil(saved.activeOverride, line: line)
            assertRegistration(o, schedule: .runtimeSchedule(for: saved), settings: effectiveDefaults(o))
        } else {
            XCTAssertNil(manager.requests[saved.id], line: line)
            let bridges = try XCTUnwrap(saved.activeOverride?.bridgeAlarmIDs, line: line)
            XCTAssertEqual(bridges.count, 5, line: line)
            assertRegistration(o, schedule: .fixed(expected), settings: effectiveDefaults(o), id: bridges[0])
        }
    }

    private func today(_ kind: AlarmKind = .repeating) async throws -> Occurrence {
        try XCTSkipUnless(calendar.isDateInToday(.now.addingTimeInterval(-1200))
                          && calendar.isDateInToday(.now.addingTimeInterval(1200)), "Needs room on both sides of now")
        return try await prepare(kind)
    }

    private func completed() async throws -> Occurrence {
        let o = try await today()
        try await ring(o)
        try await stopForTasks(o)
        await o.store.completeDisarmChallenge(for: o.id)
        return o
    }

    func testCaseAUnrungAhead() async throws {
        let o = try await today()
        try await edit(o)
        try assertNext(o, days: 0, weekly: true)
    }

    func testCaseBRangAhead() async throws {
        let o = try await completed()
        try await edit(o)
        try assertNext(o, days: 1, weekly: false)
    }

    func testOneCancelOnEdit() async throws {
        let o = try await completed()
        manager.failOnce.insert(o.id)
        try await edit(o)
        try assertNext(o, days: 1, weekly: false)
    }

    func testWidgetIncludesScheduledParentAfterFailedCancellation() async throws {
        let o = try await completed()
        manager.failCancelIDs.insert(o.id)
        try await edit(o)
        let snapshot = try persistence.widgetSnapshot(registrations: manager.alarms, now: .now)
        XCTAssertEqual(snapshot.rings.count, 6)
        XCTAssertEqual(snapshot.rows.first?.state, .mismatch)
    }

    func testOpenRepairsWeeklyParentOnlyWithFutureBridge() async throws {
        for hasBridges in [false, true] {
            let o = try await today()
            manager.failCancelIDs.insert(o.id)
            manager.failAllSchedules = !hasBridges
            try await o.store.setAlarmEnabled(o.alarm, enabled: false, skipNext: true)
            XCTAssertNotNil(manager.requests[o.id])
            manager.failCancelIDs.remove(o.id)
            manager.failAllSchedules = false
            await o.store.handleAppOpened()
            XCTAssertEqual(manager.requests[o.id] == nil, hasBridges)
        }
    }

    func testCaseCUnrungPast() async throws {
        let o = try await today()
        try await edit(o, minutes: -10)
        try assertNext(o, days: 1, weekly: true)
    }

    func testCaseDPhoneOff() async throws {
        let o = try await today()
        await o.store.handleAppOpened()
        try await edit(o)
        try assertNext(o, days: 0, weekly: true)
    }

    func testEditDuringRunPreservesCurrentSlot() async throws {
        for phase in ["ring", "snooze", "tasks", "check"] {
            checks = phase == "check"
            let o = try await today()
            try await ring(o, observed: false)
            if phase == "snooze" { try await snooze(o, observed: false) }
            if phase == "tasks" || checks { try await stopForTasks(o) }
            if checks { await o.store.completeDisarmChallenge(for: o.id) }
            let start = manager.calls.count
            try await edit(o)
            if phase == "ring" {
                let snapshot = try persistence.widgetSnapshot(registrations: manager.alarms, now: .now)
                XCTAssertEqual(snapshot.rings.count, 5)
                let next = try XCTUnwrap(NextRingResolver.rings(in: snapshot, after: .now, calendar: calendar).first)
                XCTAssertTrue(next.isFixed)
                XCTAssertTrue(calendar.isDateInTomorrow(next.date))
            }
            if phase != "tasks" {
                let calls = manager.calls.dropFirst(start)
                XCTAssertFalse(calls.contains(.stop(o.id)) || calls.contains(.cancel(o.id)))
            }
            if checks {
                await o.store.confirmWakeUpCheck(for: o.id)
            } else {
                if phase == "snooze" { try await ring(o, observed: false) }
                if phase != "tasks" {
                    try await performStopIntent(o.id)
                    try assertNext(o, days: 1, weekly: false)
                    await o.store.handleAppOpened()
                }
                await o.store.completeDisarmChallenge(for: o.id)
            }
            try assertNext(o, days: 1, weekly: false)
        }
    }

    func testRepeatedEditsDaysToggleSettingsAndDeletion() async throws {
        let o = try await completed()
        try await edit(o)
        let day = try XCTUnwrap(AlarmWeekday(rawValue: calendar.component(.weekday, from: .now)))
        try await edit(o, minutes: 12, days: [day])
        try assertNext(o, days: 7, weekly: false)
        try await edit(o, minutes: 14, days: Set(AlarmWeekday.allCases))
        try await o.store.setAlarmEnabled(XCTUnwrap(o.store.alarms.first), enabled: false, skipNext: false)
        XCTAssertTrue(manager.requests.isEmpty)
        try await o.store.setAlarmEnabled(XCTUnwrap(o.store.alarms.first), enabled: true)
        try assertNext(o, days: 1, weekly: false)
        try await changeSettings(o)
        try assertNext(o, days: 1, weekly: false)
        o.store.deleteAlarm(try XCTUnwrap(o.store.alarms.first))
        XCTAssertNil(LastRingStore.date(for: o.id, defaults: defaults))
        XCTAssertTrue(manager.requests.isEmpty)
    }

    func testWidgetSkipsTomorrowAndUndoKeepsTodayOut() async throws {
        let o = try await completed()
        try await edit(o)
        for target in [AlarmWidgetTarget.skipNext, .undoSkip, .off, .on] {
            let snapshot = try persistence.widgetSnapshot(registrations: manager.alarms, now: .now)
            let row = try XCTUnwrap(snapshot.rows.first)
            XCTAssertTrue(row.allows(target))
            if target == .skipNext {
                XCTAssertEqual(row.state, .on)
                XCTAssertNil(row.skippedDate)
                XCTAssertTrue(row.canSkip)
                XCTAssertTrue(calendar.isDateInTomorrow(try XCTUnwrap(row.nextOccurrence)))
            } else if target == .undoSkip {
                let old = try XCTUnwrap(o.store.alarms.first?.activeOverride?.bridgeAlarmIDs.first)
                manager.failCancelIDs.insert(old)
                manager.afterSchedule = { [manager] _ in
                    manager.failCancelIDs.remove(old)
                    manager.afterSchedule = nil
                }
            }
            await o.store.performWidgetAction(id: o.id, target: target, revision: row.revision, occurrence: row.nextOccurrence)
            if target == .off {
                XCTAssertTrue(manager.requests.isEmpty)
            } else {
                try assertNext(o, days: target == .skipNext ? 2 : 1, weekly: false)
                XCTAssertEqual(manager.requests.count, 5)
            }
        }
    }

    func testSkipModifyAndUndoStartAfterToday() async throws {
        let o = try await completed()
        try await edit(o)
        let alarm = try XCTUnwrap(o.store.alarms.first)
        try await o.store.setAlarmEnabled(alarm, enabled: false, skipNext: true)
        try assertNext(o, days: 2, weekly: false)
        try await o.store.setAlarmEnabled(XCTUnwrap(o.store.alarms.first), enabled: true)
        try assertNext(o, days: 1, weekly: false)
        var draft = AlarmDraft(alarm: alarm)
        draft.time = .now.addingTimeInterval(900)
        try await o.store.updateNextAlarmOccurrence(alarm, with: draft)
        let changed = try XCTUnwrap(o.store.alarms.first)
        XCTAssertTrue(calendar.isDateInTomorrow(try XCTUnwrap(changed.nextTriggerOverrideDate)))
        try await o.store.removeNextOccurrenceOverride(changed)
        try assertNext(o, days: 1, weekly: false)
        XCTAssertEqual(manager.requests.count, 5)
    }

    func testEarlyBridgeUndo() async throws {
        let o = try await today()
        try await edit(o)
        let alarm = try XCTUnwrap(o.store.alarms.first)
        var draft = AlarmDraft(alarm: alarm)
        draft.time = .now.addingTimeInterval(180)
        try await o.store.updateNextAlarmOccurrence(alarm, with: draft)
        let bridge = Occurrence(kind: .modified, alarm: try XCTUnwrap(o.store.alarms.first), store: o.store)
        try makeDue(bridge.id)
        try await ring(bridge, observed: false)
        try await stopForTasks(bridge)
        await o.store.completeDisarmChallenge(for: o.id)
        try await o.store.removeNextOccurrenceOverride(bridge.alarm)
        try assertNext(o, days: 1, weekly: false)
    }

    func testClosedSnoozeThenRegularStopUsesRegistrationDespiteOldReference() async throws {
        let o = try await today()
        let yesterday = Date.now.addingTimeInterval(-86400)
        AlarmIntentLifecycle.recordRing(o.id, for: o.alarm, alarmManager: manager, defaults: defaults, now: yesterday)
        let previous = try XCTUnwrap(LastRingStore.date(for: o.id, defaults: defaults))
        XCTAssertTrue(calendar.isDateInYesterday(previous))
        try await ring(o, observed: false)
        manager.failReadCount = 2
        try await snooze(o, observed: false)
        try await ring(o, observed: false)
        try await performStopIntent(o.id)
        XCTAssertEqual(LastRingStore.date(for: o.id, defaults: defaults), previous)
        try await ring(o, observed: false)
        manager.failNextRead = true
        try await performStopIntent(o.id)
        LastRingStore.record(previous, for: o.id, defaults: defaults)
        XCTAssertTrue(calendar.isDateInToday(try XCTUnwrap(LastRingStore.date(for: o.id, defaults: defaults))))
        await o.store.handleAppOpened()
        try await edit(o)
        try assertNext(o, days: 1, weekly: false)
    }

    func testFixedMissingAndUnreadableParentsDoNotCount() async throws {
        let o = try await today()
        let midnight = calendar.startOfDay(for: .now)
        let backup = ScheduledAlarm(id: o.id, state: .alerting, schedule: .fixed(midnight))
        for entries: [ScheduledAlarm]? in [[backup], [], nil] {
            manager.failRead = true
            AlarmIntentLifecycle.recordRing(o.id, for: o.alarm, alarmManager: manager, defaults: defaults,
                                            registrations: entries, now: midnight.addingTimeInterval(10))
            XCTAssertNil(LastRingStore.date(for: o.id, defaults: defaults))
        }
    }

    func testBackstopAfterConversion() async throws {
        let o = try await today(.kept)
        try await ring(o)
        try await snooze(o)
        try await edit(o, minutes: -10, days: Set(AlarmWeekday.allCases))
        try await ring(o, observed: false)
        let slot = try await stopForTasks(o, show: false)
        XCTAssertNil(LastRingStore.date(for: o.id, defaults: defaults))
        manager.alerting.insert(slot)
        try await performStopIntent(slot)
        XCTAssertNil(LastRingStore.date(for: o.id, defaults: defaults))
        await o.store.handleAppOpened()
        await o.store.completeDisarmChallenge(for: o.id)
        try await edit(o)
        try assertNext(o, days: 0, weekly: true)
    }

    func testObservedBackstopDoesNotCount() async throws {
        let o = try await today()
        let backstop = UUID()
        references.record(AlertReference(expectedFireDate: .now, ringtoneID: initialSettings.ringtoneID,
                                         parentAlarmID: o.id), alarmKitID: backstop)
        let entry = ScheduledAlarm(id: backstop, state: .alerting, schedule: .fixed(.now))
        AlarmIntentLifecycle.recordRing(backstop, for: o.alarm, alarmManager: manager, defaults: defaults, registrations: [entry])
        XCTAssertNil(LastRingStore.date(for: o.id, defaults: defaults))
    }

    func testSevenToNineAfterEightAndMissedWednesday() throws {
        var zone = Calendar(identifier: .gregorian)
        zone.timeZone = .gmt
        let monday = try XCTUnwrap(zone.date(from: DateComponents(year: 2026, month: 12, day: 21, hour: 8)))
        let days: [AlarmWeekday] = [.monday, .wednesday]
        XCTAssertEqual(BridgeDateCalculator.latestOccurrence(
            hour: 7, minute: 0, repeatDays: days, at: monday, calendar: zone
        ), monday.addingTimeInterval(-3600))
        let result = BridgeDateCalculator.bridgeDates(
            hour: 9, minute: 0, repeatDays: days, overrideKind: .skipNext, modifiedTime: nil,
            referenceDate: monday, calendar: zone
        )
        XCTAssertEqual(result.restoreAnchorDate, monday.addingTimeInterval(3600))
        XCTAssertEqual(result.bridgeDates[0], monday.addingTimeInterval(49 * 3600))
        XCTAssertEqual(result.bridgeDates[1], monday.addingTimeInterval(169 * 3600))
    }

    func testOneTimeConvertedToRepeating() async throws {
        let o = try await today(.kept)
        try await ring(o)
        try await stopForTasks(o)
        await o.store.completeDisarmChallenge(for: o.id)
        try await edit(o, days: Set(AlarmWeekday.allCases))
        try assertNext(o, days: 0, weekly: true)
    }

    func testRestoreAfterAnchorOrLastBridge() async throws {
        for last in [false, true] {
            let o = try await completed()
            try await edit(o)
            var alarm = try XCTUnwrap(o.store.alarms.first)
            let ids = try XCTUnwrap(alarm.activeOverride?.bridgeAlarmIDs)
            alarm.activeOverride?.restoreAnchorDate = .now.addingTimeInterval(-60)
            XCTAssertTrue(persistence.updateUserAlarms { stored in
                guard let index = stored.firstIndex(where: { $0.id == o.id }) else { return }
                stored[index].activeOverride = alarm.activeOverride
            })
            if last {
                for id in ids { try makeDue(id) }
                for id in ids.dropLast() { try manager.cancel(id: id) }
                let id = try XCTUnwrap(ids.last)
                manager.alerting.insert(id)
                try await performStopIntent(id)
            } else {
                await o.store.handleAppOpened()
            }
            try assertNext(o, days: 0, weekly: true)
        }
    }
}
