import XCTest

@testable import OpenAlarmSchedulingCore

final class AppRouteTests: XCTestCase {
    func testExactURLs() throws {
        for route in [AppRoute.newAlarm, .newNap, .alarms, .editAlarm(UUID())] {
            XCTAssertEqual(AppRoute(url: route.url), route)
        }
        XCTAssertEqual(AppRoute.alarms.url.absoluteString, "openalarm://alarms")
        XCTAssertEqual(AppRoute.newAlarm.url.absoluteString, "openalarm://alarm/new")
        XCTAssertEqual(AppRoute.newNap.url.absoluteString, "openalarm://nap/new")
        for string in ["openalarm://alarm", "openalarm://nap", "openalarm://nap/extend?minutes=1",
                       "openalarm://alarm/edit?id=bad", "openalarm://alarm/edit", "https://alarm/new", "openalarm://nap/new/",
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
        XCTAssertEqual(AppRoutePolicy.destination(for: .alarms, context: context), .alarmTab)
        let id = UUID()
        XCTAssertEqual(AppRoutePolicy.destination(for: .editAlarm(id), context: context), .alarmTab)
        context.editableAlarmID = id
        XCTAssertEqual(AppRoutePolicy.destination(for: .editAlarm(id), context: context), .editAlarm(id))
        for flag in [\AppRoutePolicy.Context.onboardingActive, \.wakeFlowActive,
                     \.permissionPromptActive, \.alreadyPresented] {
            context[keyPath: flag] = true
            XCTAssertNil(AppRoutePolicy.destination(for: .editAlarm(id), context: context))
            XCTAssertNil(AppRoutePolicy.destination(for: .newAlarm, context: context))
            XCTAssertNil(AppRoutePolicy.destination(for: .newNap, context: context))
            XCTAssertNil(AppRoutePolicy.destination(for: .alarms, context: context))
            context[keyPath: flag] = false
        }
        context.napInUse = true
        XCTAssertEqual(AppRoutePolicy.destination(for: .newNap, context: context), .alarmTab)
        XCTAssertEqual(AppRoutePolicy.destination(for: .newAlarm, context: context), .alarmEditor)
    }
}

@MainActor
final class AppRouteStoreTests: ActiveOccurrenceTestCase {
    private struct OpenResult: Equatable {
        let alarms: [UserAlarm]
        let sessions: [UUID: WakeCheckSession]
        let persistedAlarms: [UserAlarm]
        let persistedSessions: [UUID: WakeCheckSession]
        let pendingDisarms: Set<UUID>
        let pendingChecks: Set<UUID>
        let calls: [FinishAlarmManager.Call]
    }

    private func makeOnboarding(store: AlarmStore, defaults: UserDefaults) -> OnboardingEngine {
        let engine = OnboardingEngine(
            userDefaults: defaults, alarmPersistence: AlarmPersistence(defaults: defaults),
            alarmPermissionStatusProvider: { .authorized },
            notificationPermissionStatusProvider: { store.notificationPermissionStatus },
            taskPermissionStatusProvider: { _ in .authorized },
            requestAlarmAuthorization: { .authorized }, openSystemSettings: {}
        )
        engine.completeOneTimeWelcome()
        engine.skipOneTimeDefaultSharedSettings()
        engine.handleAppOpened()
        return engine
    }

