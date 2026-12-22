import os
import XCTest
@testable import OpenAlarmSchedulingCore

@MainActor
final class AlarmWidgetActionTests: ActiveOccurrenceTestCase {
    typealias Row = WidgetSnapshot.Row

    private func row(_ id: UUID) throws -> Row {
        try XCTUnwrap(persistence.widgetSnapshot(registrations: manager.alarms, now: .now).rows.first { $0.id == id })
    }

    private func act(_ store: AlarmStore, _ id: UUID, _ target: AlarmWidgetTarget) async throws {
        let before = try row(id)
        await store.performWidgetAction(id: id, target: target, revision: before.revision, occurrence: before.nextOccurrence)
        let calls = manager.calls
        await store.performWidgetAction(id: id, target: target, revision: before.revision, occurrence: before.nextOccurrence)
        XCTAssertEqual(manager.calls, calls)
    }

    func testAllTargetsAndStates() async throws {
        try await checkTargets(for: .kept)
        try await checkTargets(for: .repeating)
    }

    private func checkTargets(for kind: Kind) async throws {
        for initial in [Row.State.on, .off, .skipped, .mismatch] where kind == .repeating || initial != .skipped {
            for target in AlarmWidgetTarget.allCases {
                manager.resetRegistrations()
                var alarm = makeAlarm(kind)
                alarm.isEnabled = initial != .off
                let store = try await makeStore([alarm])
                let id = alarm.id
                if initial == .skipped { try await act(store, id, .skipNext) }
                if initial == .mismatch { try manager.cancel(id: id) }
                let before = try row(id)
                XCTAssertEqual(before.state, initial)
                XCTAssertEqual(store.editableAlarm(id: id)?.id, id)
                let saved = persistence.loadUserAlarms()
                let calls = manager.calls
                try await act(store, id, target)
                let expected: Row.State
                switch (initial, target) {
                case (.off, .on), (.skipped, .undoSkip): expected = .on
                case (.on, .off), (.skipped, .off): expected = .off
                case (.on, .skipNext) where kind == .repeating: expected = .skipped
                default:
                    expected = initial
                    XCTAssertEqual(manager.calls, calls)
                    XCTAssertEqual(persistence.loadUserAlarms(), saved)
                }
                XCTAssertEqual(try row(id).state, expected)
                let model = try XCTUnwrap(persistence.loadUserAlarms().first)
                XCTAssertEqual(model.isEnabled, expected == .on || expected == .mismatch)
                XCTAssertEqual(model.isSkippingNext, expected == .skipped)
                let ids = expected == .on ? [id] : (model.activeOverride?.bridgeAlarmIDs ?? [])
                XCTAssertEqual(Set(manager.requests.keys), Set(ids))
            }
        }
    }

    func testSkipRefusesLateOrStaleOccurrenceBeforeChangingAnything() async throws {
        let alarm = UserAlarm(trigger: .time(hour: 7, minute: 0), recurrence: .weekly(AlarmWeekday.allCases))
        let store = try await makeStore([alarm])
        let published = try row(alarm.id)
        let ring = try XCTUnwrap(published.nextOccurrence)
        let calls = manager.calls
        let saved = persistence.loadUserAlarms()
        let reference = references.reference(alarmKitID: alarm.id)
        let dayLater = try XCTUnwrap(Calendar.current.date(byAdding: .day, value: 1, to: ring))
        for now in [ring.addingTimeInterval(-0.5), ring.addingTimeInterval(-1.5), ring,
                    dayLater.addingTimeInterval(-60)] {
            await store.performWidgetAction(id: alarm.id, target: .skipNext, revision: published.revision,
                                            occurrence: ring, now: { now })
            XCTAssertEqual(manager.calls, calls)
            XCTAssertEqual(persistence.loadUserAlarms(), saved)
            XCTAssertEqual(store.alarms, saved)
            XCTAssertEqual(references.reference(alarmKitID: alarm.id), reference)
        }
        await store.performWidgetAction(id: alarm.id, target: .skipNext, revision: published.revision)
        XCTAssertEqual(manager.calls, calls)
        XCTAssertEqual(persistence.loadUserAlarms(), saved)
    }

    func testRoundedSkipIntentPreservesTheTwoSecondDeadline() async throws {
        let alarm = UserAlarm(trigger: .time(hour: 7, minute: 0), recurrence: .weekly(AlarmWeekday.allCases))
        let store = try await makeStore([alarm])
        let published = try row(alarm.id)
        let ring = try XCTUnwrap(published.nextOccurrence)
        let calls = manager.calls
        func skip(offset: TimeInterval, lead: TimeInterval) async {
            await store.performWidgetAction(id: alarm.id, target: .skipNext, revision: published.revision,
                                            occurrence: ring.addingTimeInterval(offset),
                                            now: { ring.addingTimeInterval(-lead) })
        }
        await skip(offset: 1.1, lead: 60)
        await skip(offset: 1, lead: 1.5)
        await skip(offset: -1, lead: 2.5)
        XCTAssertEqual(manager.calls, calls)
        XCTAssertEqual(persistence.loadUserAlarms(), [alarm])
        await skip(offset: 1, lead: 60)
        XCTAssertEqual(persistence.loadUserAlarms().first?.activeOverride?.restoreAnchorDate, ring)
    }

