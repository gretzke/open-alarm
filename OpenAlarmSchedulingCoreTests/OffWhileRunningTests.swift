import Combine
import XCTest

@testable import OpenAlarmSchedulingCore

@MainActor
final class OffWhileRunningTests: ActiveOccurrenceTestCase {
    private enum Phase: CaseIterable { case ring, snooze, tasks, check }
    private let kinds: [AlarmKind] = [.kept, .disposable, .repeating, .modified]

    private func slot(_ id: UUID) -> UUID? {
        BackstopSlotStore.backstopID(forParent: id, defaults: defaults)
    }

    private func snapshot(at now: Date = .now) throws -> WidgetSnapshot {
        try persistence.widgetSnapshot(registrations: manager.alarms, now: now)
    }

    // Exercise the intent mutation and the fixed registration made by SnoozeIntent.
    private func lockScreenSnooze(_ o: Occurrence) async throws {
        guard case let .snoozed(alarm, date) = AlarmIntentLifecycle.snooze(
            id: o.id, persistence: persistence, alarmManager: manager, defaults: defaults
        ) else { return XCTFail("Snooze lost its parent") }
        let settings = persistence.loadDefaultSharedSettings()
        references.record(.init(expectedFireDate: date, ringtoneID: settings.ringtoneID,
                                parentAlarmID: alarm.id, isSnooze: true), alarmKitID: o.id)
        try? manager.stop(id: o.id)
        try? manager.cancel(id: o.id)
        try await manager.schedule(id: o.id, configuration: o.id == alarm.id
            ? .primary(alarm, .fixed(date), settings, forceDisableSnooze: false, ringtoneID: settings.ringtoneID)
            : .bridge(alarm, bridgeID: o.id, .fixed(date), settings, ringtoneID: settings.ringtoneID))
    }

    private func begin(_ kind: AlarmKind, _ phase: Phase, tasks: Bool = true, check: Bool = true) async throws -> Occurrence {
        let o = try await prepare(kind)
        if !tasks || !check {
            var settings = initialSettings
            settings.tasksEnabled = tasks
            settings.wakeUpCheckEnabled = check
            persistence.saveDefaultSharedSettings(settings)
        }
        let run = Occurrence(kind: kind, alarm: o.alarm, store: launchStore())
        try await ring(run)
        switch phase {
        case .ring: break
        case .snooze:
            try await lockScreenSnooze(run)
            await run.store.handleAppOpened()
        case .tasks, .check:
            try await stopForTasks(run)
            if phase == .check {
                await run.store.completeDisarmChallenge(for: run.alarm.id)
                XCTAssertEqual(run.store.wakeCheckSessions[run.alarm.id]?.cycle, 1)
            }
        }
        return run
    }

    private func protect(_ o: Occurrence, _ phase: Phase, action: () async throws -> Void) async throws {
        let parent = o.alarm.id
        let protected = [phase == .ring || phase == .snooze ? o.id : nil, slot(parent),
                         o.store.wakeCheckSessions[parent]?.backupID].compactMap { $0 }
        let pending = persistence.loadPendingDisarmAlarmIDs()
        let session = persistence.loadWakeCheckSessions()[parent]
        let changes = notifications.changes
        let start = manager.calls.count
        let reference = references.reference(alarmKitID: o.id)
        try await action()
        for id in protected {
            let calls = manager.calls.dropFirst(start)
            XCTAssertFalse(calls.contains(.stop(id)) || calls.contains(.cancel(id)) || calls.contains(.schedule(id)),
                           "\(o.kind) \(phase) \(calls)")
            XCTAssertNotNil(manager.requests[id])
        }
        if phase == .ring || phase == .snooze { XCTAssertEqual(references.reference(alarmKitID: o.id), reference) }
        XCTAssertEqual(persistence.loadPendingDisarmAlarmIDs(), pending)
        XCTAssertEqual(persistence.loadWakeCheckSessions()[parent], session)
        XCTAssertEqual(notifications.changes, changes)
        if phase == .tasks { XCTAssertEqual(o.store.disarmPresentation?.id, parent) }
    }

    private func turnOff(_ o: Occurrence, _ phase: Phase) async throws {
        let current = try XCTUnwrap(persistence.loadUserAlarms().first)
        let state = try XCTUnwrap(snapshot().rows.first?.state)
        XCTAssertTrue(state.running)
        XCTAssertNil(o.store.pendingOffStates[current.id])
        try await protect(o, phase) { try await o.store.setAlarmEnabled(current, enabled: false) }
        let off = try XCTUnwrap(o.store.alarms.first)
        XCTAssertFalse(off.isEnabled)
        XCTAssertTrue(off.isFullyDisabled)
        XCTAssertEqual(off.snoozeCount, current.snoozeCount)
        XCTAssertEqual(off.lifecycleState, current.lifecycleState)
        XCTAssertEqual(persistence.loadUserAlarms(), [off])
        let row = try XCTUnwrap(snapshot().rows.first)
        XCTAssertEqual(row.state, state)
        XCTAssertEqual(o.store.pendingOffStates[current.id], state)
        XCTAssertFalse(AlarmWidgetTarget.allCases.contains(where: row.allows))
        XCTAssertNil(BridgeDateCalculator.nextRunDate(for: off, after: .now))
        if phase != .snooze { XCTAssertTrue(try snapshot().rings.isEmpty) }
    }

