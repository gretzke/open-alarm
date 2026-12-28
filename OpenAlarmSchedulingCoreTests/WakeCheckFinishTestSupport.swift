import XCTest

@testable import OpenAlarmSchedulingCore

extension AlarmStore {
    func hasPendingEdit(_ id: UUID) -> Bool? {
        alarms.first { $0.id == id }?.changedWhileRunning
    }
}

@MainActor
final class FinishAlarmManager: AlarmManagerScheduling {
    enum Call: Equatable {
        case schedule(UUID), stop(UUID), cancel(UUID)
    }

    private(set) var registrationRevision = 0
    private(set) var requests: [UUID: AlarmSchedulingRequest] = [:] {
        didSet { registrationRevision += 1 }
    }
    private(set) var calls: [Call] = []
    var alerting = Set<UUID>()
    var failCancelIDs = Set<UUID>()
    var failOnce = Set<UUID>()
    var failFirstBridge = false
    var afterSchedule: ((UUID) -> Void)?
    var failScheduleID: UUID?
    var failAllSchedules = false
    var onScheduleFailure: ((UUID) -> Void)?
    var rejectDuplicateID = false
    var retainStoppedID: UUID?
    var beforeWrite: (@MainActor (UUID) async throws -> Void)?
    var failRead = false
    var failNextRead = false
    var failReadCount = 0
    private(set) var readCount = 0
    private(set) var readsAtLastStop = 0
    var failNextSchedule = false
    var holdNextSchedule = false
    var holdID: UUID?
    var onHold: (() -> Void)?
    var onCancel: ((UUID) -> Void)?
    private var held: CheckedContinuation<Void, Never>?

    var alarms: [ScheduledAlarm] {
        get throws {
            readCount += 1
            if failRead || failNextRead || failReadCount > 0 {
                failNextRead = false
                failReadCount = max(0, failReadCount - 1)
                throw CocoaError(.fileReadUnknown)
            }
            return requests.map { id, request in
                let schedule: AlarmSchedule
                switch request {
                case .primary(_, let value, _, _, _), .bridge(_, _, let value, _, _): schedule = value
                case .wakeCheckBackup(_, let date, _, _), .forceClose(_, let date, _, _): schedule = .fixed(date)
                }
                return ScheduledAlarm(id: id, state: alerting.contains(id) ? .alerting : .scheduled, schedule: schedule)
            }
        }
    }

    var updates: AsyncStream<[ScheduledAlarm]>?

    func alarmUpdatesForStore() -> AsyncStream<[ScheduledAlarm]>? { updates }

    func copyForAppOpen() -> FinishAlarmManager {
        let copy = FinishAlarmManager()
        copy.requests = requests
        copy.alerting = alerting
        copy.failRead = failRead
        return copy
    }

    func resetRegistrations() {
        requests.removeAll()
        calls.removeAll()
        alerting.removeAll()
        failRead = false
    }

    func expireUnansweredOneShot(_ id: UUID) {
        precondition(alerting.contains(id))
        alerting.remove(id)
        requests[id] = nil
    }

    func schedule(id: UUID, configuration: AlarmSchedulingRequest) async throws {
        calls.append(.schedule(id))
        if failFirstBridge, case .bridge = configuration {
            failFirstBridge = false
            failScheduleID = id
        }
        if failNextSchedule || failAllSchedules || id == failScheduleID || failOnce.remove(id) != nil {
            failNextSchedule = false
            onScheduleFailure?(id)
            throw NSError(domain: "FinishTests", code: 43)
        }
        if holdNextSchedule || id == holdID {
            holdNextSchedule = false
            holdID = nil
            await withCheckedContinuation { continuation in
                held = continuation
                onHold?()
            }
        }
        try await beforeWrite?(id)
        if rejectDuplicateID, requests[id] != nil { throw CocoaError(.fileWriteFileExists) }
        requests[id] = configuration
        alerting.remove(id)
        afterSchedule?(id)
    }

    func releaseSchedule() {
        held?.resume()
        held = nil
    }

    func stop(id: UUID) throws {
        readsAtLastStop = readCount
        calls.append(.stop(id))
        guard let request = requests[id] else { throw CocoaError(.fileNoSuchFile) }
        guard alerting.remove(id) != nil, id != retainStoppedID else { return }
        if case .primary(_, .relative(_, _, let days), _, _, _) = request, !days.isEmpty { return }
        requests[id] = nil
    }

