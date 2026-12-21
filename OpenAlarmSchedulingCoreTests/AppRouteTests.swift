import XCTest

@testable import OpenAlarmSchedulingCore

final class AppRouteTests: XCTestCase {
    func testExactURLs() throws {
        for route in [AppRoute.newAlarm, .newNap] {
            XCTAssertEqual(AppRoute(url: route.url), route)
        }
        XCTAssertEqual(AppRoute.newAlarm.url.absoluteString, "openalarm://alarm/new")
        XCTAssertEqual(AppRoute.newNap.url.absoluteString, "openalarm://nap/new")
        for string in ["openalarm://alarm", "openalarm://nap", "openalarm://nap/extend?minutes=1",
                       "openalarm://alarm/edit", "https://alarm/new", "openalarm://nap/new/",
                       "openalarm://alarm/new?x", "openalarm://nap/new#x"] {
            XCTAssertNil(AppRoute(url: try XCTUnwrap(URL(string: string))), string)
        }
    }

    @MainActor
    func testInbox() async {
        let inbox = AppRouteInbox()
        let now = Date.now
        inbox.submit(.newAlarm, now: now)
        XCTAssertEqual(inbox.take(now: now.addingTimeInterval(60)), .newAlarm)
        XCTAssertNil(inbox.take(now: now))
        inbox.submit(.newAlarm, now: now)
        XCTAssertNil(inbox.take(now: now.addingTimeInterval(61)))
        XCTAssertNil(inbox.take(now: now))
        inbox.submit(.newAlarm, now: now)
        inbox.submit(.newNap, now: now.addingTimeInterval(1))
        XCTAssertFalse(inbox.isCurrent(now))
        XCTAssertEqual(inbox.take(now: now.addingTimeInterval(2)), .newNap)
    }

    func testDestinationsAndBlockers() {
        var context = AppRoutePolicy.Context(
            onboardingActive: false, wakeFlowActive: false, permissionPromptActive: false,
            alreadyPresented: false, napInUse: false
        )
        XCTAssertEqual(AppRoutePolicy.destination(for: .newAlarm, context: context), .alarmEditor)
        XCTAssertEqual(AppRoutePolicy.destination(for: .newNap, context: context), .napEditor)
        for flag in [\AppRoutePolicy.Context.onboardingActive, \.wakeFlowActive,
                     \.permissionPromptActive, \.alreadyPresented] {
            context[keyPath: flag] = true
            XCTAssertNil(AppRoutePolicy.destination(for: .newAlarm, context: context))
            XCTAssertNil(AppRoutePolicy.destination(for: .newNap, context: context))
            context[keyPath: flag] = false
        }
        context.napInUse = true
        XCTAssertEqual(AppRoutePolicy.destination(for: .newNap, context: context), .alarmTab)
        XCTAssertEqual(AppRoutePolicy.destination(for: .newAlarm, context: context), .alarmEditor)
    }
}

@MainActor
final class AppRouteStoreTests: ActiveOccurrenceTestCase {
    private func checkOpen(
        _ store: AlarmStore, blocked: Bool, napInUse: Bool = false,
        file: StaticString = #filePath, line: UInt = #line
    ) async {
        await store.handleAppOpened()
        let alarms = persistence.loadUserAlarms()
        let sessions = persistence.loadWakeCheckSessions()
        let pending = persistence.loadPendingDisarmAlarmIDs()
        let calls = manager.calls
        for route in [AppRoute.newAlarm, .newNap] {
            let inbox = AppRouteInbox()
            inbox.submit(route)
            guard let request = inbox.take() else { return XCTFail("Missing route") }
            await store.handleAppOpened()
            let denied = await store.shouldPresentWakeCheckPermissionDeniedPromptOnLaunch()
            let context = AppRoutePolicy.Context(
                onboardingActive: false, wakeFlowActive: store.isWakeFlowActive(now: .now),
                permissionPromptActive: denied, alreadyPresented: false, napInUse: store.isNapInUse(now: .now)
            )
            XCTAssertEqual(context.wakeFlowActive, blocked, file: file, line: line)
            XCTAssertEqual(context.napInUse, napInUse, file: file, line: line)
            let destination = AppRoutePolicy.destination(for: request, context: context)
            let expected: AppRoutePolicy.Destination = route == .newAlarm ? .alarmEditor : (napInUse ? .alarmTab : .napEditor)
            XCTAssertEqual(destination, blocked ? nil : expected, file: file, line: line)
            XCTAssertEqual(persistence.loadUserAlarms(), alarms, file: file, line: line)
            XCTAssertEqual(persistence.loadWakeCheckSessions(), sessions, file: file, line: line)
            XCTAssertEqual(persistence.loadPendingDisarmAlarmIDs(), pending, file: file, line: line)
            XCTAssertEqual(manager.calls, calls, file: file, line: line)
        }
    }