    func testStaleAndDeniedActions() async throws {
        for reason in ["edited", "deleted", "denied", "unreadable"] {
            for target in AlarmWidgetTarget.allCases {
                manager.resetRegistrations()
                permissions.status = .authorized
                var alarm = makeAlarm(.repeating)
                alarm.isEnabled = target != .on
                let store = try await makeStore([alarm])
                if target == .undoSkip { try await act(store, alarm.id, .skipNext) }
                let before = try row(alarm.id)
                switch reason {
                case "edited": persistence.updateUserAlarms { $0[0].updatedAt.addTimeInterval(60) }
                case "deleted": store.deleteAlarm(alarm)
                case "denied": permissions.status = .notDetermined
                default: manager.failRead = true
                }
                let saved = persistence.loadUserAlarms()
                let calls = manager.calls
                await store.performWidgetAction(id: alarm.id, target: target, revision: before.revision, occurrence: before.nextOccurrence)
                XCTAssertEqual(manager.calls, calls)
                XCTAssertEqual(persistence.loadUserAlarms(), saved)
                manager.failRead = false
                if reason == "deleted" { XCTAssertNil(store.editableAlarm(id: alarm.id)) }
                else { XCTAssertEqual(try row(alarm.id).state, before.state) }
            }
        }
    }

    private enum Stage: CaseIterable {
        case ringing, snoozed, pending, open, stopped, check, due, backup, backstop
        case bridgeRinging, bridgeSnoozed, limit, armedTasks, armedCheck, disabledDuringTasks

        var kind: AlarmKind {
            switch self {
            case .bridgeRinging, .bridgeSnoozed: .modified
            case .armedTasks, .armedCheck: .kept
            default: .repeating
            }
        }

        var state: Row.State {
            switch self {
            case .ringing, .backup, .backstop, .bridgeRinging: .ringing
            case .snoozed, .bridgeSnoozed: .snoozed
            case .pending, .open, .limit, .armedTasks, .disabledDuringTasks: .tasks
            case .stopped: .stopped
            case .check, .due, .armedCheck: .wakeCheck
            }
        }
    }

    func testRunningAlarmsAreLockedAndUntouchedByOtherActions() async throws {
        for stage in Stage.allCases {
            let occurrence = try await prepare(stage.kind)
            let a = occurrence.alarm.id
            let store = occurrence.store
            let idle = try row(a)
            try await ring(occurrence)
            switch stage {
            case .ringing, .bridgeRinging: break
            case .snoozed, .bridgeSnoozed: try await snooze(occurrence)
            case .disabledDuringTasks:
                try await stopForTasks(occurrence)
                try await store.setAlarmEnabled(occurrence.alarm, enabled: false)
                XCTAssertFalse(try XCTUnwrap(store.alarms.first).isEnabled)
            case .limit:
                persistence.updateUserAlarms { $0[0].snoozeCount = 3 }
                guard case .limitReached(let alarms) = AlarmIntentLifecycle.snooze(
                    id: a, persistence: persistence, alarmManager: manager, defaults: defaults
                ) else { return XCTFail("Expected snooze limit") }
                await AlarmIntentLifecycle.routeLimitReachedToDisarm(
                    intentID: a, alarms: alarms, persistence: persistence, alarmManager: manager, defaults: defaults
                )
            case .armedTasks, .armedCheck:
                var draft = AlarmDraft(alarm: occurrence.alarm)
                draft.time = Date.now.addingTimeInterval(7200)
                try await store.updateAlarm(occurrence.alarm, with: draft)
                try await performStopIntent(a)
                await store.handleAppOpened()
                if stage == .armedCheck { await store.completeDisarmChallenge(for: a) }
                let armed = try XCTUnwrap(store.alarms.first)
                XCTAssertTrue(armed.hasArmedEdit)
                let locked = try row(a)
                XCTAssertEqual(locked.hour, Calendar.current.component(.hour, from: draft.time))
                XCTAssertEqual(locked.minute, Calendar.current.component(.minute, from: draft.time))
                XCTAssertFalse(locked.canSkip)
                let snapshot = try persistence.widgetSnapshot(registrations: manager.alarms, now: .now)
                XCTAssertEqual(snapshot.rings.count, 1)
                XCTAssertEqual(snapshot.rings.first?.schedule, .wallClock(hour: armed.hour, minute: armed.minute, repeatDays: []))
                if stage == .armedCheck { XCTAssertNotNil(store.wakeCheckSessions[a]?.separateBackupID) }
            case .pending, .open, .stopped, .backstop:
                let slot = try await stopForTasks(occurrence, show: stage == .open)
                if stage == .backstop { manager.alerting.insert(slot) }
                if stage == .stopped {
                    var settings = initialSettings
                    settings.tasks = []
                    persistence.saveDefaultSharedSettings(settings)
                }
            case .check, .due, .backup:
                try await startCheck(store, a)
                if stage == .due {
                    var sessions = persistence.loadWakeCheckSessions()
                    sessions[a]?.checkAt = .now.addingTimeInterval(-5)
                    persistence.saveWakeCheckSessions(sessions)
                }
                if stage == .backup { manager.alerting.insert(a) }
            }
            var b = makeAlarm(.repeating, hour: 5)
            b.isEnabled = false
            persistence.updateUserAlarms { $0.append(b) }
            let saved = persistence.loadUserAlarms().first { $0.id == a }
            let pending = persistence.loadPendingDisarmAlarmIDs()
            let sessions = persistence.loadWakeCheckSessions()
            let slots = BackstopSlotStore.allSlots(defaults: defaults)
            let protected = [a, slots[a], sessions[a]?.separateBackupID].compactMap { $0 }
                + (saved?.activeOverride?.bridgeAlarmIDs ?? [])
            let refs = protected.map { references.reference(alarmKitID: $0) }
            let changes = notifications.changes
            let calls = manager.calls.count
            let ids = Set(protected)
            let registrations = try manager.alarms.filter { ids.contains($0.id) }
            let alerting = manager.alerting
            func verifyProtectedAlarm() throws {
                XCTAssertEqual(try row(a).state, stage.state)
                XCTAssertEqual(persistence.loadUserAlarms().first { $0.id == a }, saved)
                XCTAssertEqual(persistence.loadPendingDisarmAlarmIDs(), pending)
                XCTAssertEqual(persistence.loadWakeCheckSessions(), sessions)
                XCTAssertEqual(BackstopSlotStore.allSlots(defaults: defaults), slots)
                XCTAssertEqual(protected.map { references.reference(alarmKitID: $0) }, refs)
                XCTAssertEqual(notifications.changes, changes)
                XCTAssertEqual(manager.alerting, alerting)
                for registration in registrations {
                    XCTAssertEqual(try manager.alarms.first { $0.id == registration.id }?.schedule, registration.schedule)
                }
                for call in manager.calls.dropFirst(calls) {
                    switch call {
                    case .stop(let id), .cancel(let id), .schedule(let id): XCTAssertFalse(ids.contains(id))
                    }
                }
            }
            XCTAssertEqual(try row(a).state, stage.state)
            XCTAssertEqual(try row(a).state.running, store.isRunning(try XCTUnwrap(saved)), "\(stage)")
            for target in AlarmWidgetTarget.allCases {
                await store.performWidgetAction(id: a, target: target, revision: idle.revision, occurrence: idle.nextOccurrence)
                try verifyProtectedAlarm()
                try await act(store, a, target)
                try verifyProtectedAlarm()
            }
            XCTAssertEqual(manager.calls.count, calls)
            for (target, expected) in [(AlarmWidgetTarget.on, Row.State.on), (.skipNext, .skipped),
                                       (.undoSkip, .on), (.off, .off)] {
                try await act(store, b.id, target)
                XCTAssertEqual(try row(b.id).state, expected)
                try verifyProtectedAlarm()
            }
            if stage.kind != .repeating || stage == .limit || stage == .disabledDuringTasks { continue }
            // The same actions can arrive on a cold background launch,
            // before a scene exists, with live AlarmKit updates in flight.
            visible = false
            let updates = AsyncStream<[ScheduledAlarm]>.makeStream()
            manager.updates = updates.stream
            let background = launchStore()
            for target in [AlarmWidgetTarget.on, .skipNext, .undoSkip, .off] {
                try await act(background, b.id, target)
                updates.continuation.yield(try manager.alarms)
                let ids = Set(manager.requests.keys)
                await waitForUpdate { Set(background.remoteStates.keys) == ids }
                XCTAssertNil(background.disarmPresentation)
                XCTAssertNil(background.wakeUpCheckConfirmationPresentation)
                try verifyProtectedAlarm()
            }
            updates.continuation.finish()
            manager.updates = nil
            visible = true
            if sessions[a] != nil {
                await store.confirmWakeUpCheck(for: a)
            } else {
                if stage == .backstop, let slot = slots[a] { try manager.stop(id: slot) }
                if stage == .stopped { persistence.saveDefaultSharedSettings(initialSettings) }
                try await finish(occurrence)
            }
            XCTAssertEqual(try manager.alarms.first { $0.id == a }?.schedule, .runtimeSchedule(for: occurrence.alarm))
        }
    }