    func cancel(id: UUID) throws {
        calls.append(.cancel(id))
        onCancel?(id)
        if failCancelIDs.contains(id) || failOnce.remove(id) != nil { throw NSError(domain: "FinishTests", code: 42) }
        guard requests.removeValue(forKey: id) != nil else { throw CocoaError(.fileNoSuchFile) }
        alerting.remove(id)
    }
}

@MainActor
final class FinishNotifications: WakeUpCheckNotificationServicing {
    var changes: [String] = []
    func scheduleWakeCheckNotification(
        alarmID: UUID, cycle: Int, triggerDate: Date, shouldSchedule: @escaping @MainActor () -> Bool
    ) async { changes.append(alarmID.uuidString) }
    func cancelNotification(id: String) { changes.append(id) }
    func ensureCategoryRegistered() {}
}

@MainActor
class WakeCheckFinishTestCase: XCTestCase {
    enum Kind { case disposable, kept, repeating, nap }
    enum Outcome { case deleted, off, rearmed }

    let manager = FinishAlarmManager()
    let notifications = FinishNotifications()
    let permissions = TestAlarmPermissions()
    let suite = "wake-finish-\(UUID())"
    lazy var defaults = UserDefaults(suiteName: suite)!
    lazy var persistence = AlarmPersistence(defaults: defaults)
    var visible = true
    var guardTime: Date?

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

