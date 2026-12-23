import XCTest
@testable import OpenAlarmSchedulingCore

@MainActor
final class WidgetSnapshotTests: ActiveOccurrenceTestCase {
    private func snapshot(at now: Date = .now) throws -> WidgetSnapshot {
        try persistence.widgetSnapshot(registrations: manager.alarms, now: now)
    }

    private func rings(at now: Date = .now) throws -> [NextRing] {
        try NextRingResolver.rings(in: snapshot(at: now), after: now, calendar: .current)
    }

    func testCreateEditOffOnDelete() async throws {
        let store = launchStore()
        for repeating in [false, true] {
            var draft = AlarmDraft(alarm: UserAlarm())
            draft.time = .now.addingTimeInterval(3600)
            draft.repeatDays = repeating ? AlarmDraft.everyDayRepeatDays : []
            try await store.createAlarm(from: draft)
            let alarm = try XCTUnwrap(store.alarms.first)
            XCTAssertEqual(try rings().map(\.id), [alarm.id])
            draft.time = .now.addingTimeInterval(7200)
            try await store.updateAlarm(alarm, with: draft)
            let updated = try XCTUnwrap(store.alarms.first)
            let date = try XCTUnwrap(Calendar.current.dateInterval(of: .minute, for: draft.time)?.start)
            XCTAssertEqual(try rings().first?.date, date)
            try await store.setAlarmEnabled(updated, enabled: false)
            XCTAssertTrue(try rings().isEmpty)
            try await store.setAlarmEnabled(updated, enabled: true)
            XCTAssertEqual(try rings().first?.date, date)
            store.deleteAlarm(updated)
            XCTAssertTrue(try rings().isEmpty)
        }
    }

    func testSkipUnskipModifyAndRemove() async throws {
        let alarm = UserAlarm(trigger: .time(hour: 10, minute: 0), recurrence: .weekly(AlarmWeekday.allCases))
        let store = try await makeStore([alarm])
        let first = try XCTUnwrap(rings().first?.date)
        try await store.setAlarmEnabled(alarm, enabled: false, skipNext: true)
        XCTAssertEqual(try rings().map(\.date), [try XCTUnwrap(Calendar.current.date(byAdding: .day, value: 1, to: first))])
        try await store.setAlarmEnabled(alarm, enabled: true)
        XCTAssertEqual(try rings().first?.date, first)
        for offset in [-3600.0, 3600.0] {
            var draft = AlarmDraft(alarm: alarm)
            draft.time = first.addingTimeInterval(offset)
            try await store.updateNextAlarmOccurrence(alarm, with: draft)
            let modified = try XCTUnwrap(store.alarms.first)
            XCTAssertEqual(try rings().count, 1)
            XCTAssertEqual(try rings().first?.date, modified.nextTriggerOverrideDate)
            XCTAssertTrue(try XCTUnwrap(rings().first).isFixed)
            try await store.removeNextOccurrenceOverride(modified)
            XCTAssertEqual(try rings().first?.date, first)
        }
    }

    func testNap() async throws {
        let store = launchStore()
        try await store.createNap(from: NapDraft(totalMinutes: 20, customSharedSettings: initialSettings))
        XCTAssertTrue(try XCTUnwrap(rings().first).isNap)
        await store.pauseNap()
        XCTAssertTrue(try rings().isEmpty)
        await store.resumeNap()
        let resumed = try XCTUnwrap(rings().first?.date)
        await store.extendNap(byMinutes: 10)
        XCTAssertEqual(try rings().first?.date, resumed.addingTimeInterval(600))
        store.deleteNap()
        XCTAssertTrue(try rings().isEmpty)
    }