    func testFailedScheduling() async throws {
        for mode in ["once", "always", "firstBridge", "allBridges", "undo"] {
            manager.resetRegistrations()
            var a = makeAlarm(.repeating)
            a.isEnabled = mode.hasSuffix("Bridge") || mode.hasSuffix("Bridges") || mode == "undo"
            let store = try await makeStore([a])
            if mode == "undo" { try await act(store, a.id, .skipNext) }
            manager.failFirstBridge = mode == "firstBridge"
            manager.failAllSchedules = mode == "always" || mode == "allBridges" || mode == "undo"
            if mode == "once" { manager.failOnce.insert(a.id) }
            try await act(store, a.id, mode == "undo" ? .undoSkip : (a.isEnabled ? .skipNext : .on))
            let expected: Row.State = mode == "once" ? .on : .mismatch
            XCTAssertEqual(try row(a.id).state, expected, mode)
            let relaunched = launchStore()
            await relaunched.handleAppOpened()
            XCTAssertEqual(try row(a.id).state, expected, mode)
            manager.failAllSchedules = false
        }
    }

    func testFailedCancellationAndSurvivingBridgeAfterRelaunch() async throws {
        for once in [false, true] {
            for (target, bridge) in [(AlarmWidgetTarget.off, false), (.skipNext, false), (.off, true), (.undoSkip, true)] {
                manager.resetRegistrations()
                let a = makeAlarm(.repeating)
                let store = try await makeStore([a])
                if bridge { try await act(store, a.id, .skipNext) }
                let id = bridge ? try XCTUnwrap(store.alarms.first?.activeOverride?.bridgeAlarmIDs.first) : a.id
                if once { manager.failOnce.insert(id) } else { manager.failCancelIDs.insert(id) }
                try await act(store, a.id, target)
                let success: Row.State = target == .off ? .off : (target == .skipNext ? .skipped : .on)
                XCTAssertEqual(try row(a.id).state, once ? success : .mismatch)
                let relaunched = launchStore()
                manager.failRead = true
                await relaunched.handleAppOpened()
                manager.failRead = false
                await relaunched.handleAppOpened()
                XCTAssertEqual(try row(a.id).state, once ? success : .mismatch)
                if !once {
                    XCTAssertNotNil(manager.requests[id])
                    let snapshot = try persistence.widgetSnapshot(registrations: manager.alarms, now: .now)
                    XCTAssertEqual(snapshot.rings.contains { $0.alarmID == a.id }, target != .off || bridge)
                }
            }
        }
    }

    func testFailedUndoKeepsTheOnlyRemainingRing() async throws {
        let a = makeAlarm(.repeating)
        let store = try await makeStore([a])
        try await act(store, a.id, .skipNext)
        let bridge = try XCTUnwrap(store.alarms.first?.activeOverride?.bridgeAlarmIDs.first)
        manager.failOnce.insert(bridge)
        manager.failAllSchedules = true
        try await act(store, a.id, .undoSkip)
        XCTAssertNil(manager.requests[a.id])
        XCTAssertNotNil(manager.requests[bridge])
        XCTAssertEqual(try row(a.id).state, .mismatch)
    }