    func testIdleRingPendingAndOpenTasks() async throws {
        let occurrence = try await prepare(.repeating)
        let store = occurrence.store
        await checkOpen(store, blocked: false)
        try await ring(occurrence)
        await checkOpen(store, blocked: true)
        visible = false
        _ = try await stopForTasks(occurrence, show: false)
        await checkOpen(store, blocked: true)
        XCTAssertNil(store.disarmPresentation)
        visible = true
        await checkOpen(store, blocked: true)
        XCTAssertNotNil(store.disarmPresentation)
    }

    func testPendingIDBeforeProcessing() async throws {
        let occurrence = try await prepare(.kept)
        persistence.savePendingDisarmAlarmIDs([occurrence.id])
        XCTAssertTrue(occurrence.store.isWakeFlowActive(now: .now))
    }

    func testWakeCheckAndRingingBackup() async throws {
        let alarm = makeAlarm(.kept)
        let store = try await makeStore([alarm])
        try await startCheck(store, alarm.id)
        let session = try XCTUnwrap(store.wakeCheckSessions[alarm.id])
        await checkOpen(store, blocked: false)
        XCTAssertTrue(store.isWakeFlowActive(now: session.checkAt))
        XCTAssertFalse(store.isWakeFlowActive(now: session.deadlineAt))
        manager.alerting.insert(alarm.id)
        await checkOpen(store, blocked: true)
        XCTAssertEqual(store.runtimePhases[alarm.id], .awaitingWakeCheck)
        manager.alerting.remove(alarm.id)
        persistence.saveWakeCheckSessions([alarm.id: dueSession(alarm.id)])
        await checkOpen(store, blocked: true)
        XCTAssertNotNil(store.wakeUpCheckConfirmationPresentation)
        await store.confirmWakeUpCheck(for: alarm.id)
        await checkOpen(store, blocked: false)
    }

    func testRingingBridgeWithAndWithoutSession() async throws {
        let occurrence = try await prepare(.modified)
        try await ring(occurrence)
        await checkOpen(occurrence.store, blocked: true)
        var alarm = occurrence.alarm
        alarm.lifecycleState = .awaitingWakeCheck
        persistence.saveUserAlarms([alarm])
        let parent = alarm.id
        var session = dueSession(parent)
        session.checkAt = .now.addingTimeInterval(60)
        persistence.saveWakeCheckSessions([parent: session])
        await checkOpen(occurrence.store, blocked: true)
        XCTAssertEqual(occurrence.store.runtimePhases[parent], .awaitingWakeCheck)
    }

    private func dueSession(_ id: UUID) -> WakeCheckSession {
        WakeCheckSession(alarmID: id, cycle: 1, checkAt: .now.addingTimeInterval(-30),
                         deadlineAt: .now.addingTimeInterval(180), notificationID: "test")
    }

    func testRunningPausedAndCheckingNap() async throws {
        var nap = makeAlarm(.nap)
        nap.trigger = .fixed(.now.addingTimeInterval(600))
        let store = try await makeStore([nap])
        await checkOpen(store, blocked: false, napInUse: true)
        await store.pauseNap()
        XCTAssertTrue(store.activeNap?.isPaused == true)
        await checkOpen(store, blocked: false, napInUse: true)
        await store.resumeNap()
        nap.trigger = .fixed(.now.addingTimeInterval(-60))
        persistence.saveUserAlarms([nap])
        try await startCheck(store, nap.id)
        XCTAssertNil(store.runningNap(now: .now))
        await checkOpen(store, blocked: false, napInUse: true)
    }
}