    private func assertRoutesPreserveAppOpen(
        blocked: Bool, napInUse: Bool = false, file: StaticString = #filePath, line: UInt = #line
    ) async {
        let initial = defaults.persistentDomain(forName: suite) ?? [:]

        func open(_ route: AppRoute?) async -> OpenResult {
            let name = "route-\(UUID())"
            let copy = UserDefaults(suiteName: name)!
            copy.setPersistentDomain(initial, forName: name)
            defer { copy.removePersistentDomain(forName: name) }
            let persistence = AlarmPersistence(defaults: copy)
            let manager = self.manager.copyForAppOpen()
            let store = launchStore(manager: manager, defaults: copy)
            let onboarding = makeOnboarding(store: store, defaults: copy)
            let inbox = AppRouteInbox()
            if let route { inbox.submit(route) }
            let request = inbox.take()
            XCTAssertEqual(request, route, file: file, line: line)
            await store.handleAppOpened()
            if let request {
                let denied = await store.shouldPresentWakeCheckPermissionDeniedPromptOnLaunch()
                let context = AppRoutePolicy.refreshedContext(
                    store: store, onboarding: onboarding, permissionPromptActive: denied, alreadyPresented: false
                )
                XCTAssertEqual(context.wakeFlowActive, blocked, file: file, line: line)
                XCTAssertEqual(context.napInUse, napInUse, file: file, line: line)
                let destination = AppRoutePolicy.destination(for: request, context: context)
                let expected: AppRoutePolicy.Destination = request == .newAlarm
                    ? .alarmEditor : (napInUse || request != .newNap ? .alarmTab : .napEditor)
                XCTAssertEqual(destination, blocked ? nil : expected, file: file, line: line)
            }
            return OpenResult(
                alarms: store.alarms, sessions: store.wakeCheckSessions,
                persistedAlarms: persistence.loadUserAlarms(), persistedSessions: persistence.loadWakeCheckSessions(),
                pendingDisarms: persistence.loadPendingDisarmAlarmIDs(),
                pendingChecks: persistence.loadPendingWakeUpCheckShowConfirmUIIDs(), calls: manager.calls
            )
        }

        let baseline = await open(nil)
        for route in [AppRoute.newAlarm, .newNap, .alarms, .editAlarm(UUID())] {
            let routed = await open(route)
            XCTAssertEqual(routed, baseline, file: file, line: line)
        }
    }

    func testGrantedNotificationsClearColdStartPromptBeforeRouting() async throws {
        let store = try await makeStore([makeAlarm(.kept)])
        let onboarding = makeOnboarding(store: store, defaults: defaults)
        await store.handleAppOpened()
        let denied = await store.shouldPresentWakeCheckPermissionDeniedPromptOnLaunch()
        XCTAssertEqual(store.notificationPermissionStatus, .authorized)
        XCTAssertEqual(onboarding.activeStep, .reusable(.notificationPermissionPrePrompt))
        let context = AppRoutePolicy.refreshedContext(
            store: store, onboarding: onboarding, permissionPromptActive: denied, alreadyPresented: false
        )
        XCTAssertFalse(onboarding.isPresentingOnboarding)
        XCTAssertEqual(AppRoutePolicy.destination(for: .newAlarm, context: context), .alarmEditor)
        XCTAssertEqual(AppRoutePolicy.destination(for: .newNap, context: context), .napEditor)
        XCTAssertEqual(AppRoutePolicy.destination(for: .alarms, context: context), .alarmTab)
    }

    func testFailedReadBlocksRoutesForExpiredNap() async throws {
        let occurrence = try await prepare(.nap)
        manager.alerting.insert(occurrence.id)
        manager.failRead = true
        await occurrence.store.handleAppOpened()
        XCTAssertNil(occurrence.store.runningNap(now: .now))
        XCTAssertTrue(occurrence.store.remoteStates.isEmpty)
        XCTAssertTrue(occurrence.store.runtimePhases.isEmpty)
        await assertRoutesPreserveAppOpen(blocked: true)
    }

    func testNapDeletedByIntentNoLongerBlocksRoutes() async throws {
        let occurrence = try await prepare(.nap)
        try await ring(occurrence)
        let store = occurrence.store
        XCTAssertTrue(store.isWakeFlowActive(now: .now))
        await AlarmIntentLifecycle.deleteNap(
            napID: occurrence.id, persistence: persistence, alarmManager: manager,
            defaults: defaults, cancelNotification: { _ in }
        )
        await store.handleAppOpened()
        XCTAssertNil(store.activeNap)
        XCTAssertFalse(store.isWakeFlowActive(now: .now))
        store.remoteStates[occurrence.id] = .alerting
        XCTAssertFalse(store.isWakeFlowActive(now: .now))
        await assertRoutesPreserveAppOpen(blocked: false)
    }