    func testNoRetryOnFailedReadOrNewRing() async throws {
        for ringing in [false, true] {
            manager.resetRegistrations()
            let a = makeAlarm(.repeating)
            let store = try await makeStore([a])
            manager.failCancelIDs.insert(a.id)
            manager.afterSchedule = { [manager] _ in
                if ringing { manager.alerting.insert(a.id) } else { manager.failRead = true }
            }
            let published = try row(a.id)
            await store.performWidgetAction(id: a.id, target: .skipNext, revision: published.revision,
                                            occurrence: published.nextOccurrence)
            manager.afterSchedule = nil
            manager.failRead = false
            XCTAssertEqual(manager.calls.filter { $0 == .cancel(a.id) }.count, 1)
            XCTAssertEqual(try row(a.id).state, ringing ? .ringing : .mismatch)
        }
    }
}

extension AlarmWidgetActionTests {
    func testSerializedAcrossSuspension() async throws {
        for sameAlarm in [false, true] {
            manager.resetRegistrations()
            var a = makeAlarm(.repeating)
            a.isEnabled = false
            let b = makeAlarm(.repeating, hour: 5)
            let store = try await makeStore([a, b])
            manager.holdID = a.id
            let held = expectation(description: "First schedule suspended")
            manager.onHold = { held.fulfill() }
            let revision = try row(a.id).revision
            let first = Task { await store.performWidgetAction(id: a.id, target: .on, revision: revision) }
            let result = await XCTWaiter.fulfillment(of: [held], timeout: 3)
            XCTAssertEqual(result, .completed)
            let next = sameAlarm ? a.id : b.id
            let token = sameAlarm ? revision : try row(b.id).revision
            let calls = manager.calls
            let second = Task { await store.performWidgetAction(id: next, target: .off, revision: token) }
            await Task.yield()
            XCTAssertEqual(manager.calls, calls)
            manager.releaseSchedule()
            await first.value
            await second.value
            XCTAssertEqual(try row(a.id).state, .on)
            XCTAssertEqual(try row(b.id).state, sameAlarm ? .on : .off)
        }
    }

    func testIntentUpdatesAcrossWidgetSchedule() async throws {
        for kind in ["snooze", "extend", "delete"] {
            for widgetFirst in [false, true] {
                manager.resetRegistrations()
                let a = makeAlarm(kind == "snooze" ? .repeating : .nap)
                var b = makeAlarm(.repeating, hour: 19)
                b.isEnabled = false
                let store = try await makeStore([a, b])
                persistence.saveDefaultSharedSettings(initialSettings)
                var date: Date?
                func intentWrite() async throws {
                    let updated: UserAlarm
                    switch kind {
                    case "snooze":
                        guard case let .snoozed(alarm, fire) = AlarmIntentLifecycle.snooze(
                            id: a.id, persistence: persistence, alarmManager: manager, defaults: defaults
                        ) else { return XCTFail("Snooze failed") }
                        updated = alarm
                        date = fire
                    case "extend":
                        updated = try XCTUnwrap(AlarmIntentLifecycle.extendNap(id: a.id, minutes: 10, persistence: persistence))
                        date = try XCTUnwrap(updated.fixedTriggerDate)
                        XCTAssertEqual(date, a.fixedTriggerDate?.addingTimeInterval(600))
                    default:
                        await AlarmIntentLifecycle.deleteNap(napID: a.id, persistence: persistence, alarmManager: manager,
                                                             defaults: defaults, cancelNotification: { _ in })
                        return
                    }
                    let fire = try XCTUnwrap(date)
                    try await register(updated, id: a.id, date: fire, schedule: .fixed(fire), settings: initialSettings)
                }
                func verifyRegistration() throws {
                    let registration = try manager.alarms.first { $0.id == a.id }
                    XCTAssertEqual(registration?.schedule, date.map(AlarmSchedule.fixed))
                    XCTAssertEqual(registration?.state, date == nil ? nil : .scheduled)
                }
                let revision = try row(b.id).revision
                if widgetFirst {
                    manager.holdID = b.id
                    let held = expectation(description: "Enable suspended")
                    manager.onHold = { held.fulfill() }
                    let action = Task { await store.performWidgetAction(id: b.id, target: .on, revision: revision) }
                    let result = await XCTWaiter.fulfillment(of: [held], timeout: 3)
                    XCTAssertEqual(result, .completed)
                    try await intentWrite()
                    manager.releaseSchedule()
                    await action.value
                    // A later store write still has the old copy of A in memory.
                    try await store.createAlarm(from: AlarmDraft(alarm: UserAlarm()))
                } else {
                    try await intentWrite()
                    await store.performWidgetAction(id: b.id, target: .on, revision: revision)
                }
                try verifyRegistration()
                let saved = persistence.loadUserAlarms().first { $0.id == a.id }
                if kind == "delete" { XCTAssertNil(saved) }
                if kind == "extend" { XCTAssertEqual(saved?.fixedTriggerDate, date) }
                if kind == "snooze" { XCTAssertEqual(saved?.snoozeCount, 1) }
                XCTAssertEqual(try row(b.id).state, .on)
                try await act(store, b.id, .off)
                try verifyRegistration()
                XCTAssertEqual(persistence.loadUserAlarms().first { $0.id == a.id }, saved)
            }
        }
    }