    private func finishOff(_ o: Occurrence, _ phase: Phase, check: Bool = true) async throws {
        let id = o.alarm.id
        if phase == .ring || phase == .snooze {
            if phase == .snooze { try await ring(o, observed: false) }
            try await lockScreenSnooze(o)
            try await ring(o, observed: false)
            try await performStopIntent(o.id)
        }
        let store = launchStore()
        await store.handleAppOpened()
        if phase != .check {
            XCTAssertEqual(Set(manager.requests.keys), [try XCTUnwrap(slot(id))])
            XCTAssertEqual(store.disarmPresentation?.id, id)
            await store.completeDisarmChallenge(for: id)
        }
        if check {
            XCTAssertEqual(store.wakeCheckSessions[id]?.cycle, 1)
            XCTAssertEqual(Set(manager.requests.keys), [id])
            var sessions = persistence.loadWakeCheckSessions()
            sessions[id]?.deadlineAt = .now.addingTimeInterval(-1)
            sessions[id]?.checkAt = .now.addingTimeInterval(-91)
            persistence.saveWakeCheckSessions(sessions)
            manager.alerting.insert(id)
            try await performStopIntent(id)
            XCTAssertEqual(Set(manager.requests.keys), [try XCTUnwrap(slot(id))])
            await store.handleAppOpened()
            XCTAssertEqual(store.disarmPresentation?.id, id)
            await store.completeDisarmChallenge(for: id)
            XCTAssertEqual(store.wakeCheckSessions[id]?.cycle, 2)
            await store.confirmWakeUpCheck(for: id)
        }
        XCTAssertEqual(store.alarms.first?.isEnabled, false)
        XCTAssertTrue(manager.requests.isEmpty)
        XCTAssertNil(slot(id))
        XCTAssertTrue(persistence.loadWakeCheckSessions().isEmpty)
        XCTAssertTrue(persistence.loadPendingDisarmAlarmIDs().isEmpty)
        XCTAssertNil(store.disarmPresentation)
        XCTAssertNil(store.pendingOffStates[id])
        XCTAssertEqual(persistence.loadUserAlarms(), store.alarms)
    }

    func testOffThroughReopenSettingsSnoozeBackupAndSecondCycle() async throws {
        for kind in kinds {
            for phase in Phase.allCases {
                let o = try await begin(kind, phase)
                try await turnOff(o, phase)
                let calls = manager.calls
                let reopened = launchStore()
                await reopened.handleAppOpened()
                XCTAssertEqual(reopened.pendingOffStates[o.alarm.id], try snapshot().rows.first?.state)
                XCTAssertTrue(reopened.isRunning(try XCTUnwrap(reopened.alarms.first)))
                try await changeSettings(.init(kind: kind, alarm: o.alarm, store: reopened))
                var settings = reopened.defaultSharedSettings
                settings.volume = AlarmVolumeSettings(targetPercent: settings.volume.targetPercent + 1)
                reopened.updateDefaultSharedSettings(settings)
                await reopened.settingsRescheduleTask?.value
                await reopened.forceRescheduleAlarm(o.alarm)
                XCTAssertEqual(manager.calls, calls)
                try await finishOff(o, phase)
            }
        }
    }

    func testEitherTasksOrCheckAloneDefersOff() async throws {
        for kind in kinds {
            for check in [false, true] {
                for phase in [Phase.ring, .snooze, .tasks] {
                    let o = try await begin(kind, phase, tasks: !check, check: check)
                    try await turnOff(o, phase)
                    try await finishOff(o, phase, check: check)
                }
            }
        }
    }

    func testOffEndsPlainRingAndSnooze() async throws {
        for kind in kinds {
            for phase in [Phase.ring, .snooze] {
                let o = try await begin(kind, phase, tasks: false, check: false)
                try await o.store.setAlarmEnabled(o.alarm, enabled: false)
                XCTAssertTrue(manager.requests.isEmpty)
                XCTAssertTrue(manager.alerting.isEmpty)
                XCTAssertNil(o.store.alarms.first?.activeOverride)
                try await o.store.setAlarmEnabled(o.alarm, enabled: true)
                XCTAssertEqual(Set(manager.requests.keys), [o.alarm.id])
            }
        }
    }

    func testOnRestoresOnlyTheNextRingAndOffAgainKeepsTheRun() async throws {
        for kind in kinds {
            for phase in Phase.allCases {
                let o = try await begin(kind, phase)
                try await turnOff(o, phase)
                let parent = o.alarm.id
                try await protect(o, phase) { try await o.store.setAlarmEnabled(o.alarm, enabled: true) }
                if o.alarm.isRepeating && (phase == .tasks || (kind == .modified && phase != .check)) {
                    assertRegistration(o, schedule: .runtimeSchedule(for: o.alarm), settings: initialSettings, id: parent)
                }
                if !o.alarm.isRepeating {
                    XCTAssertEqual(o.store.hasPendingEdit(parent), false)
                    if phase == .tasks { XCTAssertNil(manager.requests[parent]) }
                }
                try await turnOff(o, phase)
                try await finishOff(o, phase)
            }
        }
    }

    func testOnAndEditOutcomes() async throws {
        for kind in kinds {
            for phase in Phase.allCases {
                for edit in [false, true] {
                    let o = try await begin(kind, phase)
                    let parent = o.alarm.id
                    try await turnOff(o, phase)
                    try await protect(o, phase) {
                        if edit {
                            var draft = AlarmDraft(alarm: o.alarm)
                            draft.time = o.alarm.isRepeating ? weeklyEditTime() : .now.addingTimeInterval(7200)
                            try await o.store.updateAlarm(o.alarm, with: draft)
                        } else {
                            try await o.store.setAlarmEnabled(o.alarm, enabled: true)
                        }
                    }
                    let model = try XCTUnwrap(o.store.alarms.first)
                    XCTAssertTrue(model.isEnabled)
                    if phase == .snooze { try await ring(o, observed: false) }
                    if phase == .snooze || phase == .ring {
                        try await performStopIntent(o.id)
                        if model.isRepeating {
                            assertRegistration(o, schedule: .runtimeSchedule(for: model), settings: initialSettings, id: parent)
                        }
                        await o.store.handleAppOpened()
                    }
                    if phase != .check {
                        XCTAssertEqual(o.store.disarmPresentation?.id, parent)
                        await o.store.completeDisarmChallenge(for: parent)
                    }
                    await o.store.confirmWakeUpCheck(for: parent)
                    if edit || model.isRepeating {
                        assertRegistration(o, schedule: .runtimeSchedule(for: model), settings: initialSettings, id: parent)
                        XCTAssertEqual(Set(manager.requests.keys), [parent])
                    } else {
                        assertOutcome(kind.outcome, o.store, parent)
                    }
                }
            }
        }
    }

