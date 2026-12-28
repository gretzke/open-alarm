import XCTest

@testable import OpenAlarmSchedulingCore

@MainActor
final class MissedCheckNotificationTests: ActiveOccurrenceTestCase {
    // Leaves the app in the background with the first check running and the backup ready to ring.
    private func firstCheck(remaining: TimeInterval) async throws -> Occurrence {
        let o = try await prepare(.repeating)
        try await ring(o)
        try await stopForTasks(o)
        await o.store.completeDisarmChallenge(for: o.id)
        guard case .wakeCheckBackup = manager.requests[o.id] else {
            XCTFail("Initial check did not start")
            return o
        }
        try moveDeadline(o.id, remaining: remaining)
        return o
    }

    private func moveDeadline(_ id: UUID, remaining: TimeInterval) throws {
        var sessions = persistence.loadWakeCheckSessions()
        XCTAssertEqual(sessions[id]?.cycle, 1)
        let deadline = Date.now.addingTimeInterval(remaining)
        sessions[id]?.deadlineAt = deadline
        sessions[id]?.checkAt = deadline.addingTimeInterval(-60)
        persistence.saveWakeCheckSessions(sessions)
        visible = false
        notifications.changes = []
    }

    private func wasRemoved(_ id: UUID) -> Bool {
        notifications.changes.contains(WakeUpCheckNotificationConstants.notificationID(alarmID: id, cycle: 1))
    }

    private func reportRing(
        _ id: UUID, _ store: AlarmStore, _ updates: AsyncStream<[ScheduledAlarm]>.Continuation
    ) async throws {
        XCTAssertNotNil(manager.requests[id])
        XCTAssertNotEqual(store.remoteStates[id], .alerting)
        manager.alerting.insert(id)
        updates.yield(try manager.alarms)
        await waitForUpdate { store.remoteStates[id] == .alerting }
    }

    private func assertBackstop(_ id: UUID, line: UInt = #line) throws {
        let slot = try XCTUnwrap(BackstopSlotStore.backstopID(forParent: id, defaults: defaults), line: line)
        guard case .forceClose(let parent, _, _, _) = manager.requests[slot] else {
            return XCTFail("Missing backstop", line: line)
        }
        XCTAssertEqual(parent.id, id, line: line)
    }

    func testRingUpdateAfterDeadlineRemovesOnlyTheNotification() async throws {
        let (stream, updates) = AsyncStream.makeStream(of: [ScheduledAlarm].self)
        manager.updates = stream
        defer { updates.finish() }
        let o = try await firstCheck(remaining: -1)
        let session = try XCTUnwrap(persistence.loadWakeCheckSessions()[o.id])
        let revision = manager.registrationRevision
        let calls = manager.calls
        let slot = BackstopSlotStore.backstopID(forParent: o.id, defaults: defaults)
        let pending = persistence.loadPendingDisarmAlarmIDs()
        try await reportRing(o.id, o.store, updates)
        XCTAssertTrue(wasRemoved(o.id), "Ring keeps the notification of the missed check")
        XCTAssertEqual(o.store.wakeCheckSessions[o.id], session)
        XCTAssertEqual(persistence.loadWakeCheckSessions()[o.id], session)
        XCTAssertEqual(manager.registrationRevision, revision)
        XCTAssertEqual(manager.calls, calls)
        XCTAssertEqual(BackstopSlotStore.backstopID(forParent: o.id, defaults: defaults), slot)
        XCTAssertEqual(persistence.loadPendingDisarmAlarmIDs(), pending)
    }

    func testRingUpdateBeforeDeadlineKeepsTheNotification() async throws {
        let (stream, updates) = AsyncStream.makeStream(of: [ScheduledAlarm].self)
        manager.updates = stream
        defer { updates.finish() }
        let o = try await firstCheck(remaining: 30)
        try await reportRing(o.id, o.store, updates)
        XCTAssertFalse(wasRemoved(o.id))
    }

    func testRingAndStopOfAnotherAlarmKeepTheNotification() async throws {
        let (stream, updates) = AsyncStream.makeStream(of: [ScheduledAlarm].self)
        manager.updates = stream
        defer { updates.finish() }
        let missed = makeAlarm(.repeating)
        let other = makeAlarm(.repeating, hour: 12)
        let store = try await makeStore([missed, other])
        try await startCheck(store, missed.id)
        try moveDeadline(missed.id, remaining: -1)
        try await reportRing(other.id, store, updates)
        XCTAssertFalse(wasRemoved(missed.id))
        try await performStopIntent(other.id)
        try assertBackstop(other.id)
        XCTAssertFalse(wasRemoved(missed.id))
    }

    func testStopAfterDeadlineRemovesTheNotificationWithoutTheApp() async throws {
        let o = try await firstCheck(remaining: -1)
        try await ring(o, observed: false)
        try await performStopIntent(o.id)
        XCTAssertTrue(wasRemoved(o.id), "Stop keeps the notification of the missed check")
        XCTAssertNil(o.store.disarmPresentation)
        XCTAssertEqual(persistence.loadWakeCheckSessions()[o.id]?.cycle, 1)
        try assertBackstop(o.id)

        // The tasks remove it again if no app code ran at the ring.
        notifications.changes = []
        XCTAssertTrue(manager.alerting.isEmpty)
        visible = true
        await o.store.handleAppOpened()
        XCTAssertEqual(o.store.disarmPresentation?.id, o.id)
        XCTAssertTrue(wasRemoved(o.id), "Tasks keep the notification of the missed check")
    }

    func testStopBeforeDeadlineKeepsTheNotification() async throws {
        let o = try await firstCheck(remaining: 30)
        try await ring(o, observed: false)
        try await performStopIntent(o.id)
        try assertBackstop(o.id)
        XCTAssertFalse(wasRemoved(o.id))
    }
}
