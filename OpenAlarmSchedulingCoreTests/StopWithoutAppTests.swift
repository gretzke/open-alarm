import XCTest

@testable import OpenAlarmSchedulingCore

@MainActor
final class StopWithoutAppTests: ActiveOccurrenceTestCase {
    var activeStore: AlarmStore?
    var tasks = false
    var check = false
    var shuffle = false

    override func setUp() async throws {
        visible = false
    }

    override var initialSettings: SharedAlarmSettings {
        var settings = super.initialSettings
        if !tasks { settings.tasks = [] }
        if shuffle {
            settings.setRingtoneShuffleEnabled(true)
            settings.selectRingtone(RingtoneCatalog.all.first { $0.id != settings.ringtoneID }!.id)
        }
        settings.wakeUpCheckEnabled = check
        return settings
    }

    func ringAfterSnoozes(_ occurrence: Occurrence, count: Int) async throws {
        try await ring(occurrence, observed: false)
        for _ in 0..<count {
            try await snooze(occurrence, observed: false)
            try makeDue(occurrence.id)
            try await ring(occurrence, observed: false)
        }
    }

    private func stop(_ id: UUID, viaLimit: Bool = false) async throws {
        if viaLimit {
            let alarms = persistence.loadUserAlarms()
            let alarm = try XCTUnwrap(alarms.first)
            XCTAssertFalse(initialSettings.canSnoozeAgain(currentCount: alarm.snoozeCount))
            await AlarmIntentLifecycle.routeLimitReachedToDisarm(
                intentID: id, alarms: alarms, persistence: persistence, alarmManager: manager, defaults: defaults
            )
        } else {
            try await performStopIntent(id)
        }
        NotificationCenter.default.post(name: .disarmChallengeRequested, object: nil)
        let pending = persistence.loadPendingDisarmAlarmIDs()
        let parent = references.reference(alarmKitID: id)?.parentAlarmID
        XCTAssertTrue(pending.contains(id) || parent.map(pending.contains) == true)
        XCTAssertTrue(manager.alerting.isEmpty)
    }

    private var registrations: [String] {
        manager.requests.values.map { request in
            switch request {
            case .primary(_, .relative(_, _, let days), _, _, _) where !days.isEmpty: "weekly"
            case .primary: "one-shot"
            case .bridge: "bridge"
            case .wakeCheckBackup: "backup"
            case .forceClose: "backstop"
            }
        }.sorted()
    }

    private func verify(
        _ label: String, _ assertions: (String) throws -> Void
    ) async throws {
        let pending = persistence.loadPendingDisarmAlarmIDs()
        let sessions = persistence.loadWakeCheckSessions()
        print("\(label) before launch \(registrations)")
        try assertions("\(label) before launch")
        let store = launchStore()
        // handleAppOpened calls refreshRemoteState, which applies the fake's current alarms.
        await store.handleAppOpened()
        XCTAssertNil(store.disarmPresentation)
        XCTAssertEqual(persistence.loadPendingDisarmAlarmIDs(), pending)
        XCTAssertEqual(persistence.loadWakeCheckSessions(), sessions)
        print("\(label) after background launch \(registrations)")
        try assertions("\(label) after background launch")
    }

    func assertWeekly(_ alarm: UserAlarm, _ step: String, backstop: UUID? = nil) {
        let ids = Set(manager.requests.keys)
        XCTAssertEqual(ids.subtracting([alarm.id]), Set([backstop].compactMap { $0 }), step)
        guard case .primary(let parent, let schedule, _, _, _) = manager.requests[alarm.id] else {
            return XCTFail("\(step) missing weekly registration, found \(registrations)")
        }
        XCTAssertEqual(parent.id, alarm.id, step)
        XCTAssertEqual(schedule, .runtimeSchedule(for: alarm), step)
    }

    func testStopWithoutSnoozeKeepsWeeklyRegistrationUntouched() async throws {
        let occurrence = try await prepare(.repeating)
        try await ring(occurrence, observed: false)
        let start = manager.calls.count
        try await stop(occurrence.id)
        try await verify("A") { step in
            assertWeekly(occurrence.alarm, step)
            XCTAssertEqual(Array(manager.calls.dropFirst(start)), [.stop(occurrence.id)], step)
        }
    }