    func testOnKeepsOneTimeEditIncludingSeparateBackup() async throws {
        for kind in [AlarmKind.kept, .disposable] {
            for phase in Phase.allCases {
                let o = try await begin(kind, phase == .snooze ? .snooze : .ring)
                var draft = AlarmDraft(alarm: o.alarm)
                draft.time = .now.addingTimeInterval(7200)
                try await o.store.updateAlarm(o.alarm, with: draft)
                let edited = try XCTUnwrap(o.store.alarms.first)
                if phase == .tasks || phase == .check { try await stopForTasks(o) }
                if phase == .check { await o.store.completeDisarmChallenge(for: o.id) }
                let backup = o.store.wakeCheckSessions[o.id]?.separateBackupID
                if phase == .check { XCTAssertNotNil(backup) }
                try await turnOff(o, phase)
                XCTAssertNil(o.store.alarms.first?.armedEditDate)
                XCTAssertEqual(o.store.hasPendingEdit(o.id), true)
                if phase == .tasks || phase == .check { XCTAssertNil(manager.requests[o.id]) }
                try await protect(o, phase) { try await o.store.setAlarmEnabled(o.alarm, enabled: true) }
                if phase == .tasks || phase == .check {
                    XCTAssertTrue(try XCTUnwrap(o.store.alarms.first).hasArmedEdit)
                    assertRegistration(o, schedule: .runtimeSchedule(for: edited), settings: initialSettings)
                } else {
                    if phase == .snooze { try await ring(o, observed: false) }
                    try await stopForTasks(o)
                }
                if phase != .check { await o.store.completeDisarmChallenge(for: o.id) }
                await o.store.confirmWakeUpCheck(for: o.id)
                assertRegistration(o, schedule: .runtimeSchedule(for: edited), settings: initialSettings)
                XCTAssertEqual(Set(manager.requests.keys), [o.id])
            }
        }
    }

    func testSkipNextAndNextTimeOnlyKeepRunAndTasks() async throws {
        for kind in [AlarmKind.repeating, .modified] {
            for phase in Phase.allCases {
                for skip in [true, false] {
                    let o = try await begin(kind, phase)
                    try await protect(o, phase) {
                        if skip {
                            try await o.store.setAlarmEnabled(o.alarm, enabled: false, skipNext: true)
                        } else {
                            try await o.store.updateNextAlarmOccurrence(o.alarm, with: AlarmDraft(alarm: o.alarm))
                        }
                    }
                    XCTAssertEqual(o.store.alarms.first?.activeOverride?.kind, skip ? .skipNext : .modifyNext)
                    if phase == .check {
                        XCTAssertNotNil(o.store.wakeCheckSessions[o.alarm.id])
                    } else {
                        if phase == .snooze { try await ring(o, observed: false) }
                        if phase != .tasks { try await performStopIntent(o.id) }
                        let reopened = launchStore()
                        await reopened.handleAppOpened()
                        XCTAssertEqual(reopened.disarmPresentation?.tasks, initialSettings.tasks)
                        XCTAssertNotNil(slot(o.alarm.id))
                        await reopened.completeDisarmChallenge(for: o.alarm.id)
                        XCTAssertNotNil(reopened.wakeCheckSessions[o.alarm.id])
                    }
                }
            }
        }
    }

    func testDeleteRemovesRunAndFutureRegistrations() async throws {
        for kind in kinds {
            for phase in Phase.allCases {
                let o = try await begin(kind, phase)
                o.store.deleteAlarm(o.alarm)
                XCTAssertTrue(manager.requests.isEmpty)
                XCTAssertNil(o.store.disarmPresentation)
                XCTAssertTrue(persistence.loadUserAlarms().isEmpty)
                XCTAssertFalse(persistence.loadPendingDisarmAlarmIDs().contains(o.alarm.id))
                XCTAssertNil(slot(o.alarm.id))
                XCTAssertTrue(persistence.loadWakeCheckSessions().isEmpty)
            }
        }
    }

    private func sendUpdate(_ manager: FinishAlarmManager) async throws {
        let (stream, continuation) = AsyncStream<[ScheduledAlarm]>.makeStream()
        manager.updates = stream
        defer { manager.updates = nil }
        let store = launchStore(manager: manager)
        let delivered = expectation(description: "Applied registration update")
        let observation = store.$remoteStates.dropFirst().sink { _ in
            DispatchQueue.main.async { delivered.fulfill() }
        }
        continuation.yield(try manager.alarms)
        continuation.finish()
        await fulfillment(of: [delivered], timeout: 2)
        observation.cancel()
    }

    func testLimitAndBackstopStopKeepOnlyThisRun() async throws {
        for kind in kinds {
            let o = try await begin(kind, .ring)
            try await turnOff(o, .ring)
            let parent = o.alarm.id
            for _ in 0..<3 {
                try await lockScreenSnooze(o)
                try await ring(o, observed: false)
            }
            guard case .limitReached(let alarms) = AlarmIntentLifecycle.snooze(
                id: o.id, persistence: persistence, alarmManager: manager, defaults: defaults
            ) else { return XCTFail("Expected the snooze limit") }
            await AlarmIntentLifecycle.routeLimitReachedToDisarm(
                intentID: o.id, alarms: alarms, persistence: persistence, alarmManager: manager, defaults: defaults
            )
            let backstop = try XCTUnwrap(slot(parent))
            XCTAssertEqual(Set(manager.requests.keys), [backstop])
            manager.alerting.insert(backstop)
            let store = launchStore()
            XCTAssertEqual(store.pendingOffStates[parent], .ringing)
            XCTAssertEqual(try snapshot().rows.first?.state, .ringing)
            try await performStopIntent(backstop)
            let replacement = try XCTUnwrap(slot(parent))
            XCTAssertNotEqual(backstop, replacement)
            XCTAssertEqual(Set(manager.requests.keys), [replacement])
            await store.handleAppOpened()
            XCTAssertEqual(store.pendingOffStates[parent], .tasks)
            XCTAssertEqual(store.disarmPresentation?.tasks, initialSettings.tasks)
            await store.completeDisarmChallenge(for: parent)
            XCTAssertEqual(store.pendingOffStates[parent], .wakeCheck)
            await store.confirmWakeUpCheck(for: parent)
            XCTAssertNil(store.pendingOffStates[parent])
            XCTAssertTrue(manager.requests.isEmpty)
            XCTAssertTrue(persistence.loadPendingDisarmAlarmIDs().isEmpty)
        }
    }

