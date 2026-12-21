import XCTest

@testable import OpenAlarmSchedulingCore

@MainActor
final class RungTodayTests: ActiveOccurrenceTestCase {
    let calendar = Calendar.autoupdatingCurrent
    var checks = false
    var withTasks = true

    override var initialSettings: SharedAlarmSettings {
        var settings = super.initialSettings
        settings.wakeUpCheckEnabled = checks
        if !withTasks { settings.tasks = [] }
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
            assertRegistration(o, schedule: .runtimeSchedule(for: saved), settings: effectiveDefaults(o), id: saved.id)
        } else {
            XCTAssertNil(manager.requests[saved.id], line: line)
            let ids = try XCTUnwrap(saved.activeOverride?.bridgeAlarmIDs, line: line)
            let bridges = ids.filter { manager.requests[$0] != nil }
            XCTAssertEqual(bridges.count, 5, line: line)
            let backstop = BackstopSlotStore.backstopID(forParent: saved.id, defaults: defaults)
            XCTAssertEqual(Set(manager.requests.keys.filter { $0 != backstop }), Set(bridges), line: line)
            assertRegistration(o, schedule: .fixed(expected), settings: effectiveDefaults(o), id: try XCTUnwrap(bridges.first))
        }
    }

    private func requireRoomToday() throws {
        try XCTSkipUnless(calendar.isDateInToday(.now.addingTimeInterval(-1200))
                          && calendar.isDateInToday(.now.addingTimeInterval(1200)), "Needs room on both sides of now")
    }

    private func today(_ kind: AlarmKind = .repeating) async throws -> Occurrence {
        try requireRoomToday()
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

    func testOpenDuringStopDoesNotTurnASnoozeIntoARing() async throws {
        let o = try await today(.kept)
        try await ring(o)
        try await snooze(o)
        try await edit(o, minutes: -10, days: Set(AlarmWeekday.allCases))
        try await ring(o, observed: false)
        try await performStopIntent(o.id) {
            await o.store.handleAppOpened()
            XCTAssertNotNil(self.manager.requests[o.id])
        }
        XCTAssertNil(LastRingStore.date(for: o.id, defaults: defaults))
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

    func testEditBeforeCheckWithAndWithoutTasks() async throws {
        checks = true
        for tasks in [true, false] {
            withTasks = tasks
            let o = try await today()
            try await ring(o, observed: false)
            if tasks { try await stopForTasks(o) }
            try await edit(o)
            if !tasks {
                try await performStopIntent(o.id)
                try assertNext(o, days: 1, weekly: false)
            }
            let store = tasks ? o.store : launchStore()
            if !tasks { await store.handleAppOpened() }
            await store.completeDisarmChallenge(for: o.id)
            XCTAssertNotNil(store.wakeCheckSessions[o.id])
            XCTAssertEqual(store.alarms.first?.activeOverride?.bridgeAlarmIDs.count, 5)
            await store.confirmWakeUpCheck(for: o.id)
            try assertNext(o, days: 1, weekly: false)
            await launchStore().handleAppOpened()
            try assertNext(o, days: 1, weekly: false)
        }
    }

    func testCheckBackupAfterEditDuringTasks() async throws {
        checks = true
        let o = try await today()
        try await ring(o)
        try await stopForTasks(o)
        try await edit(o)
        await o.store.completeDisarmChallenge(for: o.id)
        var sessions = persistence.loadWakeCheckSessions()
        let backup = try XCTUnwrap(sessions[o.id]?.backupID)
        sessions[o.id]?.deadlineAt = .now.addingTimeInterval(-1)
        persistence.saveWakeCheckSessions(sessions)
        manager.alerting.insert(backup)
        try await performStopIntent(backup)
        try assertNext(o, days: 1, weekly: false)
    }

    func testClosedStopAfterEditingRingingBridgeOrSnoozingAgain() async throws {
        withTasks = false
        for kind in [AlarmKind.modified, .repeating] {
            let o = try await today(kind)
            try await ring(o, observed: false)
            if kind == .repeating { try await snooze(o, observed: false) }
            try await edit(o)
            if kind == .modified {
                XCTAssertTrue(manager.alerting.contains(o.id))
                XCTAssertTrue(try XCTUnwrap(o.store.alarms.first?.activeOverride).bridgeAlarmIDs.contains(o.id))
            } else {
                try await ring(o, observed: false)
                try await snooze(o, observed: false)
                XCTAssertEqual(manager.requests.count, 6)
                try await ring(o, observed: false)
            }
            try await performStopIntent(o.id)
            try assertNext(o, days: 1, weekly: false)
            let reopened = launchStore()
            await reopened.handleAppOpened()
            await reopened.completeDisarmChallenge(for: o.alarm.id)
            let calls = manager.calls
            await reopened.handleAppOpened()
            XCTAssertEqual(manager.calls, calls)
            try assertNext(o, days: 1, weekly: false)
            XCTAssertEqual(try persistence.widgetSnapshot(registrations: manager.alarms, now: .now).rows.first?.state, .on)
        }
    }

    func testThreeEditsDuringOneRingEndingInPast() async throws {
        withTasks = false
        let o = try await today()
        try await ring(o, observed: false)
        try await edit(o)
        try await edit(o, minutes: 12)
        XCTAssertTrue(manager.alerting.contains(o.id))
        XCTAssertEqual(manager.requests.count, 6)
        try await edit(o, minutes: -10)
        try await performStopIntent(o.id)
        try assertNext(o, days: 1, weekly: true)
        XCTAssertEqual(manager.requests.count, 1)
    }

    func testRestoreAfterAnchorOrLastBridge() async throws {
        try requireRoomToday()
        withTasks = false
        for last in [false, true] {
            // The skipped time or the fifth daily bridge passed a minute ago.
            let first = try XCTUnwrap(calendar.date(byAdding: .day, value: last ? -4 : 1, to: .now.addingTimeInterval(-60)))
            let o = try await prepare(.modified, age: -first.timeIntervalSinceNow, overrideKind: .skipNext)
            let alarm = o.alarm
            let override = try XCTUnwrap(alarm.activeOverride)
            XCTAssertTrue(persistence.updateUserAlarms { stored in
                guard let index = stored.firstIndex(where: { $0.id == alarm.id }) else { return }
                stored[index].isEnabled = true
            })
            LastRingStore.record(override.restoreAnchorDate.addingTimeInterval(-60), for: alarm.id, defaults: defaults)
            if last {
                for id in override.bridgeAlarmIDs.dropLast() { try manager.cancel(id: id) }
                let id = try XCTUnwrap(override.bridgeAlarmIDs.last)
                manager.alerting.insert(id)
                try await performStopIntent(id)
            } else {
                await o.store.handleAppOpened()
            }
            try assertNext(o, days: 1, weekly: true)
            XCTAssertEqual(Set(manager.requests.keys), [alarm.id])
        }
    }
}