    func testPastTimeAndAlreadyRangToday() async throws {
        let calendar = Calendar.current
        for repeating in [false, true] {
            let occurrence = try await prepare(repeating ? .repeating : .kept)
            if repeating {
                try await ring(occurrence)
                try await finish(occurrence)
            }
            let a = occurrence.alarm
            try await act(occurrence.store, a.id, .off)
            try await act(occurrence.store, a.id, .on)
            XCTAssertEqual(try row(a.id).canSkip, repeating)
            let now = Date.now
            let snapshot = try persistence.widgetSnapshot(registrations: manager.alarms, now: now)
            let expected = calendar.nextDate(after: now, matching: DateComponents(hour: a.hour, minute: a.minute, second: 0),
                                             matchingPolicy: .nextTime)
            XCTAssertEqual(try manager.alarms.first { $0.id == a.id }?.schedule, .runtimeSchedule(for: a))
            XCTAssertEqual(references.reference(alarmKitID: a.id)?.expectedFireDate, expected)
            XCTAssertEqual(NextRingResolver.rings(in: snapshot, after: now, calendar: calendar).first?.date, expected)
        }
    }

    func testModifyNextBlocksSkipBeforeAndAfterRegularTime() async throws {
        let calendar = Calendar.current
        for offset in [-1800.0, 1800.0] {
            manager.resetRegistrations()
            let now = Date.now
            let regular = now.addingTimeInterval(offset)
            let modified = try XCTUnwrap(calendar.dateInterval(of: .minute, for: now.addingTimeInterval(7200))?.start)
            let bridge = UUID()
            let a = UserAlarm(trigger: .time(hour: calendar.component(.hour, from: regular),
                                             minute: calendar.component(.minute, from: regular)),
                              recurrence: .weekly(AlarmWeekday.allCases), nextTriggerOverrideDate: modified,
                              activeOverride: .init(kind: .modifyNext, bridgeAlarmIDs: [bridge], restoreAnchorDate: modified))
            persistence.saveUserAlarms([a])
            try await register(a, id: bridge, date: modified, schedule: .fixed(modified), settings: initialSettings)
            let store = launchStore()
            let before = try row(a.id)
            XCTAssertEqual(before.state, .on)
            XCTAssertEqual(before.hour, calendar.component(.hour, from: modified))
            XCTAssertFalse(before.canSkip)
            try await act(store, a.id, .skipNext)
            XCTAssertEqual(try row(a.id), before)
            try await act(store, a.id, .off)
            XCTAssertEqual(try row(a.id).state, .off)
        }
    }

    func testForcedRefreshAfterRefusalAndSuccess() async throws {
        let alarm = makeAlarm(.repeating)
        let store = try await makeStore([alarm])
        let storage = WidgetSnapshotStore(defaults: defaults)
        let reloads = AsyncStream<Void>.makeStream()
        let publisher = WidgetSnapshotPublisher(store: storage, read: { [manager, persistence] in
            try await persistence.widgetSnapshot(registrations: manager.alarms, now: .now)
        }, reload: { reloads.continuation.yield() })
        let oldHandler = AlarmWidgetAction.handler
        let oldPublisher = WidgetSnapshotPublisher.installed
        defer {
            AlarmWidgetAction.handler = oldHandler
            WidgetSnapshotPublisher.installed = oldPublisher
        }
        AlarmWidgetAction.handler = { id, target, revision, occurrence in
            await store.performWidgetAction(id: id, target: target, revision: revision, occurrence: occurrence)
        }
        WidgetSnapshotPublisher.installed = publisher
        let revision = try row(alarm.id).revision
        for token in [revision, revision, "bad"] {
            await AlarmWidgetAction.perform(id: alarm.id.uuidString, target: "off", revision: token)
            XCTAssertEqual(storage.read()?.rows.first?.state, .off)
        }
        reloads.continuation.finish()
        var count = 0
        for await _ in reloads.stream { count += 1 }
        XCTAssertEqual(count, 3)
    }
}

extension AlarmWidgetActionTests {
    func testDisposableCheckIsListedAndLocked() async throws {
        let occurrence = try await prepare(.disposable)
        try await startCheck(occurrence.store, occurrence.id)
        XCTAssertTrue(occurrence.store.regularAlarms.isEmpty)
        XCTAssertEqual(try row(occurrence.id).state, .wakeCheck)
        XCTAssertNil(occurrence.store.editableAlarm(id: occurrence.id))
    }

    func testCancelExpiredBridgeWhenSkippingAgain() async throws {
        let calendar = Calendar.current
        let now = Date.now
        let next = try XCTUnwrap(calendar.dateInterval(of: .minute, for: now.addingTimeInterval(7200))?.start)
        let previous = try XCTUnwrap(calendar.date(byAdding: .day, value: -1, to: next))
        for once in [false, true] {
            manager.resetRegistrations()
            let id = UUID()
            let alarm = UserAlarm(trigger: .time(hour: calendar.component(.hour, from: next),
                                                 minute: calendar.component(.minute, from: next)),
                                  recurrence: .weekly(AlarmWeekday.allCases), isEnabled: false,
                                  activeOverride: .init(kind: .skipNext, bridgeAlarmIDs: [id], restoreAnchorDate: previous))
            persistence.saveUserAlarms([alarm])
            try await register(alarm, id: id, date: next, schedule: .fixed(next), settings: initialSettings)
            let store = launchStore()
            if once { manager.failOnce.insert(id) } else { manager.failCancelIDs.insert(id) }
            XCTAssertEqual(try row(alarm.id).state, .on)
            try await act(store, alarm.id, .skipNext)
            XCTAssertEqual(try row(alarm.id).state, once ? .skipped : .mismatch)
            if once { XCTAssertEqual(try row(alarm.id).skippedDate, next) }
            let reopened = launchStore()
            await reopened.handleAppOpened()
            let snapshot = try persistence.widgetSnapshot(registrations: manager.alarms, now: now)
            let ring = NextRingResolver.rings(in: snapshot, after: now, calendar: calendar).first
            XCTAssertEqual(ring?.date, once ? calendar.date(byAdding: .day, value: 1, to: next) : next)
        }
    }
}