    func testStopAfterOneSnooze() async throws {
        let occurrence = try await prepare(.repeating)
        try await ringAfterSnoozes(occurrence, count: 1)
        try await stop(occurrence.id)
        try await verify("B") { assertWeekly(occurrence.alarm, $0) }
    }

    func testStopAndLimitFallbackAfterThreeSnoozes() async throws {
        for viaLimit in [false, true] {
            let occurrence = try await prepare(.repeating)
            try await ringAfterSnoozes(occurrence, count: 3)
            try await stop(occurrence.id, viaLimit: viaLimit)
            try await verify(viaLimit ? "C limit" : "C Stop") { assertWeekly(occurrence.alarm, $0) }
        }
    }

    func backstop(for id: UUID) throws -> UUID {
        let slot = try XCTUnwrap(BackstopSlotStore.backstopID(forParent: id, defaults: defaults))
        guard case .forceClose(let parent, _, _, _) = manager.requests[slot] else {
            XCTFail("Missing backstop")
            return slot
        }
        XCTAssertEqual(parent.id, id)
        return slot
    }

    func testRepeatedBackstopStopsWithUnfinishedTasks() async throws {
        tasks = true
        let occurrence = try await prepare(.repeating)
        let id = occurrence.id
        try await ringAfterSnoozes(occurrence, count: 1)
        try await stop(id)
        for _ in 0..<3 {
            let slot = try backstop(for: id)
            try makeDue(id)
            manager.alerting.insert(slot)
            try await performStopIntent(slot)
            XCTAssertTrue(persistence.loadPendingDisarmAlarmIDs().contains(id))
            XCTAssertNil(manager.requests[slot])
        }
        try await verify("D") { step in
            assertWeekly(occurrence.alarm, step, backstop: try backstop(for: id))
        }
    }

    func ringingBackup() async throws -> Occurrence {
        tasks = true
        check = true
        let occurrence = try await prepare(.repeating)
        let id = occurrence.id
        try await ring(occurrence, observed: false)
        try await stop(id)
        // Supply the first task completion directly without presenting a challenge.
        await occurrence.store.process(event: .disarmRequested(alarmKitID: id), for: id)
        await occurrence.store.completeDisarmChallenge(for: id)
        XCTAssertTrue(persistence.loadPendingDisarmAlarmIDs().isEmpty)
        guard case .wakeCheckBackup = manager.requests[id] else {
            XCTFail("Expected a wake check backup")
            return occurrence
        }
        var sessions = persistence.loadWakeCheckSessions()
        sessions[id]?.checkAt = .now.addingTimeInterval(-90)
        sessions[id]?.deadlineAt = .now.addingTimeInterval(-1)
        persistence.saveWakeCheckSessions(sessions)
        try makeDue(id)
        try await ring(occurrence, observed: false)
        return occurrence
    }

    func testStopBackupLeavesSessionAndBackstop() async throws {
        let occurrence = try await ringingBackup()
        let id = occurrence.id
        let session = try XCTUnwrap(persistence.loadWakeCheckSessions()[id])
        try await stop(id)
        try await verify("E") { step in
            XCTAssertEqual(persistence.loadWakeCheckSessions()[id], session, step)
            assertWeekly(occurrence.alarm, step, backstop: try backstop(for: id))
        }
    }

    func testStopFirstBridgeKeepsOnlyLaterBridges() async throws {
        for kind in [OverrideKind.modifyNext, .skipNext] {
            let occurrence = try await prepare(.modified, age: 120, overrideKind: kind)
            let ids = try XCTUnwrap(occurrence.alarm.activeOverride?.bridgeAlarmIDs)
            try await ring(occurrence, observed: false)
            try await stop(occurrence.id)
            try await verify("F \(kind)") { step in
                XCTAssertEqual(Set(manager.requests.keys), Set(ids.dropFirst()), step)
                for id in ids.dropFirst() {
                    let date = try XCTUnwrap(references.reference(alarmKitID: id)?.expectedFireDate)
                    assertRegistration(occurrence, schedule: .fixed(date), settings: initialSettings, id: id)
                }
            }
        }
    }