    func testOffThenStopWhileClosedDropsWeeklyBeforeOpening() async throws {
        let o = try await begin(.repeating, .ring)
        try await turnOff(o, .ring)
        try await performStopIntent(o.id)
        XCTAssertEqual(Set(manager.requests.keys), [try XCTUnwrap(slot(o.id))])
        XCTAssertTrue(try snapshot().rings.isEmpty)
        XCTAssertEqual(try snapshot().rows.first?.state, .tasks)
        try await finishOff(o, .tasks)
    }

    func testOffUnansweredWeeklyFinishesOnUpdateOpenOrOn() async throws {
        for path in ["update", "open", "on"] {
            let o = try await prepare(.repeating, age: 1800)
            try await ring(o)
            try await turnOff(o, .ring)
            manager.alerting.remove(o.id)
            XCTAssertTrue(try snapshot().rings.isEmpty)
            if path == "on" {
                try await o.store.setAlarmEnabled(o.alarm, enabled: true)
                XCTAssertEqual(manager.calls.last, .schedule(o.id))
                assertRegistration(o, schedule: .runtimeSchedule(for: o.alarm), settings: initialSettings)
            } else if path == "open" {
                let copy = manager.copyForAppOpen()
                await launchStore(manager: copy).handleAppOpened()
                XCTAssertTrue(copy.requests.isEmpty)
            } else {
                try await sendUpdate(manager)
                XCTAssertTrue(manager.requests.isEmpty)
            }
        }
    }

    func testWeeklyGuardAndFailedStopReadOrCancel() async throws {
        for failure in ["read", "cancel", "guard"] {
            let o = try await prepare(.repeating, age: 1800)
            if failure == "guard" {
                guardTime = try XCTUnwrap(references.reference(alarmKitID: o.id)?.expectedFireDate).addingTimeInterval(2)
                try await o.store.setAlarmEnabled(o.alarm, enabled: false)
                XCTAssertTrue(try snapshot(at: XCTUnwrap(guardTime)).rings.isEmpty)
                XCTAssertNotNil(manager.requests[o.id])
                guardTime = nil
            } else {
                try await ring(o)
                try await turnOff(o, .ring)
            }
            manager.alerting.insert(o.id)
            if failure == "cancel" { manager.failOnce.insert(o.id) }
            if failure == "read" {
                manager.afterSchedule = { [weak manager] _ in manager?.failNextRead = true }
            }
            try await performStopIntent(o.id)
            manager.afterSchedule = nil
            XCTAssertTrue(try snapshot().rings.isEmpty)
            if failure == "cancel" {
                XCTAssertNotNil(manager.requests[o.id])
                await o.store.handleAppOpened()
                await o.store.completeDisarmChallenge(for: o.id)
                await o.store.confirmWakeUpCheck(for: o.id)
                await launchStore().handleAppOpened()
                XCTAssertTrue(manager.requests.isEmpty)
            } else {
                XCTAssertEqual(Set(manager.requests.keys), [try XCTUnwrap(slot(o.id))])
            }
        }
    }

    func testCancelRetriesAndRetainsUnconfirmedBridgeUntilOpen() async throws {
        let o = try await prepare(.modified, age: 1800)
        try await ring(o)
        let ids = try XCTUnwrap(o.alarm.activeOverride?.bridgeAlarmIDs)
        manager.failOnce.insert(ids[1])
        manager.failCancelIDs.insert(ids[2])
        manager.onCancel = { [weak self] _ in XCTAssertEqual(self?.persistence.loadUserAlarms().first?.isEnabled, false) }
        try await o.store.setAlarmEnabled(o.alarm, enabled: false)
        XCTAssertEqual(Set(manager.requests.keys), [o.id, ids[2]])
        XCTAssertEqual(persistence.loadUserAlarms().first?.activeOverride?.bridgeAlarmIDs, [o.id, ids[2]])
        manager.failCancelIDs.removeAll()
        manager.alerting.remove(o.id)
        manager.failRead = true
        await o.store.handleAppOpened()
        XCTAssertNotNil(manager.requests[ids[2]])
        manager.failRead = false
        await launchStore().handleAppOpened()
        XCTAssertTrue(manager.requests.isEmpty)
        XCTAssertNil(persistence.loadUserAlarms().first?.activeOverride)
    }

    func testDueSnoozeSurvivesOpenAndUpdate() async throws {
        for kind in [AlarmKind.kept, .disposable] {
            let o = try await begin(kind, .snooze)
            try await turnOff(o, .snooze)
            try makeDue(o.id)
            let date = try XCTUnwrap(references.reference(alarmKitID: o.id)).expectedFireDate
            try await manager.schedule(id: o.id, configuration: .primary(
                o.alarm, .fixed(date), initialSettings, forceDisableSnooze: false, ringtoneID: initialSettings.ringtoneID
            ))
            let calls = manager.calls
            try await sendUpdate(manager)
            await launchStore().handleAppOpened()
            XCTAssertEqual(manager.calls, calls)
            XCTAssertNotNil(manager.requests[o.id])
        }
    }

    func testUnchangedEditorAndDelayedSnoozeKeepBridgeIncludingSkip() async throws {
        for kind in [OverrideKind.skipNext, .modifyNext] {
            let o = try await prepare(.modified, overrideKind: kind)
            try await ring(o)
            try await turnOff(o, .ring)
            let off = try XCTUnwrap(o.store.alarms.first)
            XCTAssertEqual(off.activeOverride?.bridgeAlarmIDs, [o.id])
            XCTAssertEqual(off.activeOverride?.kind, .modifyNext)
            XCTAssertNil(off.nextTriggerOverrideDate)
            try await o.store.removeNextOccurrenceOverride(off)
            XCTAssertEqual(persistence.loadUserAlarms(), [off])
            manager.alerting.remove(o.id)
            try await sendUpdate(manager)
            await launchStore().handleAppOpened()
            XCTAssertEqual(persistence.loadUserAlarms(), [off])
            try await lockScreenSnooze(o)
            try await finishOff(o, .snooze)
        }
    }