    func testRingingSnoozeLockedStopAndFinish() async throws {
        for kind in AlarmKind.allCases {
            let occurrence = try await prepare(kind)
            try await ring(occurrence)
            XCTAssertEqual(try rings().count, occurrence.alarm.isRepeating ? 1 : 0)
            let snoozed = try await snooze(occurrence)
            XCTAssertEqual(try rings().first?.date, kind == .tryOut ? nil : snoozed)
            try await ring(occurrence)
            XCTAssertEqual(try rings().count, kind == .modified ? 1 : 0)
            try await stopForTasks(occurrence, show: false)
            XCTAssertEqual(try rings().count, occurrence.alarm.isRepeating ? 1 : 0)
            try await finish(occurrence)
            XCTAssertEqual(try rings().count, occurrence.alarm.isRepeating ? 1 : 0)
        }
    }

    func testStopAfterWeeklySnoozeShowsRestoredRingWhileTasksAreOpen() async throws {
        let occurrence = try await prepare(.repeating)
        try await ring(occurrence)
        try await snooze(occurrence)
        try makeDue(occurrence.id)
        try await ring(occurrence)
        try await stopForTasks(occurrence)
        XCTAssertEqual(occurrence.store.disarmPresentation?.id, occurrence.id)
        XCTAssertTrue(persistence.loadPendingDisarmAlarmIDs().contains(occurrence.id))

        let held = try XCTUnwrap(manager.alarms.first { $0.id == occurrence.id })
        guard case .relative(let hour, let minute, let days) = held.schedule, !days.isEmpty else {
            return XCTFail("Stop did not restore the weekly registration")
        }
        let now = Date.now
        let expected = BridgeDateCalculator.nextOccurrences(
            count: 1, hour: hour, minute: minute, repeatDays: days, after: now, calendar: .current
        )
        let published = try snapshot(at: now)
        XCTAssertEqual(published.rings.map(\.alarmID), [occurrence.id])
        XCTAssertEqual(published.rings.first?.schedule, .wallClock(hour: hour, minute: minute, repeatDays: days))
        XCTAssertNil(published.rings.first?.startsAfter)
        XCTAssertEqual(try rings(at: now).map(\.date), expected)
    }

    func testWakeCheckProjectionBeforeAndAfterCheckAndEdit() async throws {
        for kind in [AlarmKind.kept, .nap, .repeating, .modified] {
            let occurrence = try await prepare(kind)
            let store = occurrence.store
            let id = occurrence.alarm.id
            try await ring(occurrence)
            try await stopForTasks(occurrence)
            XCTAssertEqual(try rings().count, occurrence.alarm.isRepeating ? 1 : 0)
            await store.completeDisarmChallenge(for: id)
            let session = try XCTUnwrap(store.wakeCheckSessions[id])
            for time in [session.checkAt.addingTimeInterval(-1), session.checkAt, session.deadlineAt.addingTimeInterval(-1)] {
                let next = try rings(at: time)
                XCTAssertEqual(next.count, occurrence.alarm.isRepeating ? 1 : 0)
                if let ring = next.first {
                    XCTAssertGreaterThan(ring.date, session.deadlineAt)
                    XCTAssertEqual(ring.isFixed, kind == .modified)
                }
            }
            if kind == .repeating {
                var draft = AlarmDraft(alarm: occurrence.alarm)
                draft.time = session.deadlineAt.addingTimeInterval(-60)
                try await store.updateAlarm(occurrence.alarm, with: draft)
                let projected = try XCTUnwrap(rings().first)
                XCTAssertGreaterThan(projected.date, session.deadlineAt)
                XCTAssertEqual(Calendar.current.component(.minute, from: projected.date),
                               Calendar.current.component(.minute, from: draft.time))
            }
        }
    }