    func testStopLastBridgeWithAndWithoutSnooze() async throws {
        for kind in [OverrideKind.modifyNext, .skipNext] {
            for snoozes in [0, 1] {
                var occurrence = try await prepare(.modified, age: 120, overrideKind: kind)
                let ids = try XCTUnwrap(occurrence.alarm.activeOverride?.bridgeAlarmIDs)
                XCTAssertEqual(ids.count, 5)
                for index in ids.indices {
                    occurrence.bridgeIndex = index
                    if index > 0 { try makeDue(occurrence.id) }
                    try await ringAfterSnoozes(occurrence, count: index == ids.count - 1 ? snoozes : 0)
                    try await stop(occurrence.id)
                    if index < ids.count - 1 {
                        XCTAssertEqual(Set(manager.requests.keys), Set(ids.dropFirst(index + 1)))
                    }
                }
                XCTAssertEqual(persistence.loadPendingDisarmAlarmIDs(), [occurrence.alarm.id])
                let stored = try XCTUnwrap(persistence.loadUserAlarms().first)
                XCTAssertTrue(stored.isEnabled)
                XCTAssertNil(stored.activeOverride)
                XCTAssertNil(stored.nextTriggerOverrideDate)
                XCTAssertEqual(stored.snoozeCount, 0)
                try await verify("G \(kind) snoozes=\(snoozes)") { assertWeekly(occurrence.alarm, $0) }
            }
        }
    }

    func testRecordUnansweredSnoozeAndBackup() async throws {
        let snoozed = try await prepare(.repeating)
        try await ringAfterSnoozes(snoozed, count: 1)
        try await recordExpiry(snoozed, label: "H snooze")
        let backup = try await ringingBackup()
        try await recordExpiry(backup, label: "H backup")
    }

    private func recordExpiry(_ occurrence: Occurrence, label: String) async throws {
        print("\(label) ringing \(registrations)")
        manager.expireUnansweredOneShot(occurrence.id)
        try await verify(label) { step in
            print("\(step) sessions=\(persistence.loadWakeCheckSessions().count)")
        }
    }

    func testStopDoesNotRearmOneShotsOrDisabledAlarm() async throws {
        for kind in [AlarmKind.kept, .disposable, .nap, .tryOut, .repeating] {
            let occurrence = try await prepare(kind)
            if kind == .repeating {
                // A stale Stop arrives for a fixed snooze after the model was switched off.
                try await ringAfterSnoozes(occurrence, count: 1)
                var alarm = try XCTUnwrap(persistence.loadUserAlarms().first)
                alarm.isEnabled = false
                persistence.saveUserAlarms([alarm])
            } else {
                try await ring(occurrence, observed: false)
            }
            try await stop(occurrence.id)
            try await verify("I \(kind)") { step in XCTAssertTrue(manager.requests.isEmpty, step) }
        }
    }

    func testNewSnoozeRetiresPreviousDaysPendingChallenge() async throws {
        // Model Monday and Tuesday as consecutive occurrences of a daily alarm.
        let previousRing = try XCTUnwrap(Calendar.current.date(byAdding: .day, value: -1, to: .now))
        let occurrence = try await prepare(.repeating, age: -previousRing.timeIntervalSinceNow + 60)
        let id = occurrence.id
        try await ring(occurrence, observed: false)
        try await stop(id)
        assertWeekly(occurrence.alarm, "J Monday Stop")

        try await ring(occurrence, observed: false)
        XCTAssertEqual(persistence.loadPendingDisarmAlarmIDs(), [id])
        let snoozeDate = try await snooze(occurrence, observed: false)
        XCTAssertTrue(persistence.loadPendingDisarmAlarmIDs().isEmpty)
        visible = true
        let store = launchStore()
        await store.handleAppOpened()
        XCTAssertNil(store.disarmPresentation)
        XCTAssertGreaterThan(snoozeDate, .now)
        XCTAssertEqual(store.alarms.first?.snoozeCount, 1)
        XCTAssertEqual(Set(manager.requests.keys), [id])
        assertRegistration(occurrence, schedule: .fixed(snoozeDate), settings: initialSettings)
        print("J Tuesday after launch \(registrations), no old challenge")
    }
}