    func testConfirmationKeepsEditedBridge() async throws {
        for off in [false, true] {
            for snoozed in [false, true] {
                let o = try await begin(.repeating, .check)
                try await o.store.updateNextAlarmOccurrence(o.alarm, with: AlarmDraft(alarm: o.alarm))
                let bridge = Occurrence(kind: .modified, alarm: try XCTUnwrap(o.store.alarms.first), store: o.store)
                try makeDue(bridge.id)
                try await ring(bridge, observed: false)
                if snoozed { try await lockScreenSnooze(bridge) }
                if off {
                    try await turnOff(bridge, snoozed ? .snooze : .ring)
                } else {
                    try await edit(o.store, bridge.alarm)
                }
                XCTAssertEqual(o.store.hasPendingEdit(o.id), true)
                await o.store.confirmWakeUpCheck(for: o.id)
                XCTAssertEqual(o.store.alarms.first?.activeOverride?.bridgeAlarmIDs, [bridge.id])
                XCTAssertNotNil(manager.requests[bridge.id])
                XCTAssertEqual(manager.alerting.contains(bridge.id), !snoozed)
            }
        }
    }

    private final class CountingDefaults: UserDefaults {
        var writes = 0

        override func set(_ value: Any?, forKey key: String) {
            if key == "OPENALARM_USER_ALARMS_V1" { writes += 1 }
            super.set(value, forKey: key)
        }
    }

    func testIdleCompletedAndSkippedAreUnchanged() async throws {
        let counted = try XCTUnwrap(CountingDefaults(suiteName: suite))
        defaults = counted
        for skipped in [false, true] {
            let o = try await prepare(.repeating)
            try await o.store.setAlarmEnabled(o.alarm, enabled: false, skipNext: skipped)
            var kept = makeAlarm(.kept)
            kept.isEnabled = false
            kept.lifecycleState = .completed
            persistence.saveUserAlarms(o.store.alarms + [kept])
            counted.writes = 0
            let calls = manager.calls
            try await sendUpdate(manager)
            await launchStore().handleAppOpened()
            XCTAssertEqual(counted.writes, 0)
            XCTAssertEqual(manager.calls, calls)
            XCTAssertEqual(manager.requests.count, skipped ? 5 : 0)
        }
    }

    func testReviewUnanswered() async throws {
        let o = try await begin(.repeating, .ring)
        try await turnOff(o, .ring)
        manager.alerting.remove(o.id)
        let due = try XCTUnwrap(references.reference(alarmKitID: o.id)?.expectedFireDate)
        let resumed = UserAlarm(trigger: o.alarm.trigger, recurrence: o.alarm.recurrence)
        persistence.saveUserAlarms(persistence.loadUserAlarms() + [resumed])
        try await register(resumed, id: resumed.id, date: due, schedule: .runtimeSchedule(for: resumed), settings: initialSettings)
        manager.alerting.insert(resumed.id)
        try await o.store.setAlarmEnabled(resumed, enabled: false)
        manager.alerting.remove(resumed.id)

        let end = due.addingTimeInterval(SchedulingConstants.dueBridgeGraceSeconds)
        guardTime = end.addingTimeInterval(-0.2)
        await o.store.handleAppOpened()
        XCTAssertNotNil(manager.requests[o.id])
        try await o.store.setAlarmEnabled(resumed, enabled: true)
        let removed = expectation(description: "Grace expired without another update")
        manager.onCancel = { if $0 == o.id { removed.fulfill() } }
        guardTime = end
        await fulfillment(of: [removed], timeout: 2)
        XCTAssertNil(manager.requests[o.id])
        XCTAssertNotNil(manager.requests[resumed.id])
    }

    func testReviewFailedStop() async throws {
        let o = try await begin(.repeating, .ring)
        try await turnOff(o, .ring)
        manager.failOnce.insert(o.id)
        try await performStopIntent(o.id)
        await launchStore().handleAppOpened()
        XCTAssertFalse(manager.requests.keys.contains(o.id), "weekly remains with open tasks")
    }

    func testReviewArmed() async throws {
        let o = try await begin(.kept, .ring)
        var draft = AlarmDraft(alarm: o.alarm)
        draft.time = .now.addingTimeInterval(7200)
        try await o.store.updateAlarm(o.alarm, with: draft)
        try await stopForTasks(o)
        manager.failCancelIDs.insert(o.id)
        try await o.store.setAlarmEnabled(o.alarm, enabled: false)
        XCTAssertTrue(try XCTUnwrap(persistence.loadUserAlarms().first).hasArmedEdit)
        manager.failCancelIDs.removeAll()
        await launchStore().handleAppOpened()
        XCTAssertNil(persistence.loadUserAlarms().first?.armedEditDate)
        XCTAssertNil(manager.requests[o.id])
        XCTAssertNotNil(slot(o.id))
    }

    func testReviewSnoozeGap() async throws {
        let o = try await begin(.repeating, .ring)
        try await turnOff(o, .ring)
        _ = try await snooze(o, duringGap: {
            try await o.store.setAlarmEnabled(o.alarm, enabled: true)
            XCTAssertFalse(self.manager.requests.keys.contains(o.id), "parent slot taken during snooze")
        })
    }

    func testReviewBridgeOnAfterGap() async throws {
        let o = try await begin(.modified, .ring)
        try await turnOff(o, .ring)
        manager.expireUnansweredOneShot(o.id)
        await o.store.handleAppOpened()
        try await o.store.setAlarmEnabled(o.alarm, enabled: true)
        XCTAssertNotNil(manager.requests[o.alarm.id])
        XCTAssertEqual(o.store.alarms.first?.activeOverride?.bridgeAlarmIDs, [o.id])
        try await lockScreenSnooze(o)
        XCTAssertNotNil(manager.requests[o.id])
    }

    func testReviewBridgeLateSnooze() async throws {
        let o = try await begin(.repeating, .check)
        try await o.store.updateNextAlarmOccurrence(o.alarm, with: AlarmDraft(alarm: o.alarm))
        let bridge = Occurrence(kind: .modified, alarm: try XCTUnwrap(o.store.alarms.first), store: o.store)
        try makeDue(bridge.id)
        try await ring(bridge, observed: false)
        try await turnOff(bridge, .ring)
        manager.expireUnansweredOneShot(bridge.id)
        await o.store.confirmWakeUpCheck(for: o.id)
        try await lockScreenSnooze(bridge)
        XCTAssertNotNil(manager.requests[bridge.id])
    }

