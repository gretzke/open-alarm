import XCTest

@testable import OpenAlarmSchedulingCore

@MainActor
final class ActiveOccurrenceBaselineTests: ActiveOccurrenceTestCase {
    func testFinishWithoutChange() async throws {
        for kind in AlarmKind.allCases {
            for state in State.allCases where kind != .modified || state != .tasks {
                let occurrence = try await prepare(kind)
                let id = occurrence.id
                let start = manager.calls.count
                try await ring(occurrence)
                XCTAssertEqual(manager.calls.count, start)
                XCTAssertTrue(manager.alerting.contains(id))
                let schedule: AlarmSchedule = kind == .modified
                    ? .fixed(try XCTUnwrap(occurrence.alarm.nextTriggerOverrideDate))
                    : .runtimeSchedule(for: occurrence.alarm)
                assertRegistration(occurrence, schedule: schedule, settings: initialSettings)
                switch state {
                case .ringing: break
                case .snoozed:
                    try await snooze(occurrence)
                    XCTAssertEqual(Array(manager.calls.dropFirst(start)), [.stop(id), .cancel(id), .schedule(id)])
                case .tasks:
                    let slot = try await stopForTasks(occurrence)
                    XCTAssertEqual(Array(manager.calls.dropFirst(start)), [.stop(id), .schedule(slot)])
                }
                try await finish(occurrence)
            }
        }
    }

    func testEditAndReenable() async throws {
        for kind in AlarmKind.allCases where kind != .tryOut {
            for state in State.allCases where kind != .modified || state != .tasks {
                for toggle in [false, true] where !toggle || kind != .nap {
                    let occurrence = try await prepare(kind)
                    try await ring(occurrence)
                    if state == .snoozed { try await snooze(occurrence) }
                    if state == .tasks { try await stopForTasks(occurrence) }
                    try await rearm(occurrence, toggle: toggle)
                    if kind == .nap, state == .tasks {
                        let id = occurrence.id
                        XCTAssertEqual(occurrence.store.runtimePhases[id], .scheduled(alarmKitIDs: [id]))
                        XCTAssertEqual(persistence.loadUserAlarms().first?.lifecycleState, .awaitingDisarmChallenge)
                        XCTAssertNil(BackstopSlotStore.backstopID(forParent: id, defaults: defaults))
                        XCTAssertTrue(persistence.loadPendingDisarmAlarmIDs().isEmpty)
                    }
                }
            }
        }
    }

    func testOpenTasksKeepBackstopBeforeAndAfterPresentation() async throws {
        for kind in AlarmKind.allCases where kind != .modified {
            for change in Change.allCases {
                for shown in [false, true] {
                    let occurrence = try await prepare(kind)
                    let id = occurrence.id
                    try await ring(occurrence)
                    let slot = try await stopForTasks(occurrence, show: shown)
                    let start = manager.calls.count
                    let date = try XCTUnwrap(references.reference(alarmKitID: id)?.expectedFireDate)
                    try await changeSettings(occurrence, change)
                    let calls = Array(manager.calls.dropFirst(start))
                    if kind == .repeating {
                        XCTAssertEqual(calls, [.stop(id), .cancel(id), .schedule(id)])
                        assertRegistration(occurrence, schedule: .runtimeSchedule(for: occurrence.alarm),
                                           settings: effectiveDefaults(occurrence))
                    } else {
                        XCTAssertEqual(calls, [])
                        XCTAssertNil(manager.requests[id])
                    }
                    XCTAssertEqual(occurrence.store.disarmPresentation?.id, shown ? id : nil)
                    XCTAssertEqual(persistence.loadPendingDisarmAlarmIDs(), [id])
                    XCTAssertEqual(BackstopSlotStore.backstopID(forParent: id, defaults: defaults), slot)
                    guard case .forceClose(let parent, let fire, _, _) = manager.requests[slot] else {
                        return XCTFail("Settings removed the backstop for \(kind)")
                    }
                    XCTAssertEqual(parent.id, id)
                    XCTAssertEqual(fire, date)
                    try await finish(occurrence)
                }
            }
        }
    }

    func testModifiedBridgeWithOpenTasksRebuildsBridgesAndKeepsBackstop() async throws {
        for change in Change.allCases {
            for shown in [false, true] {
                let occurrence = try await prepare(.modified)
                let parent = occurrence.alarm.id
                let store = occurrence.store
                let original = try XCTUnwrap(occurrence.alarm.activeOverride)
                try await ring(occurrence)
                let slot = try await stopForTasks(occurrence, show: shown)
                let date = try XCTUnwrap(references.reference(alarmKitID: parent)?.expectedFireDate)
                let start = manager.calls.count
                try await changeSettings(occurrence, change)

                let updated = try XCTUnwrap(store.alarms.first?.activeOverride)
                XCTAssertEqual(updated.restoreAnchorDate, original.restoreAnchorDate)
                XCTAssertEqual(updated.bridgeAlarmIDs.count, SchedulingConstants.bridgeWindowSize)
                XCTAssertTrue(Set(updated.bridgeAlarmIDs).isDisjoint(with: original.bridgeAlarmIDs))
                let calls = manager.calls.dropFirst(start)
                XCTAssertEqual(calls.count, original.bridgeAlarmIDs.count * 2 + updated.bridgeAlarmIDs.count)
                for id in original.bridgeAlarmIDs {
                    XCTAssertTrue(calls.contains(.stop(id)))
                    XCTAssertTrue(calls.contains(.cancel(id)))
                    XCTAssertNil(manager.requests[id])
                }
                for id in updated.bridgeAlarmIDs {
                    XCTAssertTrue(calls.contains(.schedule(id)))
                    let fire = try XCTUnwrap(references.reference(alarmKitID: id)?.expectedFireDate)
                    assertRegistration(occurrence, schedule: .fixed(fire), settings: effectiveDefaults(occurrence), id: id)
                }
                XCTAssertEqual(persistence.loadPendingDisarmAlarmIDs(), [occurrence.id])
                XCTAssertEqual(store.disarmPresentation?.id, shown ? parent : nil)
                XCTAssertEqual(store.disarmPresentation?.tasks, shown ? initialSettings.tasks : nil)
                XCTAssertEqual(BackstopSlotStore.backstopID(forParent: parent, defaults: defaults), slot)
                guard case .forceClose(let alarm, let fire, _, _) = manager.requests[slot] else {
                    return XCTFail("Settings removed the bridge backstop")
                }
                XCTAssertEqual(alarm.id, parent)
                XCTAssertEqual(fire, date)
            }
        }
    }

