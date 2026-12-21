import XCTest

@testable import OpenAlarmSchedulingCore

@MainActor
final class FinishAlarmManager: AlarmManagerScheduling {
    enum Call: Equatable {
        case schedule(UUID), stop(UUID), cancel(UUID)
    }

    private(set) var requests: [UUID: AlarmSchedulingRequest] = [:]
    private(set) var calls: [Call] = []
    var alerting = Set<UUID>()
    var failCancelIDs = Set<UUID>()
    var failScheduleID: UUID?
    var failRead = false
    var holdID: UUID?
    var onHold: (() -> Void)?
    private var held: CheckedContinuation<Void, Never>?

    var alarms: [ScheduledAlarm] {
        get throws {
            if failRead { throw CocoaError(.fileReadUnknown) }
            return requests.keys.map { ScheduledAlarm(id: $0, state: alerting.contains($0) ? .alerting : .scheduled) }
        }
    }

    func alarmUpdatesForStore() -> AsyncStream<[ScheduledAlarm]>? { nil }

    func schedule(id: UUID, configuration: AlarmSchedulingRequest) async throws {
        calls.append(.schedule(id))
        if id == failScheduleID { throw NSError(domain: "FinishTests", code: 43) }
        if id == holdID {
            holdID = nil
            await withCheckedContinuation { continuation in
                held = continuation
                onHold?()
            }
        }
        requests[id] = configuration
        alerting.remove(id)
    }

    func releaseSchedule() {
        held?.resume()
        held = nil
    }

    func stop(id: UUID) throws {
        calls.append(.stop(id))
        guard let request = requests[id] else { throw CocoaError(.fileNoSuchFile) }
        guard alerting.remove(id) != nil else { return }
        if case .primary(_, .relative(_, _, let days), _, _, _) = request, !days.isEmpty { return }
        requests[id] = nil
    }

    func cancel(id: UUID) throws {
        calls.append(.cancel(id))
        if failCancelIDs.contains(id) { throw NSError(domain: "FinishTests", code: 42) }
        guard requests.removeValue(forKey: id) != nil else { throw CocoaError(.fileNoSuchFile) }
        alerting.remove(id)
    }
}

@MainActor
private final class FinishNotifications: WakeUpCheckNotificationServicing {
    func scheduleWakeCheckNotification(
        alarmID: UUID, cycle: Int, triggerDate: Date, shouldSchedule: @escaping @MainActor () -> Bool
    ) async {}
    func cancelNotification(id: String) {}
    func ensureCategoryRegistered() {}
}

@MainActor
class WakeCheckFinishTestCase: XCTestCase {
    enum Kind { case disposable, kept, repeating, nap }
    enum Outcome { case deleted, off, rearmed }

    let manager = FinishAlarmManager()
    let suite = "wake-finish-\(UUID())"
    lazy var defaults = UserDefaults(suiteName: suite)!
    lazy var persistence = AlarmPersistence(defaults: defaults)
    var visible = true

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: suite)
    }

    func makeAlarm(_ kind: Kind, hour: Int = 11) -> UserAlarm {
        UserAlarm(
            trigger: kind == .nap ? .fixed(.now.addingTimeInterval(-60)) : .time(hour: hour, minute: 0),
            recurrence: kind == .repeating ? .weekly([.monday, .friday]) : .none,
            type: kind == .nap ? .nap(NapConfig(durationMinutes: 20, pausedRemainingSeconds: nil)) : .regular,
            deleteAfterUse: kind == .disposable || kind == .nap
        )
    }

    func makeStore(_ alarms: [UserAlarm], napDefaults: Bool = false) async throws -> AlarmStore {
        var settings = SharedAlarmSettings.featureDefaults
        settings.wakeUpCheckEnabled = true
        settings.tasks = [.scanObject(objectClass: "mug"), .steps(count: 30)]
        persistence.saveDefaultSharedSettings(settings)
        if napDefaults { persistence.saveNapDefaultSharedSettings(settings) }
        persistence.saveUserAlarms(alarms)
        for alarm in alarms where alarm.isEnabled {
            try await manager.schedule(id: alarm.id, configuration: .makeConfiguration(
                for: alarm, schedule: .runtimeSchedule(for: alarm), defaultSharedSettings: settings
            ))
        }
        return launchStore()
    }

    func launchStore() -> AlarmStore {
        AlarmStore(
            alarmManager: manager,
            permissionService: TestAlarmPermissions(),
            notificationPermissionService: TestNotificationPermissions(),
            environment: AlarmStoreEnvironment(
                liveActivitiesEnabled: { true },
                isInteractivelyVisible: { [weak self] in self?.visible == true },
                syncNapActivity: { _ in },
                stopNapActivity: {},
                openSettings: {},
                protectedDataAvailableNotification: nil
            ),
            userDefaults: defaults,
            wakeCheckNotificationService: FinishNotifications()
        )
    }

    func ringAndStop(_ id: UUID) throws {
        var sessions = persistence.loadWakeCheckSessions()
        if sessions[id] != nil {
            sessions[id]?.checkAt = .now.addingTimeInterval(-90)
            sessions[id]?.deadlineAt = .now.addingTimeInterval(-1)
            persistence.saveWakeCheckSessions(sessions)
        }
        manager.alerting.insert(id)
        try manager.stop(id: id)
        persistence.savePendingDisarmAlarmIDs([id])
    }

    func startCheck(_ store: AlarmStore, _ id: UUID, cycle: Int = 1) async throws {
        try ringAndStop(id)
        await store.handleAppOpened()
        XCTAssertEqual(store.disarmPresentation?.id, id)
        await store.completeDisarmChallenge(for: id)
        XCTAssertEqual(store.wakeCheckSessions[id]?.cycle, cycle)
        XCTAssertEqual(store.wakeCheckSessions[id]?.modifiedDuringSession, false)
        guard case .wakeCheckBackup = manager.requests[id] else { return XCTFail("Missing backup") }
    }

    func removePhoto(_ store: AlarmStore) async {
        var settings = store.defaultSharedSettings
        settings.tasks = [.steps(count: 30)]
        store.updateDefaultSharedSettings(settings)
        await store.settingsRescheduleTask?.value
    }

    func edit(_ store: AlarmStore, _ alarm: UserAlarm) async throws {
        var draft = AlarmDraft(alarm: alarm)
        draft.name = "Edited"
        try await store.updateAlarm(alarm, with: draft)
        XCTAssertEqual(store.wakeCheckSessions[alarm.id]?.modifiedDuringSession, true)
    }

    func assertOutcome(_ outcome: Outcome, _ store: AlarmStore, _ id: UUID) {
        XCTAssertNil(store.wakeCheckSessions[id])
        let record = store.alarms.first { $0.id == id }
        XCTAssertEqual(persistence.loadUserAlarms().first { $0.id == id }, record)
        switch outcome {
        case .deleted:
            XCTAssertNil(record)
            XCTAssertFalse(store.regularAlarms.contains { $0.id == id })
            XCTAssertNil(manager.requests[id])
        case .off:
            XCTAssertEqual(record?.isEnabled, false)
            XCTAssertEqual(record?.lifecycleState, .completed)
            XCTAssertNil(manager.requests[id])
        case .rearmed:
            XCTAssertEqual(record?.isEnabled, true)
            guard case .primary = manager.requests[id] else { return XCTFail("Missing primary registration") }
        }
    }
}