    func testRingingBackstopWithoutSlotOrParentBlocksBothRoutes() async throws {
        let id = UUID()
        try await manager.schedule(id: id, configuration: .forceClose(
            makeAlarm(.kept), fireAt: .now, initialSettings, ringtoneID: nil
        ))
        manager.alerting.insert(id)
        XCTAssertNil(BackstopSlotStore.parentID(forBackstop: id, defaults: defaults))
        XCTAssertNil(launchStore().resolveParentAlarm(for: id))
        await assertRoutesPreserveAppOpen(blocked: true)
    }

    func testBackstopThatStartsRingingAfterRefreshBlocksRoutes() async throws {
        let occurrence = try await prepare(.kept)
        let store = occurrence.store
        await store.handleAppOpened()
        let slot = UUID()
        BackstopSlotStore.set(backstopID: slot, forParent: occurrence.id, defaults: defaults)
        try await manager.schedule(id: slot, configuration: .forceClose(
            occurrence.alarm, fireAt: .now, initialSettings, ringtoneID: nil
        ))
        manager.alerting.insert(slot)
        XCTAssertTrue(store.isWakeFlowActive(now: .now))
    }

    func testIdleRingPendingAndOpenTasks() async throws {
        let occurrence = try await prepare(.repeating)
        let store = occurrence.store
        await assertRoutesPreserveAppOpen(blocked: false)
        try await ring(occurrence)
        await assertRoutesPreserveAppOpen(blocked: true)
        visible = false
        _ = try await stopForTasks(occurrence, show: false)
        await assertRoutesPreserveAppOpen(blocked: true)
        XCTAssertNil(store.disarmPresentation)
        visible = true
        await store.handleAppOpened()
        await assertRoutesPreserveAppOpen(blocked: true)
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
        await assertRoutesPreserveAppOpen(blocked: false)
        XCTAssertTrue(store.isWakeFlowActive(now: session.checkAt))
        XCTAssertFalse(store.isWakeFlowActive(now: session.deadlineAt))
        manager.alerting.insert(alarm.id)
        await store.handleAppOpened()
        await assertRoutesPreserveAppOpen(blocked: true)
        XCTAssertEqual(store.runtimePhases[alarm.id], .awaitingWakeCheck)
        manager.alerting.remove(alarm.id)
        persistence.saveWakeCheckSessions([alarm.id: dueSession(alarm.id)])
        await store.handleAppOpened()
        await assertRoutesPreserveAppOpen(blocked: true)
        XCTAssertNotNil(store.wakeUpCheckConfirmationPresentation)
        await store.confirmWakeUpCheck(for: alarm.id)
        await assertRoutesPreserveAppOpen(blocked: false)
    }

    func testRingingBridgeWithAndWithoutSession() async throws {
        let occurrence = try await prepare(.modified)
        try await ring(occurrence)
        await assertRoutesPreserveAppOpen(blocked: true)
        var alarm = occurrence.alarm
        alarm.lifecycleState = .awaitingWakeCheck
        persistence.saveUserAlarms([alarm])
        let parent = alarm.id
        var session = dueSession(parent)
        session.checkAt = .now.addingTimeInterval(60)
        persistence.saveWakeCheckSessions([parent: session])
        await occurrence.store.handleAppOpened()
        await assertRoutesPreserveAppOpen(blocked: true)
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
        await assertRoutesPreserveAppOpen(blocked: false, napInUse: true)
        await store.pauseNap()
        XCTAssertTrue(store.activeNap?.isPaused == true)
        await assertRoutesPreserveAppOpen(blocked: false, napInUse: true)
        await store.resumeNap()
        nap.trigger = .fixed(.now.addingTimeInterval(-60))
        persistence.saveUserAlarms([nap])
        try await startCheck(store, nap.id)
        XCTAssertNil(store.runningNap(now: .now))
        await assertRoutesPreserveAppOpen(blocked: false, napInUse: true)
    }
}