    func testTryOutUsesCustomSettings() async throws {
        for snoozed in [false, true] {
            for change in Change.allCases {
                let occurrence = try await prepare(.tryOut)
                try await ring(occurrence)
                let date = snoozed
                    ? try await snooze(occurrence)
                    : try XCTUnwrap(occurrence.alarm.fixedTriggerDate)
                let start = manager.calls.count
                try await changeSettings(occurrence, change)
                XCTAssertEqual(manager.calls.count, start)
                XCTAssertEqual(manager.alerting.contains(occurrence.id), !snoozed)
                assertRegistration(occurrence, schedule: .fixed(date), settings: initialSettings)
                try await finish(occurrence)
            }
        }
    }

    func testSnoozedNapUsesNewSettingsAtSameDate() async throws {
        for napDefaults in [false, true] {
            for change in Change.allCases {
                let occurrence = try await prepare(.nap, napDefaults: napDefaults)
                let id = occurrence.id
                try await ring(occurrence)
                let date = try await snooze(occurrence)
                let start = manager.calls.count
                try await changeSettings(occurrence, change)
                XCTAssertEqual(Array(manager.calls.dropFirst(start)), [.stop(id), .cancel(id), .schedule(id)])
                assertRegistration(occurrence, schedule: .fixed(date), settings: effectiveDefaults(occurrence))
                try await finish(occurrence)
            }
        }
    }

    func testRingingWakeCheckBackup() async throws {
        for kind in [AlarmKind.disposable, .kept, .repeating] {
            for change in [nil, Change.defaults, .disable] {
                let occurrence = try await prepare(kind)
                let store = occurrence.store
                let id = occurrence.id
                try await ring(occurrence)
                try await stopForTasks(occurrence)
                await store.completeDisarmChallenge(for: id)
                let session = try XCTUnwrap(store.wakeCheckSessions[id])
                XCTAssertEqual(session.cycle, 1)
                manager.alerting.insert(id)
                await store.handleAppOpened()
                let start = manager.calls.count
                if let change { try await changeSettings(occurrence, change) }
                let calls = Array(manager.calls.dropFirst(start))
                if change == .disable {
                    XCTAssertFalse(manager.alerting.contains(id))
                    var expected: [FinishAlarmManager.Call] = [.stop(id), .cancel(id)]
                    if kind == .repeating {
                        expected += [.schedule(id), .stop(id), .cancel(id), .schedule(id)]
                        assertRegistration(occurrence, schedule: .runtimeSchedule(for: occurrence.alarm),
                                           settings: effectiveDefaults(occurrence))
                    }
                    XCTAssertEqual(calls, expected)
                    assertOutcome(kind.outcome, store, id)
                } else {
                    XCTAssertEqual(calls, [])
                    XCTAssertTrue(manager.alerting.contains(id))
                    guard case .wakeCheckBackup(let alarm, let date, _, _) = manager.requests[id] else {
                        return XCTFail("Missing ringing backup")
                    }
                    XCTAssertEqual(alarm.id, id)
                    XCTAssertEqual(date, session.deadlineAt)
                    try await finish(occurrence, cycle: 2)
                }
            }
        }
    }

    // Pin the original replacement until the repeating alarm fix.
    func testRepeatingDefaultsReplaceCurrentOccurrence() async throws {
        for kind in [AlarmKind.repeating, .modified] {
            for snoozed in [false, true] {
                let occurrence = try await prepare(kind)
                let id = occurrence.id
                try await ring(occurrence)
                if snoozed { try await snooze(occurrence) }
                let start = manager.calls.count
                try await changeSettings(occurrence)
                let calls = Array(manager.calls.dropFirst(start))
                XCTAssertFalse(manager.alerting.contains(id))
                if let old = occurrence.alarm.activeOverride?.bridgeAlarmIDs {
                    let new = try XCTUnwrap(occurrence.store.alarms.first?.activeOverride?.bridgeAlarmIDs)
                    XCTAssertTrue(Set(new).isDisjoint(with: old))
                    XCTAssertEqual(calls.count, old.count * 2 + new.count)
                    for bridge in old {
                        XCTAssertTrue(calls.contains(.stop(bridge)))
                        XCTAssertTrue(calls.contains(.cancel(bridge)))
                        XCTAssertNil(manager.requests[bridge])
                    }
                    for bridge in new {
                        XCTAssertTrue(calls.contains(.schedule(bridge)))
                        let date = try XCTUnwrap(references.reference(alarmKitID: bridge)?.expectedFireDate)
                        assertRegistration(occurrence, schedule: .fixed(date), settings: effectiveDefaults(occurrence), id: bridge)
                    }
                } else {
                    XCTAssertEqual(calls, [.stop(id), .cancel(id), .schedule(id)])
                    assertRegistration(occurrence, schedule: .runtimeSchedule(for: occurrence.alarm),
                                       settings: effectiveDefaults(occurrence))
                }
            }
        }
    }
}