extension AlarmWidgetActionTests {
    func testAppCreationRecoversCorruptDataAndWidgetRefusesIt() async throws {
        let key = "OPENALARM_USER_ALARMS_V1"
        let alarm = makeAlarm(.kept)
        let store = try await makeStore([alarm])
        let revision = try row(alarm.id).revision
        let first = Data("corrupt".utf8)
        defaults.set(first, forKey: key)
        let calls = manager.calls
        await store.performWidgetAction(id: alarm.id, target: .off, revision: revision)
        XCTAssertEqual(manager.calls, calls)
        XCTAssertEqual(store.alarms, [alarm])
        XCTAssertEqual(defaults.data(forKey: key), first)
        XCTAssertEqual(defaults.data(forKey: AlarmPersistence.corruptUserAlarmsKey), first)
        defaults.set(Data("second corrupt blob".utf8), forKey: key)
        try await store.createAlarm(from: AlarmDraft(alarm: UserAlarm()))
        XCTAssertEqual(defaults.data(forKey: AlarmPersistence.corruptUserAlarmsKey), first)
        let saved = persistence.loadUserAlarms()
        XCTAssertEqual(saved.count, 2)
        XCTAssertTrue(saved.contains(alarm))
        XCTAssertEqual(saved, store.alarms)
        XCTAssertEqual(Set(manager.requests.keys), Set(saved.map(\.id)))
    }

    func testCreationDoesNotScheduleOnEncodeFailure() async throws {
        let store = launchStore()
        let calls = manager.calls
        do {
            try await store.scheduleTryOut(sharedSettings: initialSettings, after: .infinity)
            XCTFail("Expected an encoding error")
        } catch AlarmStoreError.scheduleFailed {}
        XCTAssertTrue(store.alarms.isEmpty)
        XCTAssertTrue(persistence.loadUserAlarms().isEmpty)
        XCTAssertEqual(manager.calls, calls)
    }

    func testLegacyAlarmHasStableWidgetRevision() async throws {
        let alarm = makeAlarm(.kept)
        let store = try await makeStore([alarm])
        let key = "OPENALARM_USER_ALARMS_V1"
        let data = try XCTUnwrap(defaults.data(forKey: key))
        var stored = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [[String: Any]])
        stored[0].removeValue(forKey: "updatedAt")
        defaults.set(try JSONSerialization.data(withJSONObject: stored), forKey: key)
        try await act(store, alarm.id, .off)
        XCTAssertEqual(try row(alarm.id).state, .off)
    }

    func testIntentMutationsAndRefusals() throws {
        let nap = makeAlarm(.nap)
        persistence.saveDefaultSharedSettings(initialSettings)
        persistence.saveUserAlarms([nap])
        let now = Date.now
        for count in 1...3 {
            guard case let .snoozed(updated, fire) = AlarmIntentLifecycle.snooze(
                id: nap.id, persistence: persistence, alarmManager: manager, defaults: defaults, now: now
            ) else { return XCTFail("Expected snooze") }
            XCTAssertEqual(updated.snoozeCount, count)
            XCTAssertEqual(updated.fixedTriggerDate, fire)
            XCTAssertEqual(persistence.loadUserAlarms(), [updated])
        }
        let before = persistence.loadUserAlarms()
        guard case .limitReached(let alarms) = AlarmIntentLifecycle.snooze(
            id: nap.id, persistence: persistence, alarmManager: manager, defaults: defaults
        ) else { return XCTFail("Expected limit") }
        XCTAssertEqual(alarms, before)
        XCTAssertEqual(persistence.loadUserAlarms(), before)
        let extended = try XCTUnwrap(AlarmIntentLifecycle.extendNap(id: nap.id, minutes: 5, persistence: persistence))
        XCTAssertEqual(extended.durationMinutes, 25)
        XCTAssertEqual(extended.fixedTriggerDate, before.first?.fixedTriggerDate?.addingTimeInterval(300))
        XCTAssertEqual(persistence.loadUserAlarms(), [extended])
        let key = "OPENALARM_USER_ALARMS_V1"
        for id in [UUID(), nap.id] {
            if id == nap.id { defaults.set(Data("corrupt".utf8), forKey: key) }
            let original = defaults.data(forKey: key)
            guard case .notFound = AlarmIntentLifecycle.snooze(id: id, persistence: persistence, alarmManager: manager, defaults: defaults)
            else { return XCTFail("Expected not found") }
            XCTAssertNil(AlarmIntentLifecycle.extendNap(id: id, minutes: 5, persistence: persistence))
            XCTAssertEqual(defaults.data(forKey: key), original)
        }
    }
}

extension AlarmWidgetActionTests {
    func testScheduledRegistrationsAreProtectedAcrossTheRing() async throws {
        let calendar = Calendar.current
        let ring = try XCTUnwrap(calendar.nextDate(
            after: .now, matching: DateComponents(hour: 12, minute: 0, second: 0), matchingPolicy: .nextTime
        ))
        for kind in [AlarmKind.kept, .repeating, .modified] {
            manager.resetRegistrations()
            var alarm = UserAlarm(trigger: .time(hour: 12, minute: 0),
                                  recurrence: kind == .kept ? .none : .weekly(AlarmWeekday.allCases))
            let registration = kind == .modified ? UUID() : alarm.id
            if kind == .modified {
                alarm.activeOverride = .init(kind: .modifyNext, bridgeAlarmIDs: [registration], restoreAnchorDate: ring)
                alarm.nextTriggerOverrideDate = ring
            }
            persistence.saveUserAlarms([alarm])
            try await register(alarm, id: registration, date: ring,
                               schedule: kind == .modified ? .fixed(ring) : .runtimeSchedule(for: alarm),
                               settings: initialSettings)
            let store = launchStore()
            let original = try XCTUnwrap(persistence.widgetSnapshot(
                registrations: manager.alarms, now: ring.addingTimeInterval(-30)
            ).rows.first)
            XCTAssertEqual(original.state, .on)
            let calls = manager.calls
            let reference = references.reference(alarmKitID: registration)
            for offset in [-2.0, -1, 0, 0.2, 9, 10] {
                let now = ring.addingTimeInterval(offset)
                XCTAssertTrue(AlarmWidgetEvidence.nearRing(try manager.alarms, now: now),
                              "\(kind) \(offset)")
                for target in AlarmWidgetTarget.allCases {
                    await store.performWidgetAction(id: alarm.id, target: target, revision: original.revision,
                                                    occurrence: original.nextOccurrence, now: { now })
                    XCTAssertEqual(manager.calls, calls, "\(kind) \(target) \(offset)")
                    XCTAssertEqual(store.alarms, [alarm])
                    XCTAssertEqual(persistence.loadUserAlarms(), [alarm])
                    XCTAssertEqual(references.reference(alarmKitID: registration), reference)
                    XCTAssertEqual(try manager.alarms.first?.state, .scheduled)
                }
            }
            await store.performWidgetAction(id: alarm.id, target: .off, revision: original.revision,
                                            now: { ring.addingTimeInterval(-30) })
            XCTAssertNil(manager.requests[registration])
            XCTAssertEqual(try row(alarm.id).state, .off)
        }
    }