    func testReviewEditedBridgeLateSnooze() async throws {
        let o = try await begin(.repeating, .check)
        try await o.store.updateNextAlarmOccurrence(o.alarm, with: AlarmDraft(alarm: o.alarm))
        let bridge = Occurrence(kind: .modified, alarm: try XCTUnwrap(o.store.alarms.first), store: o.store)
        try makeDue(bridge.id)
        try await ring(bridge, observed: false)
        try await edit(o.store, bridge.alarm)
        manager.expireUnansweredOneShot(bridge.id)
        await o.store.confirmWakeUpCheck(for: o.id)
        try await lockScreenSnooze(bridge)
        XCTAssertNotNil(manager.requests[bridge.id])
    }

    private func expiredEditedBridgeAfterAnchor() async throws -> Occurrence {
        let o = try await begin(.repeating, .check)
        try await o.store.updateNextAlarmOccurrence(o.alarm, with: AlarmDraft(alarm: o.alarm))
        var alarm = try XCTUnwrap(o.store.alarms.first)
        alarm.activeOverride?.restoreAnchorDate = .now.addingTimeInterval(-60)
        persistence.saveUserAlarms([alarm])
        let bridge = Occurrence(kind: .modified, alarm: alarm, store: launchStore())
        try makeDue(bridge.id)
        try await ring(bridge, observed: false)
        try await edit(bridge.store, alarm)
        manager.expireUnansweredOneShot(bridge.id)
        return bridge
    }

    func testWeeklyRingResumesWithoutReopeningAfterConfirmation() async throws {
        for snooze in [false, true] {
            guardTime = nil
            let bridge = try await expiredEditedBridgeAfterAnchor()
            let parent = bridge.alarm.id
            let due = try XCTUnwrap(references.reference(alarmKitID: bridge.id)?.expectedFireDate)
            guardTime = due.addingTimeInterval(SchedulingConstants.dueBridgeGraceSeconds - 0.2)
            let start = manager.calls.count
            await bridge.store.confirmWakeUpCheck(for: parent)
            assertRegistration(bridge, schedule: .runtimeSchedule(for: bridge.alarm), settings: initialSettings, id: parent)
            XCTAssertEqual(Set(manager.requests.keys), [parent])
            XCTAssertEqual(persistence.loadUserAlarms().first?.activeOverride?.bridgeAlarmIDs, [bridge.id])

            if snooze {
                try await lockScreenSnooze(bridge)
                XCTAssertEqual(Set(manager.requests.keys), [parent, bridge.id])
                try await ring(bridge, observed: false)
                manager.expireUnansweredOneShot(bridge.id)
            }

            let retired = expectation(description: "Grace ends without an open or AlarmKit update")
            let observation = bridge.store.$alarms.filter { $0.first?.activeOverride == nil }.prefix(1).sink { _ in
                retired.fulfill()
            }
            let lastDue = try XCTUnwrap(references.reference(alarmKitID: bridge.id)?.expectedFireDate)
            guardTime = lastDue.addingTimeInterval(SchedulingConstants.dueBridgeGraceSeconds + 1)
            await fulfillment(of: [retired], timeout: 3)
            observation.cancel()
            XCTAssertNil(persistence.loadUserAlarms().first?.activeOverride)
            XCTAssertEqual(Set(manager.requests.keys), [parent])
            XCTAssertEqual(manager.calls.dropFirst(start).filter { $0 == .schedule(parent) }.count, 1)
        }
    }

    func testRecheckAfterAnchor() async throws {
        for snooze in [true, false] {
            let bridge = try await expiredEditedBridgeAfterAnchor()
            let alarm = bridge.alarm
            await bridge.store.confirmWakeUpCheck(for: alarm.id)
            XCTAssertEqual(persistence.loadUserAlarms().first?.activeOverride?.bridgeAlarmIDs, [bridge.id])

            if snooze {
                try await lockScreenSnooze(bridge)
                XCTAssertEqual(Set(manager.requests.keys), [alarm.id, bridge.id])
                try await ring(bridge)
                manager.expireUnansweredOneShot(bridge.id)
            }

            // Let the last unanswered ring age past the intent grace.
            let ref = try XCTUnwrap(references.reference(alarmKitID: bridge.id))
            references.record(.init(
                expectedFireDate: .now.addingTimeInterval(-SchedulingConstants.dueBridgeGraceSeconds),
                ringtoneID: ref.ringtoneID, parentAlarmID: alarm.id, isSnooze: ref.isSnooze
            ), alarmKitID: bridge.id)
            await bridge.store.handleAppOpened()
            XCTAssertNil(persistence.loadUserAlarms().first?.activeOverride)
            XCTAssertEqual(Set(manager.requests.keys), [alarm.id])
            assertRegistration(bridge, schedule: .runtimeSchedule(for: alarm), settings: initialSettings, id: alarm.id)
        }
    }

    func testReviewConverted() async throws {
        let o = try await begin(.repeating, .ring)
        var draft = AlarmDraft(alarm: o.alarm)
        draft.repeatDays = []
        try await o.store.updateAlarm(o.alarm, with: draft)
        try await o.store.setAlarmEnabled(o.alarm, enabled: false)
        manager.afterSchedule = { [weak manager] _ in manager?.failNextRead = true }
        try await performStopIntent(o.id)
        XCTAssertFalse(manager.requests.keys.contains(o.id), "old weekly remains after converted Stop")
    }

    func testReviewWidgetResumesAfterGuard() async throws {
        let o = try await prepare(.modified, age: 1800)
        try await ring(o)
        try await turnOff(o, .ring)
        manager.expireUnansweredOneShot(o.id)
        let reopened = launchStore()
        let row = try XCTUnwrap(snapshot().rows.first)
        XCTAssertTrue(row.allows(.on))
        await reopened.performWidgetAction(id: o.alarm.id, target: .on, revision: row.revision)
        XCTAssertEqual(persistence.loadUserAlarms().first?.isEnabled, true)
        XCTAssertTrue(manager.requests.keys.contains(o.alarm.id), "no parent after widget on")
    }