    func testProjectionExpiresUnlessTheCheckIsConfirmed() async throws {
        let occurrence = try await prepare(.repeating)
        let store = occurrence.store
        try await ring(occurrence)
        try await stopForTasks(occurrence)
        await store.completeDisarmChallenge(for: occurrence.id)
        let deadline = try XCTUnwrap(store.wakeCheckSessions[occurrence.id]?.deadlineAt)
        let before = deadline.addingTimeInterval(-1)
        let published = try snapshot(at: before)
        let timeline = NextRingTimeline(snapshot: published, now: before, calendar: .current)
        XCTAssertEqual(timeline.entries.first?.state, .rings(try rings(at: before)))
        XCTAssertEqual(timeline.entries.last, .init(date: deadline, state: .unavailable))
        XCTAssertNil(timeline.entries.last?.countdownMinutes)
        XCTAssertTrue(timeline.entries.dropLast().allSatisfy { $0.date < deadline })
        let stale = NextRingTimeline(snapshot: published, now: deadline, calendar: .current)
        XCTAssertEqual(stale.entries, [.init(date: deadline, state: .unavailable)])
        XCTAssertEqual(stale.reloadAt, deadline.addingTimeInterval(900))
        XCTAssertTrue(try snapshot(at: deadline).rings.isEmpty)
        XCTAssertTrue(try snapshot(at: deadline.addingTimeInterval(1)).rings.isEmpty)

        await store.confirmWakeUpCheck(for: occurrence.id)
        let confirmed = try snapshot(at: before)
        XCTAssertNil(try XCTUnwrap(confirmed.rings.first).startsAfter)
        let next = NextRingTimeline(snapshot: confirmed, now: deadline, calendar: .current)
        XCTAssertEqual(next.entries.first?.state, .rings(try rings(at: deadline)))
    }

    func testDisabledDuringCheckDoesNotProjectAnotherRing() async throws {
        let occurrence = try await prepare(.repeating)
        let store = occurrence.store
        try await ring(occurrence)
        try await stopForTasks(occurrence)
        await store.completeDisarmChallenge(for: occurrence.id)
        try await store.setAlarmEnabled(occurrence.alarm, enabled: false)
        XCTAssertNotNil(store.wakeCheckSessions[occurrence.id])
        XCTAssertTrue(try rings().isEmpty)
        await store.confirmWakeUpCheck(for: occurrence.id)
        XCTAssertNil(manager.requests[occurrence.id])
        XCTAssertTrue(try rings().isEmpty)
    }

    func testFailedSchedulingAndOrphans() async throws {
        let store = launchStore()
        manager.failAllSchedules = true
        var draft = AlarmDraft(alarm: UserAlarm())
        draft.repeatDays = AlarmDraft.everyDayRepeatDays
        try await store.createAlarm(from: draft)
        XCTAssertTrue(try rings().isEmpty)
        let alarm = try XCTUnwrap(store.alarms.first)
        try await store.setAlarmEnabled(alarm, enabled: false, skipNext: true)
        let attempted = manager.calls.compactMap { call -> UUID? in
            if case .schedule(let id) = call { return id }
            return nil
        }
        let bridges = try XCTUnwrap(store.alarms.first?.activeOverride?.bridgeAlarmIDs)
        XCTAssertEqual(Set(attempted), Set([alarm.id] + bridges))
        XCTAssertEqual(attempted.count, 2 * (1 + SchedulingConstants.bridgeWindowSize))
        XCTAssertTrue(try rings().isEmpty)
        manager.failAllSchedules = false
        try await register(alarm, id: UUID(), date: .now, schedule: .fixed(.now.addingTimeInterval(60)), settings: initialSettings)
        XCTAssertTrue(try rings().isEmpty)
    }
}

extension WidgetSnapshotTests {
    func testRegistrationWinsDuringAnEdit() async throws {
        for state in State.allCases {
            let occurrence = try await prepare(.repeating)
            try await ring(occurrence)
            if state == .snoozed { try await snooze(occurrence) }
            if state == .tasks { try await stopForTasks(occurrence) }
            let alarm = try XCTUnwrap(occurrence.store.alarms.first)
            var draft = AlarmDraft(alarm: alarm)
            draft.time = weeklyEditTime()
            try await occurrence.store.updateAlarm(alarm, with: draft)

            let held = try manager.alarms.first { $0.id == alarm.id }
            let expected: [WidgetSnapshot.Ring.Schedule]
            switch held?.schedule {
            case .relative(let hour, let minute, let days):
                expected = [.wallClock(hour: hour, minute: minute, repeatDays: days)]
            case .fixed(let date):
                expected = held?.state == .scheduled && date > .now ? [.fixed(date)] : []
            case nil: expected = []
            }
            XCTAssertEqual(try snapshot().rings.map(\.schedule), expected)
        }
    }