    func testWidgetDoesNotRetryAnUnreadableFirstSnapshot() async throws {
        let a = makeAlarm(.repeating)
        let store = try await makeStore([a])
        let original = try row(a.id)
        let calls = manager.calls
        let reads = manager.readCount
        manager.failNextRead = true
        await store.performWidgetAction(id: a.id, target: .off, revision: original.revision)
        XCTAssertEqual(manager.readCount, reads + 1)
        XCTAssertEqual(manager.calls, calls)
        XCTAssertEqual(persistence.loadUserAlarms(), [a])
    }

    func testRunningReasonsAndRetainedBridges() {
        let now = Date.now
        let id = UUID()
        var alarm = makeAlarm(.repeating)
        alarm.activeOverride = .init(kind: .modifyNext, bridgeAlarmIDs: [id], restoreAnchorDate: now)
        alarm.snoozeCount = 1
        let reference = AlertReference(expectedFireDate: now.addingTimeInterval(60), ringtoneID: "", parentAlarmID: alarm.id)
        let session = WakeCheckSession(alarmID: alarm.id, cycle: 1, checkAt: now, deadlineAt: now, notificationID: "test")
        let current = AlarmRunningState(
            alarm: alarm, registrations: [.init(id: alarm.id, state: .alerting)], references: [id: reference],
            pendingParents: [alarm.id], session: session, now: now
        )
        XCTAssertEqual(current.reasons, [.ringing, .tasks, .wakeCheck])
        XCTAssertTrue(current.retainedBridges.isEmpty)
        let legacy = AlarmRunningState(
            alarm: alarm, registrations: nil, references: [id: reference], pendingParents: [],
            session: nil, now: now, awaitingMigration: true
        )
        XCTAssertEqual(legacy.reasons, [.snoozed])
        XCTAssertEqual(legacy.retainedBridges, [id])
        let due = AlarmRunningState(
            alarm: alarm, registrations: nil, references: [id: reference], pendingParents: [],
            session: nil, now: now.addingTimeInterval(65)
        )
        XCTAssertEqual(due.reasons, [.recentlyDue])
        XCTAssertEqual(due.retainedBridges, [id])
    }
}

extension AlarmWidgetActionTests {
    /// No ring is close to the real clock, which would refuse the action.
    private var distantHour: Int { (Calendar.current.component(.hour, from: .now) + 12) % 24 }

    func testRepeatedTapsFromOneSnapshotSkipOnce() async throws {
        let alarm = makeAlarm(.repeating, hour: distantHour)
        let store = try await makeStore([alarm])
        let shown = try row(alarm.id)
        let start = manager.calls.count
        manager.holdNextSchedule = true
        let held = expectation(description: "First bridge suspended")
        manager.onHold = { held.fulfill() }
        func skip() -> Task<Void, Never> {
            Task {
                await store.performWidgetAction(id: alarm.id, target: .skipNext, revision: shown.revision,
                                                occurrence: shown.nextOccurrence)
            }
        }
        let first = skip()
        let result = await XCTWaiter.fulfillment(of: [held], timeout: 3)
        XCTAssertEqual(result, .completed)
        let others = [skip(), skip()]
        await Task.yield()
        // Phase cleanup of the weekly registration, then the held bridge.
        XCTAssertEqual(manager.calls.dropFirst(start).prefix(2), [.stop(alarm.id), .cancel(alarm.id)])
        XCTAssertEqual(manager.calls.count, start + 3)
        manager.releaseSchedule()
        await first.value
        let saved = persistence.loadUserAlarms()
        for tap in others { await tap.value }

        let model = try XCTUnwrap(saved.first)
        let bridges = try XCTUnwrap(model.activeOverride?.bridgeAlarmIDs)
        XCTAssertTrue(model.isSkippingNext)
        XCTAssertEqual(model.activeOverride?.restoreAnchorDate, shown.nextOccurrence)
        XCTAssertEqual(persistence.loadUserAlarms(), saved)
        let calls = manager.calls.dropFirst(start)
        XCTAssertEqual(calls.filter { if case .schedule = $0 { true } else { false } }, bridges.map { .schedule($0) })
        XCTAssertEqual(calls.filter { if case .schedule = $0 { false } else { true } }, [.stop(alarm.id), .cancel(alarm.id)])
        XCTAssertEqual(Set(manager.requests.keys), Set(bridges))
    }