    func testReviewOffBridgeFailedCancellationWhileSnoozed() async throws {
        let o = try await begin(.modified, .snooze)
        let bridge = try XCTUnwrap(o.alarm.activeOverride?.bridgeAlarmIDs.last)
        manager.failCancelIDs.insert(bridge)
        try await o.store.setAlarmEnabled(o.alarm, enabled: false)
        manager.failCancelIDs.removeAll()
        try await sendUpdate(manager)
        XCTAssertNil(manager.requests[bridge])
        XCTAssertNotNil(manager.requests[o.id])
        XCTAssertEqual(persistence.loadUserAlarms().first?.activeOverride?.bridgeAlarmIDs, [o.id])
    }

    func testReviewEditedBridgeStopRestoresWeekly() async throws {
        for snoozed in [false, true] {
            let o = try await begin(.repeating, .check)
            try await o.store.updateNextAlarmOccurrence(o.alarm, with: AlarmDraft(alarm: o.alarm))
            let bridge = Occurrence(kind: .modified, alarm: try XCTUnwrap(o.store.alarms.first), store: o.store)
            try makeDue(bridge.id)
            try await ring(bridge, observed: false)
            if snoozed { try await lockScreenSnooze(bridge) }
            try await edit(o.store, bridge.alarm)
            await o.store.confirmWakeUpCheck(for: o.id)
            XCTAssertTrue(try XCTUnwrap(o.store.alarms.first).changedWhileRunning)
            XCTAssertNotNil(manager.requests[bridge.id])
            if snoozed { try await ring(bridge, observed: false) }
            try await performStopIntent(bridge.id)
            XCTAssertEqual(try manager.alarms.first { $0.id == o.id }?.schedule, .runtimeSchedule(for: o.alarm))
            await o.store.handleAppOpened()
            XCTAssertEqual(o.store.disarmPresentation?.id, o.id)
            await o.store.completeDisarmChallenge(for: o.id)
            XCTAssertNotNil(o.store.wakeCheckSessions[o.id])
            await o.store.confirmWakeUpCheck(for: o.id)
            let again = launchStore()
            await again.handleAppOpened()
            XCTAssertEqual(again.alarms.first?.isEnabled, true)
            XCTAssertEqual(Set(manager.requests.keys), [o.id])
            assertRegistration(o, schedule: .runtimeSchedule(for: o.alarm), settings: initialSettings)
        }
    }

    func testReviewEditedBridgeSurvivesCompletionWithoutCheck() async throws {
        let o = try await begin(.repeating, .tasks, check: false)
        try await o.store.updateNextAlarmOccurrence(o.alarm, with: AlarmDraft(alarm: o.alarm))
        let bridge = Occurrence(kind: .modified, alarm: try XCTUnwrap(o.store.alarms.first), store: o.store)
        try makeDue(bridge.id)
        try await ring(bridge, observed: false)
        try await edit(o.store, bridge.alarm)
        await o.store.completeDisarmChallenge(for: o.id)
        XCTAssertTrue(try XCTUnwrap(o.store.alarms.first).changedWhileRunning)
        XCTAssertTrue(manager.alerting.contains(bridge.id))
        try await performStopIntent(bridge.id)
        XCTAssertEqual(try manager.alarms.first { $0.id == o.id }?.schedule, .runtimeSchedule(for: o.alarm))
    }

    func testReviewWeeklyStartsWithFreshCount() async throws {
        let o = try await begin(.modified, .ring)
        for _ in 0..<3 {
            try await lockScreenSnooze(o)
            try await ring(o, observed: false)
        }
        await o.store.handleAppOpened()
        try await o.store.setAlarmEnabled(o.alarm, enabled: false)
        try await o.store.setAlarmEnabled(o.alarm, enabled: true)
        guard case .primary(let alarm, _, _, _, _) = manager.requests[o.alarm.id] else {
            return XCTFail("Missing weekly registration")
        }
        XCTAssertEqual(alarm.snoozeCount, 0)
        XCTAssertEqual(persistence.loadUserAlarms().first?.snoozeCount, 3)
    }

    func testReviewOnThenOffDuringWrite() async throws {
        let o = try await begin(.modified, .ring)
        try await o.store.setAlarmEnabled(o.alarm, enabled: false)
        manager.holdID = o.alarm.id
        let held = expectation(description: "Weekly write suspended")
        manager.onHold = { held.fulfill() }
        let on = Task { try await o.store.setAlarmEnabled(o.alarm, enabled: true) }
        await fulfillment(of: [held], timeout: 3)
        try await o.store.setAlarmEnabled(o.alarm, enabled: false)
        manager.releaseSchedule()
        try await on.value
        XCTAssertNil(manager.requests[o.alarm.id])
        XCTAssertNotNil(manager.requests[o.id])
        XCTAssertEqual(persistence.loadUserAlarms().first?.isEnabled, false)
        XCTAssertEqual(o.store.alarms.first?.isEnabled, false)
    }

    func testReviewFailedOffSaveRestoresModel() async throws {
        let o = try await begin(.kept, .ring)
        let original = o.store.alarms
        let calls = manager.calls
        // JSONEncoder rejects a non-finite timestamp.
        guardTime = Date(timeIntervalSinceReferenceDate: .infinity)
        try await o.store.setAlarmEnabled(o.alarm, enabled: false)
        XCTAssertEqual(o.store.alarms, original)
        XCTAssertEqual(persistence.loadUserAlarms(), original)
        XCTAssertEqual(manager.calls, calls)
    }
}