    func testMissingAlarmKeyIsEmptyOnlyWithoutRegistrations() throws {
        let registration = ScheduledAlarm(id: UUID(), state: .scheduled,
                                          schedule: .relative(hour: 7, minute: 0, repeatDays: []))
        XCTAssertTrue(try snapshot().rings.isEmpty)
        XCTAssertThrowsError(try persistence.widgetSnapshot(registrations: [registration], now: .now))
        defaults.set(true, forKey: "OPENALARM_APP_GROUP_STORE_MIGRATED_V1")
        XCTAssertTrue(try snapshot().rings.isEmpty)
        XCTAssertThrowsError(try persistence.widgetSnapshot(registrations: [registration], now: .now))
    }

    func testSnapshotNeedsValidPendingIDs() throws {
        let key = "OPENALARM_PENDING_DISARM_ALARM_IDS_V1"
        let id = UUID().uuidString
        for invalid in [[id, id], [id, "invalid"]] {
            defaults.set(invalid, forKey: key)
            XCTAssertThrowsError(try snapshot())
        }
        defaults.set(id, forKey: key)
        XCTAssertThrowsError(try snapshot())
    }

    func testPersistenceSavesPublishWithoutManualRefresh() async throws {
        let store = WidgetSnapshotStore(defaults: defaults)
        let alarm = UserAlarm(trigger: .time(hour: 7, minute: 0))
        let registration = ScheduledAlarm(id: alarm.id, state: .scheduled, schedule: .runtimeSchedule(for: alarm))
        let now = Date(timeIntervalSinceReferenceDate: 0)
        let session = WakeCheckSession(alarmID: alarm.id, cycle: 1, checkAt: now,
                                       deadlineAt: now.addingTimeInterval(60), notificationID: "test")

        func checkSave(expectRing: Bool, save: (AlarmPersistence) -> Void) async {
            let center = NotificationCenter()
            let persistence = AlarmPersistence(defaults: defaults, notificationCenter: center)
            let reloaded = XCTestExpectation(description: "Save published the snapshot")
            let publisher = WidgetSnapshotPublisher(store: store, read: {
                try persistence.widgetSnapshot(registrations: [registration], now: now)
            }, reload: { reloaded.fulfill() })
            publisher.observeChanges(in: center, significantTimeChange: .init("testTimeChange"))
            save(persistence)
            let result = await XCTWaiter.fulfillment(of: [reloaded], timeout: 2)
            XCTAssertEqual(result, .completed)
            withExtendedLifetime(publisher) {
                XCTAssertEqual(store.read()?.rings.map(\.alarmID), expectRing ? [alarm.id] : [])
            }
        }
        await checkSave(expectRing: true) { $0.saveUserAlarms([alarm]) }
        await checkSave(expectRing: false) { $0.savePendingDisarmAlarmIDs([alarm.id]) }
        await checkSave(expectRing: true) { $0.savePendingDisarmAlarmIDs([]) }
        await checkSave(expectRing: false) { $0.saveWakeCheckSessions([alarm.id: session]) }
    }

    func testManualRefreshesCoalesceWhileSnoozeReplacesTheRegistration() async throws {
        let occurrence = try await prepare(.repeating)
        try await ring(occurrence)
        let store = WidgetSnapshotStore(defaults: defaults)
        let started = AsyncStream<Void>.makeStream()
        let resume = AsyncStream<Void>.makeStream()
        let reads = ReadCounter()
        let publisher = WidgetSnapshotPublisher(store: store, read: { [persistence, manager] in
            let snapshot = try await persistence.widgetSnapshot(registrations: manager.alarms, now: .now)
            if await reads.increment() == 1 {
                started.continuation.yield()
                for await _ in resume.stream { break }
            }
            return snapshot
        }, reload: {})
        let task = publisher.refresh()
        for await _ in started.stream { break }
        let start = manager.calls.count
        let date = try await snooze(occurrence, duringGap: {
            publisher.refresh()
            publisher.refresh()
        })
        publisher.refresh()
        let id = occurrence.id
        XCTAssertEqual(Array(manager.calls.dropFirst(start)), [.stop(id), .cancel(id), .schedule(id)])
        XCTAssertNil(store.read())
        resume.continuation.yield()
        await task.value
        let count = await reads.count
        XCTAssertEqual(count, 2)
        XCTAssertEqual(store.read()?.rings.first?.schedule, .fixed(date))
    }

