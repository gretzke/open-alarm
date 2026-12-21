import XCTest

@testable import OpenAlarmSchedulingCore

@MainActor
final class PresentationBlockedLogTests: WakeCheckFinishTestCase {
    private var blocked: [String] {
        IntentDiagnostics.entries(defaults: defaults).filter { $0.contains("presentation blocked") }
    }

    func testInvisibleOpensWithoutWorkPreserveUsefulEntry() async throws {
        visible = false
        let store = try await makeStore([])
        IntentDiagnostics.log("Earlier schedule", defaults: defaults)
        for _ in 0..<100 { await store.handleAppOpened() }
        XCTAssertTrue(blocked.isEmpty)
        XCTAssertTrue(IntentDiagnostics.entries(defaults: defaults).contains { $0.hasSuffix("Earlier schedule") })
    }

    func testPendingDisarmLogsOnceUntilVisiblePass() async throws {
        let alarm = makeAlarm(.kept)
        let store = try await makeStore([alarm])
        try ringAndStop(alarm.id)
        visible = false
        for _ in 0..<5 { await store.handleAppOpened() }
        XCTAssertEqual(blocked.count, 1)
        XCTAssertTrue(blocked.first?.hasSuffix("AlarmStore disarm presentation blocked interactiveVisible=false") == true)
        visible = true
        await store.handleAppOpened()
        XCTAssertEqual(store.disarmPresentation?.id, alarm.id)
        visible = false
        for _ in 0..<5 { await store.handleAppOpened() }
        XCTAssertEqual(blocked.count, 2)
    }

    func testPendingConfirmationAndDueWindowLogIndependently() async throws {
        let alarm = makeAlarm(.kept)
        let store = try await makeStore([alarm])
        try await startCheck(store, alarm.id)
        visible = false
        persistence.savePendingWakeUpCheckShowConfirmUIIDs([alarm.id])
        await store.handleAppOpened()
        await store.handleAppOpened()
        XCTAssertEqual(blocked.count, 1)
        XCTAssertTrue(blocked.first?.contains("wake-check presentation blocked") == true)
        var sessions = persistence.loadWakeCheckSessions()
        sessions[alarm.id]?.checkAt = .now.addingTimeInterval(-60)
        sessions[alarm.id]?.deadlineAt = .now.addingTimeInterval(-1)
        persistence.saveWakeCheckSessions(sessions)
        await store.handleAppOpened()
        XCTAssertEqual(blocked.count, 1)
        sessions[alarm.id]?.deadlineAt = .now.addingTimeInterval(60)
        persistence.saveWakeCheckSessions(sessions)
        await store.handleAppOpened()
        await store.handleAppOpened()
        XCTAssertEqual(blocked.count, 2)
        XCTAssertTrue(blocked.last?.contains("wake-check due presentation blocked") == true)
    }
}