extension OffWhileRunningTests {
    func testRound2EarlyBridgeKeepsDelayedSnooze() async throws {
        let o = try await prepare(.modified)
        let calendar = Calendar.current
        let now = try XCTUnwrap(calendar.date(bySettingHour: 12, minute: 0, second: 0, of: .now))
        guardTime = now
        let due = now.addingTimeInterval(-60)
        var alarm = o.alarm
        alarm.trigger = .time(hour: 13, minute: 0)
        alarm.nextTriggerOverrideDate = due
        alarm.activeOverride?.restoreAnchorDate = now.addingTimeInterval(3600)
        persistence.saveUserAlarms([alarm])
        try await register(alarm, id: o.id, date: due, schedule: .fixed(due), settings: initialSettings)
        let bridge = Occurrence(kind: .modified, alarm: alarm, store: launchStore())
        try await ring(bridge)
        try await bridge.store.setAlarmEnabled(alarm, enabled: false)
        manager.expireUnansweredOneShot(bridge.id)
        await bridge.store.handleAppOpened()
        let row = try XCTUnwrap(snapshot(at: now).rows.first)
        await bridge.store.performWidgetAction(id: alarm.id, target: .on, revision: row.revision, now: { now })
        let override = try XCTUnwrap(persistence.loadUserAlarms().first?.activeOverride)
        XCTAssertEqual(override.kind, .skipNext)
        XCTAssertEqual(override.bridgeAlarmIDs.first, bridge.id)
        XCTAssertEqual(override.bridgeAlarmIDs.count, SchedulingConstants.bridgeWindowSize + 1)
        try await lockScreenSnooze(bridge)
        XCTAssertNotNil(manager.requests[bridge.id])
    }

    func testRound2GraceRetriesEarlyWakeAndReadFailure() async throws {
        for early in [true, false] {
            let o = try await begin(.repeating, .ring)
            try await turnOff(o, .ring)
            manager.alerting.remove(o.id)
            let due = try XCTUnwrap(references.reference(alarmKitID: o.id)?.expectedFireDate)
            let end = due.addingTimeInterval(SchedulingConstants.dueBridgeGraceSeconds)
            var now = end.addingTimeInterval(-0.1)
            var wakeEarly = false
            let store = AlarmStore(
                alarmManager: manager, permissionService: permissions,
                notificationPermissionService: TestNotificationPermissions(),
                environment: AlarmStoreEnvironment(
                    liveActivitiesEnabled: { true }, isInteractivelyVisible: { true }, syncNapActivity: { _ in },
                    stopNapActivity: {}, openSettings: {}, protectedDataAvailableNotification: nil,
                    now: {
                        if wakeEarly {
                            wakeEarly = false
                            return end.addingTimeInterval(-0.001)
                        }
                        return now
                    }
                ),
                userDefaults: defaults, wakeCheckNotificationService: notifications
            )
            await store.handleAppOpened()
            XCTAssertNotNil(manager.requests[o.id])
            let removed = expectation(description: "Retry removes unanswered weekly request")
            manager.onCancel = { if $0 == o.id { removed.fulfill() } }
            now = end
            wakeEarly = early
            manager.failNextRead = !early
            await fulfillment(of: [removed], timeout: 3)
            XCTAssertNil(manager.requests[o.id])
            XCTAssertEqual(store.runtimePhases[o.id], .idle)
            manager.onCancel = nil
        }
    }

    func testRound2ResumedBridgeRowRecoversAtGraceEnd() async throws {
        for widget in [false, true] {
            guardTime = nil
            let o = try await prepare(.modified, age: 120)
            try await ring(o)
            try await turnOff(o, .ring)
            manager.expireUnansweredOneShot(o.id)
            await o.store.handleAppOpened()
            let due = try XCTUnwrap(references.reference(alarmKitID: o.id)?.expectedFireDate)
            let end = due.addingTimeInterval(SchedulingConstants.dueBridgeGraceSeconds)
            guardTime = end.addingTimeInterval(-0.2)
            if widget {
                let row = try XCTUnwrap(snapshot().rows.first)
                await o.store.performWidgetAction(id: o.alarm.id, target: .on, revision: row.revision)
            } else {
                try await o.store.setAlarmEnabled(o.alarm, enabled: true)
            }
            XCTAssertEqual(o.store.alarms.first?.activeOverride?.bridgeAlarmIDs, [o.id])
            XCTAssertNotNil(manager.requests[o.alarm.id])
            let retired = expectation(description: "Bridge mapping expires without another open or update")
            let observation = o.store.$alarms.filter { $0.first?.activeOverride == nil }.prefix(1).sink { _ in
                retired.fulfill()
            }
            guardTime = end
            await fulfillment(of: [retired], timeout: 3)
            observation.cancel()
            XCTAssertEqual(try snapshot().rows.first?.state, .on)
            XCTAssertEqual(Set(manager.requests.keys), [o.alarm.id])
        }
    }

    func testModifiedFixtureKeepsCanonicalTimeOnDueDay() async throws {
        let calendar = Calendar.current
        let day = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 12, day: 22)))
        for (hour, minute, age, offset) in [(0, 1, 60, 60), (0, 2, 120, 60), (0, 2, 60, -60), (9, 1, 60, -60)] {
            let now = try XCTUnwrap(calendar.date(bySettingHour: hour, minute: minute, second: 0, of: day))
            let o = try await prepare(.modified, age: TimeInterval(age), now: now)
            let due = try XCTUnwrap(o.alarm.nextTriggerOverrideDate)
            XCTAssertEqual(due, now.addingTimeInterval(-TimeInterval(age)))
            let next = try XCTUnwrap(o.alarm.activeOverride?.bridgeAlarmIDs.dropFirst().first)
            let nextDate = try XCTUnwrap(references.reference(alarmKitID: next)?.expectedFireDate)
            let canonical = try XCTUnwrap(calendar.date(byAdding: .day, value: -1, to: nextDate))
            XCTAssertTrue(calendar.isDate(canonical, inSameDayAs: due))
            XCTAssertEqual(canonical.timeIntervalSince(due), TimeInterval(offset))
            XCTAssertEqual(o.alarm.hour, calendar.component(.hour, from: canonical))
            XCTAssertEqual(o.alarm.minute, calendar.component(.minute, from: canonical))
        }
    }

    func testRound2ModifiedFixtureAtHourBoundary() async throws {
        let calendar = Calendar.current
        let due = try XCTUnwrap(calendar.date(bySettingHour: 3, minute: 0, second: 30, of: .now))
        let o = try await prepare(.modified, age: -due.timeIntervalSinceNow)
        let regular = due.addingTimeInterval(-60)
        XCTAssertEqual(o.alarm.hour, calendar.component(.hour, from: regular))
        XCTAssertEqual(o.alarm.minute, calendar.component(.minute, from: regular))
    }
}