    func testFailedAlarmKitReadInvalidatesSnapshotWithoutAffectingScheduling() async throws {
        let occurrence = try await prepare(.kept)
        try await ring(occurrence)
        let store = WidgetSnapshotStore(defaults: defaults)
        store.write(.init(publishedAt: .now, rings: []))
        let publisher = WidgetSnapshotPublisher(store: store, read: { [persistence, manager] in
            try await persistence.widgetSnapshot(registrations: manager.alarms, now: .now)
        }, reload: {})
        let start = manager.calls.count
        try await snooze(occurrence, duringGap: { [self] in
            manager.failRead = true
            await publisher.refresh().value
            manager.failRead = false
        })
        let id = occurrence.id
        XCTAssertEqual(Array(manager.calls.dropFirst(start)), [.stop(id), .cancel(id), .schedule(id)])
        XCTAssertNil(store.read())
    }

    func testOneTimeReferenceSurvivesAReadFailureWithinTheRingMinute() async throws {
        let store = WidgetSnapshotStore(defaults: defaults)
        let early = Date(timeIntervalSinceReferenceDate: 0)
        let late = early.addingTimeInterval(7 * 3600 + 60)
        let alarm = UserAlarm(trigger: .time(hour: 7, minute: 0))
        let first = try await makeStore([alarm])
        let source = try snapshot(at: early)
        let reads = ReadCounter()
        let reloads = AsyncStream<Void>.makeStream()
        let publisher = WidgetSnapshotPublisher(store: store, read: {
            let attempt = await reads.increment()
            if attempt == 4 { throw CocoaError(.fileReadUnknown) }
            let now = attempt == 1 ? early : late
            return .init(publishedAt: now, rings: source.rings, timeZoneIdentifier: "UTC")
        }, reload: { reloads.continuation.yield() })
        await publisher.refresh().value
        await publisher.refresh().value
        XCTAssertEqual(store.read()?.publishedAt, early)
        await publisher.refresh(force: true).value
        XCTAssertEqual(store.read()?.publishedAt, late)
        XCTAssertEqual(store.read()?.rings.first?.oneTimeReference, early)
        await publisher.refresh().value
        XCTAssertNil(store.read())
        await publisher.refresh().value
        let value = try XCTUnwrap(store.read())
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = .gmt
        XCTAssertEqual(value.rings.first?.oneTimeReference, early)
        XCTAssertTrue(NextRingResolver.rings(in: value, after: late, calendar: utc).isEmpty)
        reloads.continuation.finish()
        var count = 0
        for await _ in reloads.stream { count += 1 }
        XCTAssertEqual(count, 4)
        first.deleteAlarm(alarm)
    }
}

extension StopWithoutAppTests {
    func testStoppedBackupShowsRegisteredWeeklyRingWithExpiredSession() async throws {
        let occurrence = try await ringingBackup()
        try await performStopIntent(occurrence.id)
        let now = Date.now
        let session = try XCTUnwrap(persistence.loadWakeCheckSessions()[occurrence.id])
        XCTAssertLessThan(session.deadlineAt, now)
        let snapshot = try persistence.widgetSnapshot(registrations: manager.alarms, now: now)
        XCTAssertEqual(snapshot.rings.map(\.alarmID), [occurrence.id])
        XCTAssertNil(snapshot.rings.first?.startsAfter)
        XCTAssertEqual(NextRingResolver.rings(in: snapshot, after: now, calendar: .current).first?.isFixed, false)
    }
}

private actor ReadCounter {
    private(set) var count = 0

    func increment() -> Int {
        count += 1
        return count
    }
}