    func launchStore(manager: FinishAlarmManager? = nil, defaults: UserDefaults? = nil) -> AlarmStore {
        AlarmStore(
            alarmManager: manager ?? self.manager,
            permissionService: permissions,
            notificationPermissionService: TestNotificationPermissions(),
            environment: AlarmStoreEnvironment(
                liveActivitiesEnabled: { true },
                isInteractivelyVisible: { [weak self] in self?.visible == true },
                syncNapActivity: { _ in },
                stopNapActivity: {},
                openSettings: {},
                protectedDataAvailableNotification: nil,
                now: { [weak self] in self?.guardTime ?? .now }
            ),
            userDefaults: defaults ?? self.defaults,
            wakeCheckNotificationService: notifications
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

    func startCheck(_ store: AlarmStore, _ id: UUID, cycle: Int = 1, edited: Bool = false) async throws {
        try ringAndStop(id)
        await store.handleAppOpened()
        XCTAssertEqual(store.disarmPresentation?.id, id)
        await store.completeDisarmChallenge(for: id)
        XCTAssertEqual(store.wakeCheckSessions[id]?.cycle, cycle)
        XCTAssertEqual(store.hasPendingEdit(id), edited)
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
        XCTAssertEqual(store.hasPendingEdit(alarm.id), true)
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

@MainActor
class ActiveOccurrenceTestCase: WakeCheckFinishTestCase {
    enum AlarmKind: CaseIterable {
        case disposable, kept, repeating, modified, nap, tryOut

        var outcome: Outcome {
            switch self {
            case .disposable, .nap, .tryOut: .deleted
            case .kept: .off
            case .repeating, .modified: .rearmed
            }
        }
    }

    enum Change: CaseIterable { case defaults, disable }
    enum State: CaseIterable { case ringing, snoozed, tasks }

    struct Occurrence {
        let kind: AlarmKind
        let alarm: UserAlarm
        let store: AlarmStore
        var bridgeIndex = 0
        var id: UUID { alarm.activeOverride?.bridgeAlarmIDs[bridgeIndex] ?? alarm.id }
    }

    var references: AlertReferenceStore { AlertReferenceStore(defaults: defaults) }

    var initialSettings: SharedAlarmSettings {
        var settings = SharedAlarmSettings.featureDefaults
        settings.snoozeEnabled = true
        settings.maxSnoozes = 3
        settings.tasks = [.steps(count: 30)]
        settings.wakeUpCheckEnabled = true
        return settings
    }

    // Exercise weekly replacement without requesting a second ring today.
    func weeklyEditTime(minutesAgo: Int = 20) -> Date {
        max(Calendar.current.startOfDay(for: .now), .now.addingTimeInterval(-Double(minutesAgo * 60)))
    }

    func prepare(
        _ kind: AlarmKind, age: TimeInterval = 60, napDefaults: Bool = false,
        overrideKind: OverrideKind = .modifyNext, now: Date = .now
    ) async throws -> Occurrence {
        manager.resetRegistrations()
        defaults.removePersistentDomain(forName: suite)
        let settings = initialSettings
        persistence.saveDefaultSharedSettings(settings)
        if napDefaults { persistence.saveNapDefaultSharedSettings(settings) }

        let calendar = Calendar.autoupdatingCurrent
        let due = try XCTUnwrap(calendar.dateInterval(of: .minute, for: now.addingTimeInterval(-age))?.start)
        let repeating = kind == .repeating || kind == .modified
        let fixed = kind == .nap || kind == .tryOut
        var alarm = UserAlarm(
            trigger: fixed ? .fixed(due) : .time(
                hour: calendar.component(.hour, from: due), minute: calendar.component(.minute, from: due)
            ),
            recurrence: repeating ? .weekly(AlarmWeekday.allCases) : .none,
            deleteAfterUse: kind == .disposable || fixed
        )
        if kind == .nap { alarm.type = .nap(NapConfig(durationMinutes: 20, pausedRemainingSeconds: nil)) }
        if kind == .tryOut {
            alarm.type = .tryOut
            alarm.settingsMode = .custom(settings)
        }

        if kind == .modified {
            let ids = (0..<SchedulingConstants.bridgeWindowSize).map { _ in UUID() }
            let canonical: Date
            let anchor: Date
            switch overrideKind {
            case .modifyNext:
                canonical = due.addingTimeInterval(due == calendar.startOfDay(for: due) ? 60 : -60)
                alarm.trigger = .time(hour: calendar.component(.hour, from: canonical),
                                      minute: calendar.component(.minute, from: canonical))
                alarm.nextTriggerOverrideDate = due
                anchor = max(due, canonical)
            case .skipNext:
                canonical = due
                alarm.isEnabled = false
                anchor = try XCTUnwrap(calendar.date(byAdding: .day, value: -1, to: due))
            }
            alarm.activeOverride = OverrideState(kind: overrideKind, bridgeAlarmIDs: ids, restoreAnchorDate: anchor)
            for (day, id) in ids.enumerated() {
                let date = day == 0 ? due : try XCTUnwrap(calendar.date(byAdding: .day, value: day, to: canonical))
                try await register(alarm, id: id, date: date, schedule: .fixed(date), settings: settings)
            }
        } else {
            try await register(alarm, id: alarm.id, date: due, schedule: .runtimeSchedule(for: alarm), settings: settings)
        }
        persistence.saveUserAlarms([alarm])
        return Occurrence(kind: kind, alarm: alarm, store: launchStore())
    }

    func register(
        _ alarm: UserAlarm, id: UUID, date: Date, schedule: AlarmSchedule, settings: SharedAlarmSettings
    ) async throws {
        let tone = references.reference(alarmKitID: id)?.ringtoneID ?? settings.ringtoneID
        references.record(
            AlertReference(expectedFireDate: date, ringtoneID: tone, parentAlarmID: alarm.id), alarmKitID: id
        )
        try await scheduleRegistration(alarm, id: id, schedule: schedule, settings: settings, tone: tone)
    }

    private func scheduleRegistration(
        _ alarm: UserAlarm, id: UUID, schedule: AlarmSchedule, settings: SharedAlarmSettings, tone: String
    ) async throws {
        let request: AlarmSchedulingRequest = id == alarm.id
            ? .primary(alarm, schedule, settings, forceDisableSnooze: false, ringtoneID: tone)
            : .bridge(alarm, bridgeID: id, schedule, settings, ringtoneID: tone)
        try await manager.schedule(id: id, configuration: request)
    }

    // Advance the recorded fire time into the grace window without waiting on the wall clock.
    func makeDue(_ id: UUID) throws {
        let reference = try XCTUnwrap(references.reference(alarmKitID: id))
        XCTAssertGreaterThan(reference.expectedFireDate, .now)
        references.record(AlertReference(
            expectedFireDate: .now.addingTimeInterval(-60), ringtoneID: reference.ringtoneID,
            parentAlarmID: reference.parentAlarmID, isSnooze: reference.isSnooze
        ), alarmKitID: id)
    }

    func waitForUpdate(_ condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async {
        let deadline = ContinuousClock.now + .seconds(2)
        while !condition(), ContinuousClock.now < deadline { await Task.yield() }
        XCTAssertTrue(condition(), "Alarm update was not applied", file: file, line: line)
    }

    func ring(_ occurrence: Occurrence, observed: Bool = true) async throws {
        let id = occurrence.id
        _ = try XCTUnwrap(manager.requests[id])
        if references.reference(alarmKitID: id)?.isPendingSnooze(at: .now) == true { try makeDue(id) }
        manager.alerting.insert(id)
        if observed {
            await occurrence.store.handleAppOpened()
            XCTAssertEqual(occurrence.store.runtimePhases[occurrence.alarm.id], .alerting(alarmKitID: id))
        }
    }

    @discardableResult
    func snooze(
        _ occurrence: Occurrence, observed: Bool = true, duringGap: (() async throws -> Void)? = nil
    ) async throws -> Date {
        let id = occurrence.id
        XCTAssertTrue(manager.alerting.contains(id))
        var alarms = persistence.loadUserAlarms()
        let index = try XCTUnwrap(alarms.firstIndex { $0.id == occurrence.alarm.id })
        var alarm = alarms[index]
        AlarmIntentLifecycle.recordRing(id, for: alarm, alarmManager: manager, defaults: defaults)
        let settings = effectiveDefaults(occurrence)
        let resolved = alarm.resolvedSharedSettings(defaults: settings)
        let fired = references.reference(alarmKitID: id)
        let tone = RingtoneCatalog.resolve(
            fired?.ringtoneID
                ?? LastRingtoneStore.lastRingtoneID(forAlarm: alarm.id, defaults: defaults)
                ?? resolved.ringtoneID
        ).id
        XCTAssertTrue(resolved.canSnoozeAgain(currentCount: alarm.snoozeCount))
        AlarmIntentLifecycle.clearEarlierDisarmForSnooze(
            alarm: &alarm, alarms: alarms, persistence: persistence, alarmManager: manager, defaults: defaults
        )
        alarm.snoozeCount += 1
        alarm.updatedAt = .now
        let seconds = resolved.snoozeDurationMinutes == 0
            ? SchedulingConstants.debugSentinelSeconds
            : TimeInterval(resolved.snoozeDurationMinutes * 60)
        let date = Date.now.addingTimeInterval(seconds)
        if alarm.isNap {
            alarm.fixedTriggerDate = date
            alarm.pausedRemainingSeconds = nil
        }
        alarms[index] = alarm
        persistence.saveUserAlarms(alarms)
        references.record(
            AlertReference(expectedFireDate: date, ringtoneID: tone, parentAlarmID: alarm.id, isSnooze: true), alarmKitID: id
        )
        try manager.stop(id: id)
        try? manager.cancel(id: id)
        try await duringGap?()
        do {
            try await scheduleRegistration(alarm, id: id, schedule: .fixed(date), settings: settings, tone: tone)
        } catch {
            if alarm.isRepeating, id != alarm.id, let fired {
                references.record(fired, alarmKitID: id)
            } else {
                references.clear(alarmKitID: id)
            }
            if alarm.isRepeating {
                await AlarmIntentLifecycle.routeLimitReachedToDisarm(
                    intentID: id, alarms: persistence.loadUserAlarms(), persistence: persistence,
                    alarmManager: manager, defaults: defaults
                )
                NotificationCenter.default.post(name: .disarmChallengeRequested, object: nil)
            }
            throw error
        }
        if observed {
            await occurrence.store.handleAppOpened()
            XCTAssertEqual(occurrence.store.alarms.first?.snoozeCount, alarm.snoozeCount)
        }
        assertRegistration(occurrence, schedule: .fixed(date), settings: settings, tone: tone)
        return date
    }

    // Mirror the resolved path in StopIntent.perform up to the app notification.
    // Backstops pass the parent ID, even though a different registration is ringing.
    func performStopIntent(_ registrationID: UUID, afterStop: () async -> Void = {}) async throws {
        let id: UUID
        let isAuxiliary: Bool
        switch manager.requests[registrationID] {
        case .forceClose(let parent, _, _, _), .wakeCheckBackup(let parent, _, _, _):
            id = parent.id
            isAuxiliary = true
        default:
            id = registrationID
            isAuxiliary = false
        }
        var pending = persistence.loadPendingDisarmAlarmIDs()
        pending.insert(id)
        persistence.savePendingDisarmAlarmIDs(pending)
        let ringing = (try? manager.alarms) ?? (try? manager.alarms) ?? []
        try? manager.stop(id: id)
        await afterStop()
        let resolved = try XCTUnwrap(AlarmIntentLifecycle.resolveParentAlarm(
            for: id, in: persistence.loadUserAlarms(), persistence: persistence, alertReferenceStore: references
        ))
        AlarmIntentLifecycle.recordRing(id, for: resolved.alarm, alarmManager: manager, defaults: defaults,
                                        registrations: ringing, isAuxiliary: isAuxiliary)
        let parentID = resolved.alarm.id
        let previous = BackstopSlotStore.backstopID(forParent: parentID, defaults: defaults)
        if !persistence.effectiveTasks(from: resolved.settings).isEmpty || resolved.settings.wakeUpCheckEnabled {
            await AlarmIntentLifecycle.scheduleDisarmBackstop(
                for: resolved.alarm, settings: resolved.settings, replacing: previous, intentID: id,
                persistence: persistence, alarmManager: manager, defaults: defaults
            )
        } else if let slot = BackstopSlotStore.clear(forParent: parentID, defaults: defaults) {
            try? manager.stop(id: slot)
            try? manager.cancel(id: slot)
        }
        AlarmIntentLifecycle.removeMissedCheckNotification(
            for: parentID, persistence: persistence, remove: notifications.cancelNotification
        )
        await AlarmIntentLifecycle.restoreRegularRing(
            parentID: parentID, intentID: id, persistence: persistence, alarmManager: manager, defaults: defaults
        )
    }

    @discardableResult
    func stopForTasks(_ occurrence: Occurrence, show: Bool = true) async throws -> UUID {
        XCTAssertTrue(manager.alerting.contains(occurrence.id))
        try await performStopIntent(occurrence.id)
        let slot = try XCTUnwrap(BackstopSlotStore.backstopID(forParent: occurrence.alarm.id, defaults: defaults))
        guard case .forceClose(let parent, let date, _, _) = manager.requests[slot] else {
            XCTFail("Missing disarm backstop")
            return slot
        }
        XCTAssertEqual(parent.id, occurrence.alarm.id)
        if occurrence.id != parent.id && persistence.loadPendingDisarmAlarmIDs().contains(parent.id) {
            // Stop moved the retired bridge's pending request and reference to the parent.
            XCTAssertEqual(references.reference(alarmKitID: parent.id), references.reference(alarmKitID: occurrence.id))
        } else {
            XCTAssertEqual(date, references.reference(alarmKitID: parent.id)?.expectedFireDate)
        }
        if show {
            await occurrence.store.handleAppOpened()
            XCTAssertEqual(occurrence.store.disarmPresentation?.id, parent.id)
        }
        return slot
    }

    func effectiveDefaults(_ occurrence: Occurrence) -> SharedAlarmSettings {
        let store = occurrence.store
        if occurrence.alarm.isNap, let nap = store.napDefaultSharedSettings { return nap }
        return store.defaultSharedSettings
    }

    func changeSettings(_ occurrence: Occurrence, _ change: Change = .defaults) async throws {
        let store = occurrence.store
        switch change {
        case .defaults:
            var settings = effectiveDefaults(occurrence)
            settings.tasks = [.steps(count: 40)]
            settings.selectRingtone(try XCTUnwrap(RingtoneCatalog.all.first { $0.id != settings.ringtoneID }).id)
            if occurrence.alarm.isNap, store.napDefaultSharedSettings != nil {
                store.updateNapDefaultSharedSettings(settings)
            } else {
                store.updateDefaultSharedSettings(settings)
            }
        case .disable:
            await store.disableWakeUpCheckFeatureGlobally()
        }
        await store.settingsRescheduleTask?.value
    }

    func assertRegistration(
        _ occurrence: Occurrence, schedule: AlarmSchedule, settings: SharedAlarmSettings,
        id: UUID? = nil, tone: String? = nil, file: StaticString = #filePath, line: UInt = #line
    ) {
        let id = id ?? occurrence.id
        let request = manager.requests[id]
        switch request {
        case .primary(let parent, let actual, let defaults, _, let ringtone) where id == occurrence.alarm.id:
            XCTAssertEqual(parent.id, id, file: file, line: line)
            XCTAssertEqual(actual, schedule, file: file, line: line)
            XCTAssertEqual(defaults, settings, file: file, line: line)
            XCTAssertEqual(ringtone, tone ?? settings.ringtoneID, file: file, line: line)
        case .bridge(let parent, let bridgeID, let actual, let defaults, let ringtone) where id != occurrence.alarm.id:
            XCTAssertEqual(parent.id, occurrence.alarm.id, file: file, line: line)
            XCTAssertEqual(bridgeID, id, file: file, line: line)
            XCTAssertEqual(actual, schedule, file: file, line: line)
            XCTAssertEqual(defaults, settings, file: file, line: line)
            XCTAssertEqual(ringtone, tone ?? settings.ringtoneID, file: file, line: line)
        default:
            XCTFail("Expected registration for \(occurrence.kind) at \(schedule)", file: file, line: line)
        }
    }

    func bridgeDates(_ ids: Set<UUID>) throws -> [Date] {
        try ids.map { try XCTUnwrap(references.reference(alarmKitID: $0)).expectedFireDate }.sorted()
    }

    @discardableResult
    func assertKeptDailyBridges(_ store: AlarmStore, keeping ids: Set<UUID>, dates: [Date]) throws -> Set<UUID> {
        let alarm = try XCTUnwrap(store.alarms.first)
        let model = Set(try XCTUnwrap(alarm.activeOverride).bridgeAlarmIDs)
        XCTAssertTrue(ids.isSubset(of: model))
        XCTAssertEqual(Set(manager.requests.keys), ids)
        XCTAssertEqual(try bridgeDates(ids), dates)
        let o = Occurrence(kind: .modified, alarm: alarm, store: store)
        for id in ids {
            let date = try XCTUnwrap(references.reference(alarmKitID: id)).expectedFireDate
            assertRegistration(o, schedule: .fixed(date), settings: store.defaultSharedSettings, id: id)
        }
        return ids
    }

    func finish(_ occurrence: Occurrence, cycle: Int = 1) async throws {
        let store = occurrence.store
        let parent = occurrence.alarm.id
        manager.failRead = false
        if !persistence.loadPendingDisarmAlarmIDs().contains(occurrence.id) {
            if !manager.alerting.contains(occurrence.id) { try await ring(occurrence) }
            try await stopForTasks(occurrence)
        } else if store.disarmPresentation == nil {
            await store.handleAppOpened()
        }
        XCTAssertEqual(store.disarmPresentation?.id, parent)
        let slot = try XCTUnwrap(BackstopSlotStore.backstopID(forParent: parent, defaults: defaults))
        let settings = try XCTUnwrap(store.alarms.first { $0.id == parent })
            .resolvedSharedSettings(defaults: effectiveDefaults(occurrence))
        // The next repeating registration can update the reference while tasks are visible.
        let tone = try XCTUnwrap(references.reference(alarmKitID: occurrence.id)?.ringtoneID)
        let bridges = Set(store.alarms.first { $0.id == parent }?.activeOverride?.bridgeAlarmIDs ?? []).subtracting([occurrence.id])
        let remainingDates = try bridgeDates(bridges)
        await store.completeDisarmChallenge(for: parent)
        XCTAssertNil(manager.requests[slot])
        XCTAssertNil(BackstopSlotStore.backstopID(forParent: parent, defaults: defaults))
        XCTAssertTrue(persistence.loadPendingDisarmAlarmIDs().isEmpty)
        if settings.wakeUpCheckEnabled {
            XCTAssertEqual(store.wakeCheckSessions[parent]?.cycle, cycle)
            guard case .wakeCheckBackup(_, let deadline, let current, let ringtone) = manager.requests[parent] else {
                return XCTFail("Expected wake-check backup")
            }
            XCTAssertEqual(deadline, store.wakeCheckSessions[parent]?.deadlineAt)
            XCTAssertEqual(current, settings)
            XCTAssertEqual(ringtone, tone)
            await store.confirmWakeUpCheck(for: parent)
        }
        if !bridges.isEmpty {
            try assertKeptDailyBridges(store, keeping: bridges, dates: remainingDates)
            await store.handleAppOpened()
            XCTAssertNil(store.alarms.first?.activeOverride)
            XCTAssertEqual(Set(manager.requests.keys), [parent])
        }
        assertOutcome(occurrence.kind.outcome, store, parent)
        if occurrence.alarm.isRepeating {
            assertRegistration(occurrence, schedule: .runtimeSchedule(for: occurrence.alarm), settings: settings, id: parent)
        }
    }

    func rearm(_ occurrence: Occurrence, toggle: Bool) async throws {
        let store = occurrence.store
        let alarm = try XCTUnwrap(store.alarms.first)
        let start = manager.calls.count
        let pending = store.disarmPresentation != nil
        let wasRinging = manager.alerting.contains(occurrence.id)
        let expected: AlarmSchedule
        if alarm.isNap {
            expected = .fixed(try XCTUnwrap(alarm.fixedTriggerDate).addingTimeInterval(600))
            await store.extendNap(byMinutes: 10)
        } else if toggle {
            try await store.setAlarmEnabled(alarm, enabled: false)
            let disabled = try XCTUnwrap(store.alarms.first)
            XCTAssertFalse(disabled.isEnabled)
            if pending { XCTAssertNil(manager.requests[alarm.id]) }
            else { XCTAssertNotNil(manager.requests[occurrence.id]) }
            try await store.setAlarmEnabled(disabled, enabled: true)
            expected = .runtimeSchedule(for: alarm)
        } else {
            var draft = AlarmDraft(alarm: alarm)
            draft.time = alarm.isRepeating ? weeklyEditTime() : Date.now.addingTimeInterval(alarm.snoozeCount > 0 ? 30 * 60 : 7200)
            try await store.updateAlarm(alarm, with: draft)
            let calendar = Calendar.autoupdatingCurrent
            expected = .relative(
                hour: calendar.component(.hour, from: draft.time), minute: calendar.component(.minute, from: draft.time),
                repeatDays: alarm.sortedRepeatDays
            )
        }
        if !alarm.isNap {
            let calls = manager.calls.dropFirst(start)
            let siblings = alarm.activeOverride?.bridgeAlarmIDs.filter { $0 != occurrence.id } ?? []
            for id in siblings {
                XCTAssertTrue(calls.contains(.stop(id)))
                XCTAssertTrue(calls.contains(.cancel(id)))
            }
            if toggle && alarm.isRepeating && (pending || occurrence.id != alarm.id) {
                assertRegistration(occurrence, schedule: expected, settings: initialSettings, id: alarm.id)
            } else {
                XCTAssertEqual(calls.count, siblings.count * 2)
                XCTAssertFalse(calls.contains(.schedule(alarm.id)))
            }
            if !pending {
                XCTAssertFalse(calls.contains(.stop(occurrence.id)) || calls.contains(.cancel(occurrence.id)))
            }
            XCTAssertEqual(manager.alerting.contains(occurrence.id), wasRinging)
            XCTAssertEqual(persistence.loadUserAlarms().first?.snoozeCount, alarm.snoozeCount)
            if !pending {
                if !wasRinging { try await ring(occurrence) }
                try await stopForTasks(occurrence)
            }
            let slot = try XCTUnwrap(BackstopSlotStore.backstopID(forParent: alarm.id, defaults: defaults))
            await store.completeDisarmChallenge(for: alarm.id)
            XCTAssertNil(manager.requests[slot])
            let backupID = try XCTUnwrap(store.wakeCheckSessions[alarm.id]?.backupID)
            guard case .wakeCheckBackup = manager.requests[backupID] else { return XCTFail("Missing check") }
            await store.confirmWakeUpCheck(for: alarm.id)
            if toggle && !alarm.isRepeating {
                assertOutcome(occurrence.kind.outcome, store, alarm.id)
                return
            }
            XCTAssertEqual(Set(manager.requests.keys), [alarm.id])
            assertRegistration(occurrence, schedule: expected, settings: effectiveDefaults(occurrence), id: alarm.id)
            assertOutcome(.rearmed, store, alarm.id)
            return
        }
        let calls = manager.calls.dropFirst(start)
        XCTAssertEqual(Array(calls), [.stop(alarm.id), .cancel(alarm.id), .schedule(alarm.id)])
        XCTAssertEqual(Set(manager.requests.keys).subtracting(
            [BackstopSlotStore.backstopID(forParent: alarm.id, defaults: defaults)].compactMap { $0 }
        ), [alarm.id])
        XCTAssertTrue(manager.alerting.isEmpty)
        assertRegistration(occurrence, schedule: expected, settings: effectiveDefaults(occurrence), id: alarm.id)
        assertOutcome(.rearmed, store, alarm.id)
        if store.disarmPresentation != nil {
            let slot = try XCTUnwrap(BackstopSlotStore.backstopID(forParent: alarm.id, defaults: defaults))
            let beforeCompletion = manager.calls.count
            await store.completeDisarmChallenge(for: alarm.id)
            XCTAssertEqual(Array(manager.calls.dropFirst(beforeCompletion)), [.stop(slot), .cancel(slot)])
            assertOutcome(.rearmed, store, alarm.id)
            assertRegistration(occurrence, schedule: expected, settings: effectiveDefaults(occurrence), id: alarm.id)
        }
    }
}

extension ActiveOccurrenceTestCase {
    func checkPreserved(
        _ occurrence: Occurrence, schedule: AlarmSchedule, change: Change = .defaults,
        alerting: Bool, registeredWith: SharedAlarmSettings? = nil,
        file: StaticString = #filePath, line: UInt = #line
    ) async throws {
        let id = occurrence.id
        let reference = try XCTUnwrap(references.reference(alarmKitID: id))
        let start = manager.calls.count
        try await changeSettings(occurrence, change)
        let writes = manager.calls.dropFirst(start)
        XCTAssertFalse(writes.contains(.stop(id)) || writes.contains(.cancel(id)) || writes.contains(.schedule(id)),
                       "Settings replaced the active registration", file: file, line: line)
        if occurrence.alarm.activeOverride == nil { XCTAssertTrue(writes.isEmpty, file: file, line: line) }
        XCTAssertEqual(manager.alerting.contains(id), alerting, "Ring state changed", file: file, line: line)
        XCTAssertEqual(references.reference(alarmKitID: id), reference, file: file, line: line)
        assertRegistration(occurrence, schedule: schedule, settings: registeredWith ?? initialSettings,
                           tone: initialSettings.ringtoneID, file: file, line: line)
    }

    func checkSnoozeBeforeReload(_ kind: AlarmKind, napDefaults: Bool = false) async throws {
        let occurrence = try await prepare(kind, napDefaults: napDefaults)
        try await ring(occurrence, observed: false)
        let date = try await snooze(occurrence, observed: false)
        XCTAssertEqual(occurrence.store.alarms.first?.snoozeCount, 0)
        XCTAssertEqual(persistence.loadUserAlarms().first?.snoozeCount, 1)
        try await checkPreserved(occurrence, schedule: .fixed(date), alerting: false)
        await occurrence.store.handleAppOpened()
        XCTAssertEqual(occurrence.store.alarms.first?.snoozeCount, 1)
        try await finish(occurrence)
    }

    func checkSettingsAfterRearm(_ occurrence: Occurrence, toggle: Bool) async throws {
        try await rearm(occurrence, toggle: toggle)
        let id = occurrence.id
        if toggle {
            let calls = manager.calls
            try await changeSettings(occurrence)
            XCTAssertEqual(manager.calls, calls)
            assertOutcome(occurrence.kind.outcome, occurrence.store, id)
            return
        }
        let rearmed = try XCTUnwrap(occurrence.store.alarms.first)
        let start = manager.calls.count
        try await changeSettings(occurrence)
        XCTAssertEqual(Array(manager.calls.dropFirst(start)), [.stop(id), .cancel(id), .schedule(id)])
        assertRegistration(occurrence, schedule: .runtimeSchedule(for: rearmed), settings: effectiveDefaults(occurrence))
    }
}