    func testOtherTargetsFromTheSameSnapshotAreRefusedAfterSkip() async throws {
        let alarm = makeAlarm(.repeating, hour: distantHour)
        let store = try await makeStore([alarm])
        let shown = try row(alarm.id)
        await store.performWidgetAction(id: alarm.id, target: .skipNext, revision: shown.revision,
                                        occurrence: shown.nextOccurrence)
        let skipped = try row(alarm.id)
        XCTAssertEqual(skipped.state, .skipped)
        let saved = persistence.loadUserAlarms()
        let calls = manager.calls
        for target in [AlarmWidgetTarget.undoSkip, .off] {
            await store.performWidgetAction(id: alarm.id, target: target, revision: shown.revision)
            XCTAssertEqual(manager.calls, calls, "\(target)")
            XCTAssertEqual(persistence.loadUserAlarms(), saved, "\(target)")
            XCTAssertEqual(try row(alarm.id), skipped, "\(target)")
        }

        await store.performWidgetAction(id: alarm.id, target: .undoSkip, revision: skipped.revision)
        XCTAssertEqual(try row(alarm.id).state, .on)
        XCTAssertEqual(Set(manager.requests.keys), [alarm.id])
        let restored = persistence.loadUserAlarms()
        let restoredCalls = manager.calls
        await store.performWidgetAction(id: alarm.id, target: .undoSkip, revision: skipped.revision)
        XCTAssertEqual(manager.calls, restoredCalls)
        XCTAssertEqual(persistence.loadUserAlarms(), restored)
    }

    func testEachActionPublishesOnlyItsFinalSnapshot() async throws {
        let alarm = makeAlarm(.repeating, hour: distantHour)
        let store = try await makeStore([alarm])
        let storage = WidgetSnapshotStore(defaults: defaults)
        let writes = AsyncStream<Row.State?>.makeStream()
        let publisher = WidgetSnapshotPublisher(store: storage, read: { [manager, persistence] in
            try await persistence.widgetSnapshot(registrations: manager.alarms, now: .now)
        }, reload: { writes.continuation.yield(storage.read()?.rows.first?.state) })
        let oldHandler = AlarmWidgetAction.handler
        let oldPublisher = WidgetSnapshotPublisher.installed
        defer {
            AlarmWidgetAction.handler = oldHandler
            WidgetSnapshotPublisher.installed = oldPublisher
        }
        AlarmWidgetAction.handler = { id, target, revision, occurrence in
            await store.performWidgetAction(id: id, target: target, revision: revision, occurrence: occurrence)
        }
        WidgetSnapshotPublisher.installed = publisher
        publisher.observeChanges(in: .default, significantTimeChange: .init("testTimeChange"))
        await publisher.refresh().value
        // Give an interim refresh time to finish between two AlarmKit calls.
        manager.beforeWrite = { _ in try await Task.sleep(for: .milliseconds(50)) }
        for target in [AlarmWidgetTarget.skipNext, .undoSkip, .off, .on] {
            let shown = try row(alarm.id)
            await AlarmWidgetAction.perform(id: alarm.id.uuidString, target: target.rawValue,
                                            revision: shown.revision, occurrence: shown.nextOccurrence)
            // The observer reports each save from a later main actor job.
            try await Task.sleep(for: .milliseconds(50))
            await publisher.refresh().value
        }
        manager.beforeWrite = nil
        writes.continuation.finish()
        var states: [Row.State?] = []
        for await state in writes.stream { states.append(state) }
        XCTAssertEqual(states, [.on, .skipped, .on, .off, .on])
    }

    func testReadOverlappedByAnActionIsNotPublished() async throws {
        let storage = WidgetSnapshotStore(defaults: defaults)
        let fire = Date.now.addingTimeInterval(7200)
        let ring = WidgetSnapshot.Ring(alarmID: UUID(), isNap: false, name: "", schedule: .fixed(fire))
        let rings = OSAllocatedUnfairLock(initialState: [ring])
        let reads = OSAllocatedUnfairLock(initialState: 0)
        let reading = AsyncStream<Void>.makeStream()
        let resume = AsyncStream<Void>.makeStream()
        let writes = AsyncStream<Int?>.makeStream()
        let publisher = WidgetSnapshotPublisher(store: storage, read: {
            let snapshot = WidgetSnapshot(publishedAt: .now, rings: rings.withLock { $0 })
            if reads.withLock({ $0 += 1; return $0 }) == 1 {
                reading.continuation.yield()
                for await _ in resume.stream { break }
            }
            return snapshot
        }, reload: { writes.continuation.yield(storage.read()?.rings.count) })
        let refresh = publisher.refresh()
        for await _ in reading.stream { break }
        let started = AsyncStream<Void>.makeStream()
        let action = Task {
            await publisher.refresh {
                rings.withLock { $0 = [] }
                started.continuation.yield()
            }
        }
        for await _ in started.stream { break }
        resume.continuation.yield()
        await action.value
        await refresh.value
        writes.continuation.finish()
        var counts: [Int?] = []
        for await count in writes.stream { counts.append(count) }
        XCTAssertEqual(counts, [0])
        XCTAssertEqual(storage.read()?.rings, [])
    }

    func testHangingActionDelaysRefreshesOnlyForTheLimit() async throws {
        let storage = WidgetSnapshotStore(defaults: defaults)
        let publisher = WidgetSnapshotPublisher(store: storage, read: { .init(publishedAt: .now, rings: []) },
                                                reload: {}, actionWait: .milliseconds(200))
        let started = AsyncStream<Void>.makeStream()
        let resume = AsyncStream<Void>.makeStream()
        let action = Task {
            await publisher.refresh {
                started.continuation.yield()
                for await _ in resume.stream { break }
            }
        }
        for await _ in started.stream { break }
        let published = expectation(description: "Published while the action hangs")
        let refresh = Task {
            await publisher.refresh().value
            published.fulfill()
        }
        let result = await XCTWaiter.fulfillment(of: [published], timeout: 10)
        XCTAssertEqual(result, .completed)
        XCTAssertNotNil(storage.read())
        resume.continuation.yield()
        await action.value
        await refresh.value
    }
}
