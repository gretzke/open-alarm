import Combine
import Foundation
import os

// MARK: - DisarmPresentation

struct DisarmPresentation: Identifiable {
    let id: UUID  // alarm ID
    let alarm: AlarmDefinition
    let tasks: [AlarmTask]
    let resolvedSettings: SharedAlarmSettings
    let alertStartedAt: Date
    let ringtone: Ringtone
}

struct AlarmListPresentation: Identifiable {
    let alarm: UserAlarm
    let isInteractive: Bool

    var id: UUID { alarm.id }
}

private extension AlarmEvent {
    var diagnosticReason: String {
        switch self {
        case .enabled: "enabled"
        case .disabled: "disabled"
        case .deleted: "user-delete"
        case .updated: "updated"
        case .disarmRequested: "disarm-requested"
        case .challengeCompleted: "challenge-completed"
        case .wakeCheckConfirmed: "wake-check-ended"
        case .overrideActivated: "override-activated"
        case .overrideRestored: "override-restored"
        }
    }
}

// MARK: - AlarmStore

@MainActor
final class AlarmStore: ObservableObject {
    private static let logger = Logger(subsystem: "com.openalarm", category: "AlarmStore")

    // MARK: - Published Properties

    @Published internal var alarms: [UserAlarm] = []
    @Published var defaultSharedSettings: SharedAlarmSettings
    @Published var napDefaultSharedSettings: SharedAlarmSettings?  // nil = use global defaults
    @Published var defaultNapDurationMinutes: Int
    @Published var testingModeEnabled: Bool
    @Published var testingSectionUnlocked: Bool
    @Published var pinAlarmVolumeEnabled: Bool
    @Published var liveActivitiesEnabled: Bool
    @Published var liveActivitiesSystemEnabled: Bool
    @Published var permissionStatus: AlarmPermissionStatus
    @Published var notificationPermissionStatus: NotificationPermissionStatus = .notDetermined
    @Published private(set) var pendingOffStates: [UUID: WidgetSnapshot.Row.State] = [:]
    @Published var remoteStates: [UUID: ScheduledAlarm.State] = [:]
    @Published private(set) var restoredAlarmSettingsFromICloud: Bool

    @Published var disarmPresentation: DisarmPresentation?
    @Published var wakeUpCheckConfirmationPresentation: WakeUpCheckConfirmationPresentation?
    private(set) var wakeCheckSessions: [UUID: WakeCheckSession] = [:] {
        didSet {
            if let id = wakeUpCheckConfirmationPresentation?.id, wakeCheckSessions[id] == nil {
                wakeUpCheckConfirmationPresentation = nil
            }
        }
    }

    /// In-memory scheduling phases, rebuilt on launch from AlarmKit state.
    private(set) var runtimePhases: [UUID: AlarmSchedulingPhase] = [:]

    // MARK: - Computed Properties

    var activeNap: UserAlarm? {
        alarms.first { $0.isNap }
    }

    func runningNap(now: Date) -> UserAlarm? {
        guard let nap = activeNap, nap.remainingSeconds(referenceDate: now) > 0 || nap.isPaused else { return nil }
        return nap
    }

    func isNapInUse(now: Date) -> Bool {
        runningNap(now: now) != nil || activeNap.map { wakeCheckSessions[$0.id] != nil } == true
    }

    func isWakeFlowActive(now: Date) -> Bool {
        if disarmPresentation != nil || wakeUpCheckConfirmationPresentation != nil { return true }
        guard let registrations = try? alarmManager.alarms else { return true }
        // A backstop can keep ringing after its slot is cleared if cancellation fails.
        if registrations.contains(where: { $0.state == .alerting }) { return true }

        func belongsToAlarm(_ id: UUID) -> Bool {
            if resolveParentAlarm(for: id) != nil { return true }
            guard let parent = BackstopSlotStore.parentID(forBackstop: id, defaults: defaults) else { return false }
            return alarms.contains { $0.id == parent }
        }
        if remoteStates.contains(where: { $0.value == .alerting && belongsToAlarm($0.key) }) { return true }
        for alarm in alarms {
            switch runtimePhases[alarm.id] {
            case .alerting, .awaitingDisarmChallenge: return true
            default: continue
            }
        }
        return !persistence.loadPendingDisarmAlarmIDs().isEmpty
            || wakeCheckSessions.values.contains { $0.checkAt <= now && now < $0.deadlineAt }
    }

    var regularAlarms: [UserAlarm] {
        regularAlarmPresentations.map(\.alarm)
    }

    var regularAlarmPresentations: [AlarmListPresentation] {
        alarms.compactMap { alarm in
            guard case .regular = alarm.type else {
                return nil
            }

            switch AlarmListDisplayPolicy.presentation(
                for: alarm,
                hasActiveWakeCheckSession: wakeCheckSessions[alarm.id] != nil
            ) {
            case .hide:
                return nil
            case .show(let displayAlarm, let isInteractive):
                return AlarmListPresentation(alarm: displayAlarm, isInteractive: isInteractive)
            }
        }
    }

    var useGlobalDefaultsForNap: Bool {
        napDefaultSharedSettings == nil
    }

    /// Returns the effective defaults for nap alarms (nap-specific or global)
    var resolvedNapDefaults: SharedAlarmSettings {
        napDefaultSharedSettings ?? defaultSharedSettings
    }

    var areNapLiveActivitiesEnabled: Bool {
        liveActivitiesSystemEnabled && liveActivitiesEnabled
    }

    var pendingDisarmAlarmIDsForDiagnostics: Set<UUID> {
        persistence.loadPendingDisarmAlarmIDs()
    }

    var storedAlarmDiagnostics: [String] {
        alarms.map { alarm in
            let days = alarm.sortedRepeatDays.map { String($0.rawValue) }.joined(separator: ",")
            let recurrence = alarm.isRepeating ? "repeating days=\(days)" : "one-time"
            return "id=\(alarm.id.uuidString) createdAt=\(alarm.createdAt.ISO8601Format()) enabled=\(alarm.isEnabled)"
                + " recurrence=\(recurrence) time=\(alarm.trigger.diagnosticTime) deleteAfterUse=\(alarm.deleteAfterUse)"
        }
    }

    private var isInteractivelyVisible: Bool { environment.isInteractivelyVisible() }

    // MARK: - Dependencies

    private let defaults: UserDefaults
    private let environment: AlarmStoreEnvironment
    private let alarmManager: any AlarmManagerScheduling
    private let permissionService: any AlarmPermissionServicing
    private let notificationPermissionService: any NotificationPermissionServicing
    private let persistence: AlarmPersistence
    private let settingsBackupCoordinator: AlarmSettingsBackupCoordinator?
    private let alertReferenceStore: AlertReferenceStore
    private let wakeCheckNotificationService: any WakeUpCheckNotificationServicing
    private var alarmUpdatesTask: Task<Void, Never>?
    private(set) var settingsRescheduleTask: Task<Void, Never>?
    private var lastSettingsLog: [UUID: (outcome: (String, String), instant: ContinuousClock.Instant)] = [:]
    private var wakeCheckConfirmationObserver: Any?
    private var disarmChallengeObserver: Any?
    private var protectedDataAvailableObserver: Any?
    private var iCloudSettingsObserver: Any?
    private var isProcessingPendingDisarms = false
    private var loggedBlockedDisarm = false
    private var loggedBlockedConfirmation = false
    private var loggedBlockedDueCheck = false
    /// Pending delayed wake-check-UI presentation; replaced (not stacked) when
    /// processPendingWakeCheckConfirmations reschedules itself.
    private var pendingWakeCheckUITask: Task<Void, Never>?
    private var pendingOffCleanup: Task<Void, Never>?
    private var offCleanupDeadlines: [UUID: Date] = [:]

    // MARK: - Init

    init(
        alarmManager: any AlarmManagerScheduling,
        permissionService: any AlarmPermissionServicing,
        notificationPermissionService: any NotificationPermissionServicing,
        environment: AlarmStoreEnvironment,
        userDefaults: UserDefaults? = nil,
        iCloudKeyValueStore: (any UbiquitousKeyValueStoring)? = nil,
        wakeCheckNotificationService: any WakeUpCheckNotificationServicing
    ) {
        let resolvedDefaults = userDefaults ?? OpenAlarmSharedDefaults.userDefaults
        if userDefaults == nil {
            AlarmPersistence.migrateStandardStoreIfNeeded()
        }
        BackstopSlotStore.migrateLegacySlotIfNeeded(defaults: resolvedDefaults)
        self.defaults = resolvedDefaults
        self.environment = environment
        self.alarmManager = alarmManager
        self.permissionService = permissionService
        self.notificationPermissionService = notificationPermissionService
        self.persistence = AlarmPersistence(defaults: resolvedDefaults)
        let resolvedICloudKeyValueStore: (any UbiquitousKeyValueStoring)? = {
            if let iCloudKeyValueStore {
                return iCloudKeyValueStore
            }
            return userDefaults == nil ? NSUbiquitousKeyValueStore.default : nil
        }()
        if let resolvedICloudKeyValueStore {
            self.settingsBackupCoordinator = AlarmSettingsBackupCoordinator(
                persistence: self.persistence,
                cloudStore: ICloudAlarmSettingsStore(keyValueStore: resolvedICloudKeyValueStore)
            )
        } else {
            self.settingsBackupCoordinator = nil
        }
        self.alertReferenceStore = AlertReferenceStore(defaults: resolvedDefaults)
        self.wakeCheckNotificationService = wakeCheckNotificationService
        self.restoredAlarmSettingsFromICloud = false
        self.defaultSharedSettings = persistence.loadDefaultSharedSettings()
        self.napDefaultSharedSettings = persistence.loadNapDefaultSharedSettings()
        self.defaultNapDurationMinutes = persistence.loadDefaultNapDurationMinutes()
        self.testingModeEnabled = persistence.loadTestingModeEnabled()
        self.testingSectionUnlocked = persistence.loadTestingSectionUnlocked()
        self.pinAlarmVolumeEnabled = persistence.loadPinAlarmVolumeEnabled()
        self.liveActivitiesEnabled = persistence.loadLiveActivitiesEnabled()
        self.liveActivitiesSystemEnabled = environment.liveActivitiesEnabled()
        self.permissionStatus = self.permissionService.currentStatus()

        observeICloudSettingsIfNeeded()
        self.restoredAlarmSettingsFromICloud = self.settingsBackupCoordinator?.bootstrap() ?? false
        stopObservingICloudSettingsIfResolved()

        if restoredAlarmSettingsFromICloud {
            self.defaultSharedSettings = persistence.loadDefaultSharedSettings()
            self.napDefaultSharedSettings = persistence.loadNapDefaultSharedSettings()
            self.defaultNapDurationMinutes = persistence.loadDefaultNapDurationMinutes()
            self.pinAlarmVolumeEnabled = persistence.loadPinAlarmVolumeEnabled()
        }

        if !liveActivitiesSystemEnabled && liveActivitiesEnabled {
            self.liveActivitiesEnabled = false
            persistence.saveLiveActivitiesEnabled(false)
        }

        self.wakeCheckNotificationService.ensureCategoryRegistered()

        load()
        loadWakeCheckSessionsFromPersistence()
        // Completion clears the pending ID before saving the final state.
        // On launch only pending challenges can still be presented.
        let pending = persistence.loadPendingDisarmAlarmIDs()
        let parents = Set(pending.compactMap { resolveParentAlarm(for: $0)?.alarm.id })
        var repaired = false
        for index in alarms.indices where alarms[index].lifecycleState == .awaitingDisarmChallenge {
            let id = alarms[index].id
            guard !parents.contains(id) else { continue }
            alarms[index].lifecycleState = wakeCheckSessions[id] == nil ? .scheduled : .awaitingWakeCheck
            repaired = true
        }
        if repaired { saveAlarms() }
        let registrations = rebuildRuntimePhases(repairBridges: true)
        refreshPendingOffStates(registrations: registrations, finish: false)
        observeAlarmUpdates()

        AlarmIntentLifecycle.repairAfterStop = { [weak self] id, defaults in
            guard let self, self.defaults === defaults else { return false }
            self.load()
            self.wakeCheckSessions = self.persistence.loadWakeCheckSessions()
            self.defaultSharedSettings = self.persistence.loadDefaultSharedSettings()
            await self.reconcileLateWrite(alarmID: id, reason: "stop-rearm")
            return true
        }

        wakeCheckConfirmationObserver = NotificationCenter.default.addObserver(
            forName: .wakeUpCheckConfirmationRequested,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.processPendingWakeCheckConfirmations()
            }
        }

        disarmChallengeObserver = NotificationCenter.default.addObserver(
            forName: .disarmChallengeRequested,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.load()
                await self?.processPendingDisarmChallenges()
            }
        }

        if let notificationName = environment.protectedDataAvailableNotification {
            protectedDataAvailableObserver = NotificationCenter.default.addObserver(
                forName: notificationName,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    await self?.handleAppOpened()
                }
            }
        }
    }

    isolated deinit {
        alarmUpdatesTask?.cancel()
        pendingOffCleanup?.cancel()
        pendingWakeCheckUITask?.cancel()
        if let observer = protectedDataAvailableObserver {
            NotificationCenter.default.removeObserver(observer)
        }
        if let observer = disarmChallengeObserver {
            NotificationCenter.default.removeObserver(observer)
        }
        if let observer = wakeCheckConfirmationObserver {
            NotificationCenter.default.removeObserver(observer)
        }
        if let observer = iCloudSettingsObserver {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    // MARK: - Load

    private var lastLoadedAlarms: [UserAlarm] = []

    private func load(_ stored: [UserAlarm]? = nil) {
        alarms = sortAlarms(stored ?? persistence.loadUserAlarms())
        lastLoadedAlarms = alarms
    }

    private func syncNapLiveActivity() {
        guard areNapLiveActivitiesEnabled else {
            environment.stopNapActivity()
            return
        }

        environment.syncNapActivity(activeNap)
    }

    // MARK: - App Lifecycle

    func handleAppOpened() async {
        if let runtimeAlarms = try? alarmManager.alarms {
            restoreLegacySnoozeMarks(runtimeAlarms)
            let registrations = runtimeAlarms
                .map { "\($0.id.uuidString):\(String(describing: $0.state))" }
                .joined(separator: ",")
            IntentDiagnostics.log("AppOpened runtime ids=[\(registrations)]", defaults: defaults)
        } else {
            IntentDiagnostics.log("AppOpened runtime read failed", defaults: defaults)
        }
        permissionStatus = permissionService.currentStatus()
        refreshLiveActivityAuthorizationStatus()
        load()
        let registrationsKnown = await refreshRemoteState()
        loadWakeCheckSessionsFromPersistence()
        await recoverFinishedWakeChecks()
        await repairWeeklyRegistrations()
        rebuildRuntimePhases(repairBridges: true)
        sweepStaleBackstops(registrationsKnown: registrationsKnown)
        processPendingWakeCheckConfirmations()
        showWakeCheckConfirmationIfNeeded()
        await processPendingDisarmChallenges()
        syncNapLiveActivity()
    }

    private func repairWeeklyRegistrations() async {
        guard permissionStatus == .authorized else { return }
        for id in alarms.map(\.id) {
            // A preceding write can suspend while Stop, Snooze or an edit changes the next alarm.
            load()
            guard let index = alarms.firstIndex(where: { $0.id == id }) else { continue }
            let alarm = alarms[index]
            guard !alarm.isFullyDisabled, alarm.isRepeating, !alarm.isNap, !alarm.isTryOut, !alarm.isPaused,
                  persistence.loadWakeCheckSessions()[id] == nil,
                  alertReferenceStore.reference(alarmKitID: id)?.isPendingSnooze(at: .now) != true,
                  let entries = try? alarmManager.alarms else { continue }
            if let override = alarm.activeOverride {
                if entries.contains(where: { $0.id == id && $0.state == .scheduled && $0.schedule?.isRecurring == true }),
                   entries.contains(where: {
                       guard override.bridgeAlarmIDs.contains($0.id), $0.state == .scheduled,
                             case .fixed(let date) = $0.schedule else { return false }
                       return date > environment.now()
                   }), !isRunning(alarm, registrations: entries) {
                    cancelRegistration(id: id, reason: "open-override")
                }
                continue
            }
            let missing = !entries.contains { $0.id == id }
            if persistence.loadPendingDisarmAlarmIDs().contains(id) {
                guard missing else { continue }
                await AlarmIntentLifecycle.restoreRegularRing(
                    parentID: id, intentID: id, persistence: persistence, alarmManager: alarmManager, defaults: defaults
                )
                load()
            } else if (missing || alarm.changedWhileRunning) && !isRunning(alarm, registrations: entries) {
                alarms[index].changedWhileRunning = false
                alarms[index].snoozeCount = 0
                saveAlarms()
                await scheduleAlarm(alarms[index], reason: "open-repair")
            }
        }
    }

    // Allow time for AlarmKit to deliver the backup before ending an expired check.
    private func recoverFinishedWakeChecks() async {
        for (id, session) in wakeCheckSessions {
            guard Date.now.timeIntervalSince(session.deadlineAt) > SchedulingConstants.dueBridgeGraceSeconds,
                  wakeCheckSessions[id] == session, persistence.loadWakeCheckSessions()[id] == session,
                  let alarm = alarms.first(where: { $0.id == id }),
                  !isRunning(alarm, ignoringSession: true) else { continue }
            runtimePhases[id] = .awaitingWakeCheck
            await confirmWakeUpCheck(for: id)
        }
    }

    func handleOpenURL(_ url: URL) async {
        guard url.scheme == "openalarm" else {
            return
        }

        guard url.host == "nap", url.path == "/extend",
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let minutesValue = components.queryItems?.first(where: { $0.name == "minutes" })?.value else {
            return
        }

        let allowedMinutes = (
            SchedulingConstants.minNapExtensionDeepLinkMinutes
                ... SchedulingConstants.maxNapExtensionDeepLinkMinutes
        )
        guard let minutes = Int(minutesValue), allowedMinutes.contains(minutes) else {
            Self.logger.warning("Ignoring nap extension URL with invalid minutes value: \(minutesValue, privacy: .public)")
            return
        }

        guard let napIDValue = components.queryItems?
            .first(where: { $0.name == "id" })?.value,
              let napID = UUID(uuidString: napIDValue) else {
            Self.logger.warning("Ignoring nap extension URL without a valid nap ID")
            return
        }

        await extendNap(byMinutes: minutes, matchingID: napID)
    }

    private func refreshRemoteState() async -> Bool {
        do {
            let remote = try alarmManager.alarms
            await applyRemoteAlarms(remote)
            return true
        } catch {
            remoteStates = [:]
            return false
        }
    }

    // MARK: - Create Alarm (unified code path)

    func createAlarm(from draft: AlarmDraft) async throws {
        if permissionStatus != .authorized {
            let status = await requestPermissionIfNeeded()
            guard status == .authorized else {
                throw AlarmStoreError.permissionDenied
            }
        }

        let alarm = draft.toUserAlarm(
            defaultSharedSettings: defaultSharedSettings
        )

        try insertAlarm(alarm)
        if !alarm.isTryOut {
            backUpAlarmSettingsAfterLocalChange()
        }

        await process(event: .enabled, for: alarm.id, reason: "created")
    }

    // MARK: - Update Alarm

    func isRunning(
        _ alarm: UserAlarm, ignoringSession: Bool = false, keepBridge: (UUID) -> Void = { _ in }
    ) -> Bool {
        let snapshot = (try? alarmManager.alarms) ?? (try? alarmManager.alarms)
        return isRunning(alarm, registrations: snapshot, ignoringSession: ignoringSession, keepBridge: keepBridge)
    }

    private func isRunning(
        _ alarm: UserAlarm, registrations snapshot: [ScheduledAlarm]?, ignoringSession: Bool = false,
        keepBridge: (UUID) -> Void = { _ in }
    ) -> Bool {
        // Recover a finished check only after a successful read.
        if ignoringSession && snapshot == nil { return true }
        let state = runningState(alarm, registrations: snapshot, ignoringSession: ignoringSession)
        state.retainedBridges.forEach(keepBridge)
        return !state.reasons.isEmpty || disarmPresentation?.id == alarm.id
    }

    private func runningState(
        _ alarm: UserAlarm, registrations snapshot: [ScheduledAlarm]?, ignoringSession: Bool = false,
        includeAuxiliary: Bool = false
    ) -> AlarmRunningState {
        restoreLegacySnoozeMarks(snapshot)
        let now = environment.now()
        var references: [UUID: AlertReference] = [:]
        for id in [alarm.id] + (alarm.activeOverride?.bridgeAlarmIDs ?? []) {
            references[id] = alertReferenceStore.reference(alarmKitID: id)
            if snapshot?.contains(where: { $0.id == id && $0.state == .alerting }) == true {
                AlarmIntentLifecycle.recordRing(
                    id, for: alarm, alarmManager: alarmManager, defaults: defaults, registrations: snapshot, now: now
                )
            }
        }
        let pending = persistence.loadPendingDisarmAlarmIDs()
        let auxiliary = includeAuxiliary ? [
            BackstopSlotStore.backstopID(forParent: alarm.id, defaults: defaults),
            wakeCheckSessions[alarm.id]?.separateBackupID
        ].compactMap { $0 } : []
        return AlarmRunningState(
            alarm: alarm, registrations: snapshot, references: references,
            pendingParents: Set(pending.compactMap { resolveParentAlarm(for: $0)?.alarm.id }),
            session: ignoringSession ? nil : wakeCheckSessions[alarm.id], now: now,
            awaitingMigration: needsSnoozeMigration, additionalIDs: auxiliary, pendingIDs: pending
        )
    }

    private func refreshPendingOffStates(registrations: [ScheduledAlarm]?, finish: Bool) {
        var rows: [UUID: WidgetSnapshot.Row.State] = [:]
        var deadlines: [UUID: Date] = [:]
        for index in alarms.indices where alarms[index].isFullyDisabled {
            let alarm = alarms[index]
            let state = runningState(alarm, registrations: registrations, includeAuxiliary: true)
            rows[alarm.id] = state.rowState(settings: resolvedSettingsForAlarm(alarm))
            guard finish, let registrations, alarm.type == .regular else { continue }
            if state.reasons.isEmpty {
                finishOff(at: index, registrations: registrations)
            } else {
                removeLaterRings(at: index, state: state, registrations: registrations)
            }
            // AlarmKit can report the weekly request as scheduled again well
            // before the intent grace ends, with no further update that day.
            if registrations.contains(where: {
                $0.id == alarm.id && $0.state == .scheduled && $0.schedule?.isRecurring == true
            }), let deadline = intentGraceEnd(for: alarm, now: environment.now()) {
                deadlines[alarm.id] = deadline
            }
        }
        if pendingOffStates != rows { pendingOffStates = rows }
        if finish, let registrations {
            for alarm in alarms where hasResumedBridge(alarm) {
                guard let deadline = intentGraceEnd(for: alarm, now: environment.now()),
                      registrations.contains(where: { $0.id == alarm.id && $0.schedule?.isRecurring == true }) else { continue }
                deadlines[alarm.id] = deadline
            }
            offCleanupDeadlines = deadlines
            scheduleOffCleanup()
        }
    }

    private func intentGraceEnd(for alarm: UserAlarm, now: Date) -> Date? {
        // A resumed parent can still carry the canceled check backup's date.
        // Only bridge intents need the retained mapping.
        let ids = (hasResumedBridge(alarm) ? [] : [alarm.id]) + (alarm.activeOverride?.bridgeAlarmIDs ?? [])
        return ids.compactMap { id -> Date? in
            guard let ref = alertReferenceStore.reference(alarmKitID: id), ref.isRecentlyDue(at: now) else { return nil }
            return ref.expectedFireDate.addingTimeInterval(SchedulingConstants.dueBridgeGraceSeconds)
        }.max()
    }

    private func hasResumedBridge(_ alarm: UserAlarm) -> Bool {
        !alarm.isFullyDisabled && alarm.changedWhileRunning && alarm.activeOverride?.kind == .modifyNext
            && alarm.nextTriggerOverrideDate == nil
    }

    private func retireResumedBridges(registrations: [ScheduledAlarm]) {
        let now = environment.now()
        for (id, deadline) in offCleanupDeadlines where deadline <= now {
            guard let index = alarms.firstIndex(where: { $0.id == id }) else { continue }
            let alarm = alarms[index]
            // On already registered the weekly ring. Retire only the intent
            // mapping, and only if a delayed Stop or Snooze did not claim it.
            guard hasResumedBridge(alarm), let override = alarm.activeOverride,
                  intentGraceEnd(for: alarm, now: now) == nil,
                  !registrations.contains(where: { override.bridgeAlarmIDs.contains($0.id) }),
                  registrations.contains(where: {
                      $0.id == id && $0.state == .scheduled && $0.schedule == .runtimeSchedule(for: alarm)
                  }), !isRunning(alarm, registrations: registrations) else { continue }
            retireOverride(at: index)
            runtimePhases[id] = .scheduled(alarmKitIDs: [id])
        }
    }

    private func cancelOffCleanup(for id: UUID) {
        if offCleanupDeadlines.removeValue(forKey: id) != nil { scheduleOffCleanup() }
    }

    private func scheduleOffCleanup(retry: Bool = false) {
        pendingOffCleanup?.cancel()
        guard let deadline = offCleanupDeadlines.values.min() else { return }
        let delay = max(retry ? 0.5 : 0, deadline.timeIntervalSince(environment.now()))
        pendingOffCleanup = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            guard !Task.isCancelled, let self else { return }
            self.pendingOffCleanup = nil
            guard let stored = self.persistence.loadUserAlarmsIfReadable(),
                  stored.contains(where: {
                      self.offCleanupDeadlines[$0.id] != nil && ($0.isFullyDisabled || self.hasResumedBridge($0))
                  }) else { return }
            // The sleep clock can reach the deadline before the wall clock.
            guard self.environment.now() >= deadline, let registrations = try? self.alarmManager.alarms else {
                if !retry { self.scheduleOffCleanup(retry: true) }
                return
            }
            self.load(stored)
            self.wakeCheckSessions = self.persistence.loadWakeCheckSessions()
            self.retireResumedBridges(registrations: registrations)
            self.refreshPendingOffStates(registrations: registrations, finish: true)
        }
    }

    private func updatePendingOffState(for alarm: UserAlarm) {
        let state = runningState(alarm, registrations: try? alarmManager.alarms, includeAuxiliary: true)
        pendingOffStates[alarm.id] = state.rowState(settings: resolvedSettingsForAlarm(alarm))
    }

    private func cancelReplacedBridges(_ ids: Set<UUID>) {
        // Stop has already removed a pending bridge. Keep its reference for the challenge.
        for id in ids.subtracting(persistence.loadPendingDisarmAlarmIDs()) {
            try? alarmManager.stop(id: id)
            try? alarmManager.cancelAndRefreshWidget(id: id)
        }
    }

    func updateAlarm(_ alarm: UserAlarm, with draft: AlarmDraft, clearNextOverride: Bool = false) async throws {
        if permissionStatus != .authorized {
            let status = await requestPermissionIfNeeded()
            guard status == .authorized else {
                throw AlarmStoreError.permissionDenied
            }
        }

        load()
        guard let index = alarms.firstIndex(where: { $0.id == alarm.id }) else { return }
        let current = alarms[index]
        // An editor opened before the check can still convert the armed time to weekly.
        if current.hasArmedEdit, !draft.repeatDays.isEmpty,
           let session = wakeCheckSessions[alarm.id], session.separateBackupID != nil {
            endWakeCheckSession(for: alarm.id, session: session, reason: "convert-armed-edit")
            runtimePhases[alarm.id] = .scheduled(alarmKitIDs: [alarm.id])
        }
        var retained = [UUID]()
        let running = isRunning(current) { retained.append($0) }
        let bridgeIDsToCancel = Set(alarm.activeOverride?.bridgeAlarmIDs ?? [])
            .union(alarms[index].activeOverride?.bridgeAlarmIDs ?? [])

        var updated = draft.toUserAlarm(
            id: alarm.id,
            existingCreatedAt: alarm.createdAt,
            defaultSharedSettings: defaultSharedSettings
        )

        let replacingArmedEdit = current.hasArmedEdit
        if running {
            if replacingArmedEdit && !updated.isRepeating {
                updated.armedEditDate = updated.nextOneTimeDate(after: .now)
            }
            updated.lifecycleState = current.lifecycleState
            updated.snoozeCount = current.snoozeCount
            updated.changedWhileRunning = true
            // Retain the bridge mapping until Stop and Snooze have finished.
            if !retained.isEmpty {
                updated.activeOverride = current.activeOverride
                updated.activeOverride?.bridgeAlarmIDs = retained
            }
        }
        cancelReplacedBridges(bridgeIDsToCancel.subtracting(retained))
        alarms[index] = updated
        pendingOffStates[alarm.id] = nil
        if await leaveOutTodayIfNeeded(at: index) { return }
        alarms = sortAlarms(alarms)
        saveAlarms()
        backUpAlarmSettingsAfterLocalChange()

        if !running {
            await process(event: .updated, for: alarm.id)
        } else if replacingArmedEdit {
            cancelRegistration(id: alarm.id, reason: "replace-armed-edit")
            await scheduleAlarm(updated, reason: "replace-armed-edit")
        }
    }

    // MARK: - Update Next Alarm Occurrence

    func updateNextAlarmOccurrence(_ alarm: UserAlarm, with draft: AlarmDraft) async throws {
        if permissionStatus != .authorized {
            let status = await requestPermissionIfNeeded()
            guard status == .authorized else {
                throw AlarmStoreError.permissionDenied
            }
        }

        load()
        guard let index = alarms.firstIndex(where: { $0.id == alarm.id }) else { return }
        let time = Calendar.autoupdatingCurrent.dateComponents([.hour, .minute], from: draft.time)
        await activateOverride(at: index, modifiedTime: (time.hour ?? alarm.hour, time.minute ?? alarm.minute))
    }

    private func leaveOutTodayIfNeeded(at index: Int, now: Date = .now) async -> Bool {
        let alarm = alarms[index]
        let calendar = Calendar.autoupdatingCurrent
        guard alarm.isRepeating, !alarm.isNap,
              let last = LastRingStore.date(for: alarm.id, defaults: defaults),
              calendar.isDate(last, inSameDayAs: now),
              let next = BridgeDateCalculator.nextOccurrences(
                count: 1, hour: alarm.hour, minute: alarm.minute, repeatDays: alarm.repeatDays,
                after: now, calendar: calendar
              ).first, calendar.isDate(next, inSameDayAs: now) else { return false }
        await activateOverride(at: index, modifiedTime: nil, leaveOutToday: next)
        return true
    }

    private func activateOverride(
        at index: Int, modifiedTime: (hour: Int, minute: Int)?, leaveOutToday: Date? = nil,
        widgetSkip: Date? = nil, now: () -> Date = { .now }
    ) async {
        let alarm = alarms[index]
        guard alarm.isRepeating else { return }
        let kind: OverrideKind = modifiedTime == nil ? .skipNext : .modifyNext
        var retained = [UUID]()
        let running = widgetSkip == nil && isRunning(alarm) { retained.append($0) }
        var start = now()
        if let leaveOutToday {
            // A delayed Snooze still addresses the early bridge when Rule 2
            // replaces the rest of the window.
            retained = protectedBridges(for: alarm, retaining: retained)
            // The bridge search advances by one second. Keep the chosen occurrence even at the minute boundary.
            start = leaveOutToday.addingTimeInterval(-2)
        } else if alarm.isEnabled, let override = alarm.activeOverride, override.kind == .skipNext {
            start = max(start, override.restoreAnchorDate)
        }
        let result = BridgeDateCalculator.bridgeDates(
            hour: alarm.hour, minute: alarm.minute,
            repeatDays: alarm.repeatDays,
            overrideKind: kind,
            modifiedTime: modifiedTime,
            referenceDate: start
        )
        if let widgetSkip {
            guard !running, AlarmWidgetEvidence.sameOccurrence(result.restoreAnchorDate, widgetSkip),
                  min(result.restoreAnchorDate, widgetSkip).timeIntervalSince(now()) > AlarmWidgetEvidence.ringLead else { return }
        }

        cancelReplacedBridges(Set(alarm.activeOverride?.bridgeAlarmIDs ?? []).subtracting(retained))

        let bridgeIDs = (0..<SchedulingConstants.bridgeWindowSize).map { _ in UUID() }

        pendingOffStates[alarm.id] = nil
        alarms[index].activeOverride = OverrideState(
            kind: kind,
            bridgeAlarmIDs: retained + bridgeIDs,
            restoreAnchorDate: result.restoreAnchorDate
        )
        alarms[index].nextTriggerOverrideDate = kind == .modifyNext ? result.bridgeDates[0] : nil
        alarms[index].isEnabled = leaveOutToday != nil || kind == .modifyNext
        if !running { alarms[index].snoozeCount = 0 }
        alarms[index].changedWhileRunning = false
        alarms[index].updatedAt = .now
        alarms = sortAlarms(alarms)
        saveAlarms()
        backUpAlarmSettingsAfterLocalChange()

        if !running && retained.isEmpty {
            await process(event: .overrideActivated(bridgeAlarmIDs: Set(bridgeIDs)), for: alarm.id)
        }
        // Widget actions recheck ownership and retry after scheduling the bridges.
        if widgetSkip == nil {
            removeScheduledWeeklyParent(alarm, registrations: try? alarmManager.alarms, running: running)
        }
        await scheduleBridges(bridgeIDs, dates: result.bridgeDates, parentID: alarm.id)
    }

    private func removeScheduledWeeklyParent(
        _ alarm: UserAlarm, registrations: [ScheduledAlarm]?, running: Bool
    ) {
        guard let parent = registrations?.first(where: { $0.id == alarm.id }),
              parent.state == .scheduled, parent.schedule?.isRecurring == true,
              !AlarmRunningState.isFiring(
                parent, reference: alertReferenceStore.reference(alarmKitID: parent.id),
                pending: persistence.loadPendingDisarmAlarmIDs(), now: environment.now()
              ) else { return }
        // Stop can leave next week's registration while tasks are open.
        if running {
            _ = cancelAuxiliaryRegistration(id: alarm.id)
        } else {
            cancelRegistration(id: alarm.id, reason: "override-retry")
        }
    }

    func removeNextOccurrenceOverride(_ alarm: UserAlarm) async throws {
        if permissionStatus != .authorized {
            let status = await requestPermissionIfNeeded()
            guard status == .authorized else {
                throw AlarmStoreError.permissionDenied
            }
        }

        load()
        guard let index = alarms.firstIndex(where: { $0.id == alarm.id }) else { return }
        guard !alarms[index].isFullyDisabled, alarms[index].activeOverride?.kind == .modifyNext else { return }

        await clearOverrideAndRestore(alarmIndex: index)
        backUpAlarmSettingsAfterLocalChange()
    }

    // MARK: - Delete Alarm

    func deleteAlarm(_ alarm: UserAlarm, reason: String = "user-delete") {
        cancelOffCleanup(for: alarm.id)
        pendingOffStates[alarm.id] = nil
        let shouldStopNapActivity = alarm.isNap

        // Clean up pending disarm state if active
        var pendingDisarm = persistence.loadPendingDisarmAlarmIDs()
        if pendingDisarm.remove(alarm.id) != nil {
            persistence.savePendingDisarmAlarmIDs(pendingDisarm)
        }
        if disarmPresentation?.id == alarm.id {
            disarmPresentation = nil
        }

        if let backstopID = BackstopSlotStore.clear(forParent: alarm.id, defaults: defaults) {
            try? alarmManager.stop(id: backstopID)
            try? alarmManager.cancelAndRefreshWidget(id: backstopID)
        }
        LastRingStore.clear(for: alarm.id, defaults: defaults)
        LastRingtoneStore.clear(forAlarm: alarm.id, defaults: defaults)

        // Clean up wake-check session if active
        if let session = wakeCheckSessions[alarm.id] {
            if let backup = session.separateBackupID { cancelSeparateBackup(backup, for: alarm.id) }
            wakeCheckNotificationService.cancelNotification(id: session.notificationID)
            wakeCheckSessions.removeValue(forKey: alarm.id)
            persistence.saveWakeCheckSessions(wakeCheckSessions)
        }

        if wakeUpCheckConfirmationPresentation?.id == alarm.id {
            wakeUpCheckConfirmationPresentation = nil
        }

        // A swipe may have captured the row before a settings change replaced its bridges.
        load()
        let currentBridges = alarms.first { $0.id == alarm.id }?.activeOverride?.bridgeAlarmIDs ?? []
        let currentPhase = runtimePhases[alarm.id] ?? .idle
        let settings = resolvedSettingsForAlarm(alarm)
        let result = AlarmStateMachine.transition(
            current: currentPhase,
            event: .deleted,
            alarm: alarm,
            resolvedSettings: settings
        )
        runtimePhases[alarm.id] = result.phase

        // Execute effects synchronously (delete only produces cancel + delete effects)
        var deletedAlarm = false
        for effect in result.effects {
            switch effect {
            case .cancelAlarmKit(let ids):
                for id in ids.union(currentBridges) {
                    try? alarmManager.stop(id: id)
                    cancelRegistration(id: id, reason: id == alarm.id ? reason : nil)
                }
            case .deleteAlarm(let id):
                alarms.removeAll { $0.id == id }
                runtimePhases.removeValue(forKey: id)
                remoteStates.removeValue(forKey: id)
                saveAlarms()
                IntentDiagnostics.alarm(.delete, id: id, reason: reason, defaults: defaults)
                deletedAlarm = true
            case .scheduleAlarmKit, .persist:
                break
            }
        }

        if shouldStopNapActivity {
            environment.stopNapActivity()
        }

        if deletedAlarm, !alarm.isTryOut {
            backUpAlarmSettingsAfterLocalChange()
        }
    }

    // MARK: - Widget actions

    private var widgetActionInProgress = false
    private var widgetWaiters: [CheckedContinuation<Void, Never>] = []

    func performWidgetAction(
        id: UUID, target: AlarmWidgetTarget, revision: String, occurrence: Date? = nil,
        now: () -> Date = { .now }
    ) async {
        if widgetActionInProgress {
            await withCheckedContinuation { widgetWaiters.append($0) }
        }
        widgetActionInProgress = true
        defer {
            if widgetWaiters.isEmpty { widgetActionInProgress = false }
            else { widgetWaiters.removeFirst().resume() }
        }

        guard let stored = persistence.loadUserAlarmsIfReadable() else { return }
        load(stored)
        wakeCheckSessions = persistence.loadWakeCheckSessions()
        guard let index = alarms.firstIndex(where: { $0.id == id && $0.type == .regular }) else { return }
        let alarm = alarms[index]
        guard permissionService.currentStatus() == .authorized, disarmPresentation?.id != id,
              let before = try? alarmManager.alarms else { return }
        // The row includes the shared running rule for this exact AlarmKit read.
        guard let snapshot = try? persistence.widgetSnapshot(registrations: before, now: now(), storedAlarms: stored),
              let row = snapshot.rows.first(where: { $0.id == id }),
              row.revision == revision, row.allows(target),
              !nearWidgetRing(alarm, registrations: before, now: now()) else { return }
        if target == .skipNext {
            guard let occurrence, let next = row.nextOccurrence,
                  AlarmWidgetEvidence.sameOccurrence(next, occurrence) else { return }
        }

        let enabled = target == .on || target == .undoSkip
        await setAlarmEnabled(at: index, enabled: enabled, skipNext: target == .skipNext,
                              widgetRegistrations: before, widgetSkip: target == .skipNext ? occurrence : nil, now: now)

        // A plain cancellation can fail once. Retry only an unchanged,
        // obsolete registration after checking the new state and ring window.
        guard target != .on, disarmPresentation?.id != id,
              let current = persistence.loadUserAlarmsIfReadable(), let saved = current.first(where: { $0.id == id }),
              saved != alarm, saved.isEnabled == enabled, saved.isSkippingNext == (target == .skipNext),
              let after = try? alarmManager.alarms,
              let latest = try? persistence.widgetSnapshot(registrations: after, now: now(), storedAlarms: current),
              latest.rows.first(where: { $0.id == id })?.state == .mismatch,
              !nearWidgetRing(alarm, registrations: after, now: now()),
              // A failed undo can leave an old bridge as the only ring.
              !enabled || after.contains(where: {
                  $0.id == id || saved.activeOverride?.bridgeAlarmIDs.contains($0.id) == true
              }) else { return }
        let obsolete = Set([id] + (alarm.activeOverride?.bridgeAlarmIDs ?? []))
            .subtracting(saved.activeOverride?.bridgeAlarmIDs ?? [])
        for entry in after where obsolete.contains(entry.id) && entry.state == .scheduled {
            if entry.id == id && enabled { continue }
            guard before.contains(where: { $0.id == entry.id && $0.schedule == entry.schedule }) else { continue }
            try? alarmManager.cancelAndRefreshWidget(id: entry.id)
        }
    }

    private func nearWidgetRing(_ alarm: UserAlarm, registrations: [ScheduledAlarm], now: Date) -> Bool {
        let backstop = BackstopSlotStore.backstopID(forParent: alarm.id, defaults: defaults)
        let backup = wakeCheckSessions[alarm.id]?.separateBackupID
        let owned = registrations.filter {
            $0.id == alarm.id || $0.id == backstop || $0.id == backup
                || alarm.activeOverride?.bridgeAlarmIDs.contains($0.id) == true
                || alertReferenceStore.reference(alarmKitID: $0.id)?.parentAlarmID == alarm.id
        }
        return AlarmWidgetEvidence.nearRing(owned, now: now)
    }

    func editableAlarm(id: UUID) -> UserAlarm? {
        guard let alarm = alarms.first(where: { $0.id == id && $0.type == .regular }),
              disarmPresentation?.id != id, let registrations = try? alarmManager.alarms,
              let snapshot = try? persistence.widgetSnapshot(registrations: registrations, now: .now),
              snapshot.rows.first(where: { $0.id == id })?.state.running == false else { return nil }
        return alarm
    }

    // MARK: - Set Alarm Enabled

    func setAlarmEnabled(_ alarm: UserAlarm, enabled: Bool, skipNext: Bool? = nil) async throws {
        if enabled {
            let status = await requestPermissionIfNeeded()
            guard status == .authorized else {
                throw AlarmStoreError.permissionDenied
            }
        }

        load()
        guard let index = alarms.firstIndex(where: { $0.id == alarm.id }) else { return }

        await setAlarmEnabled(at: index, enabled: enabled, skipNext: skipNext == true && alarm.isRepeating)
    }

    private func setAlarmEnabled(
        at index: Int, enabled: Bool, skipNext: Bool, widgetRegistrations: [ScheduledAlarm]? = nil,
        widgetSkip: Date? = nil, now: () -> Date = { .now }
    ) async {
        let alarm = alarms[index]
        let fromWidget = widgetRegistrations != nil
        // Un-skip: toggling on while skip-next is active
        if enabled, alarms[index].isSkippingNext {
            await clearOverrideAndRestore(alarmIndex: index, fromWidget: fromWidget, now: now())
            backUpAlarmSettingsAfterLocalChange()
            return
        }

        // Skip-next: only for repeating alarms
        if !enabled, skipNext {
            await activateOverride(at: index, modifiedTime: nil, widgetSkip: widgetSkip, now: now)
            return
        }

        let entries = widgetRegistrations ?? (try? alarmManager.alarms) ?? (try? alarmManager.alarms)
        let state = runningState(alarm, registrations: entries, includeAuxiliary: true)
        let settings = resolvedSettingsForAlarm(alarm)
        if !enabled, !fromWidget, alarm.type == .regular, state.defersOff(settings: settings, persistence: persistence) {
            deferOff(at: index, state: state, registrations: entries)
            return
        }

        let running = enabled && !fromWidget && !state.reasons.isEmpty
        if enabled, !running, alarm.isFullyDisabled, let entries {
            finishOff(at: index, registrations: entries)
        }
        // A recently due bridge may still receive Snooze. Resume the parent
        // independently while the bridge ID must remain available to the intent.
        let resume = running || (enabled && alarm.isFullyDisabled && alarms[index].activeOverride != nil)
        if enabled { cancelOffCleanup(for: alarm.id) }
        pendingOffStates[alarm.id] = nil
        alarms[index].isEnabled = enabled
        if !enabled {
            alarms[index].armedEditDate = nil
            alertReferenceStore.clear(alarmKitID: alarm.id)
        }
        if !resume || alarm.isRepeating { alarms[index].changedWhileRunning = resume }
        if !resume { alarms[index].snoozeCount = 0 }
        alarms[index].updatedAt = .now

        if !enabled, let override = alarms[index].activeOverride {
            for bridgeID in override.bridgeAlarmIDs {
                try? alarmManager.stop(id: bridgeID)
                try? alarmManager.cancelAndRefreshWidget(id: bridgeID)
            }
            alarms[index].activeOverride = nil
            alarms[index].nextTriggerOverrideDate = nil
        }

        if enabled, !resume {
            alarms[index].lifecycleState = .scheduled
        }
        if enabled, await leaveOutTodayIfNeeded(at: index, now: now()) { return }

        alarms = sortAlarms(alarms)
        saveAlarms()
        backUpAlarmSettingsAfterLocalChange()

        if resume {
            if alarm.isFullyDisabled, let entries, !entries.contains(where: { $0.id == alarm.id }) {
                await resumeParent(for: alarm.id)
            }
            return
        }
        await process(event: enabled ? .enabled : .disabled, for: alarm.id, reason: enabled ? "enabled" : "disabled")
    }

    private func resumeParent(for id: UUID) async {
        let pending = persistence.loadPendingDisarmAlarmIDs().first { resolveParentAlarm(for: $0)?.alarm.id == id }
        await AlarmIntentLifecycle.restoreRegularRing(
            parentID: id, intentID: pending ?? id, persistence: persistence,
            alarmManager: alarmManager, defaults: defaults, resuming: true
        )
        load()
        if let current = alarms.first(where: { $0.id == id }), hasResumedBridge(current),
           let deadline = intentGraceEnd(for: current, now: environment.now()) {
            offCleanupDeadlines[id] = deadline
            scheduleOffCleanup()
        }
    }

    private func deferOff(at index: Int, state: AlarmRunningState, registrations: [ScheduledAlarm]?) {
        let alarm = alarms[index]
        alarms[index].isEnabled = false
        alarms[index].updatedAt = environment.now()
        // A kept bridge is an intent mapping, never a skip or a future time change.
        alarms[index].activeOverride?.kind = .modifyNext
        alarms[index].nextTriggerOverrideDate = nil
        if !state.retainedBridges.isEmpty { alarms[index].changedWhileRunning = true }
        guard saveAlarms() else {
            alarms[index] = alarm
            return
        }
        pendingOffStates[alarm.id] = state.rowState(settings: resolvedSettingsForAlarm(alarm))
        removeLaterRings(at: index, state: state, registrations: registrations)
        backUpAlarmSettingsAfterLocalChange()
    }

    // Retry unconfirmed cancellations on open and updates even while the run
    // continues. The parent can instead belong to a snooze or a check backup.
    private func removeLaterRings(at index: Int, state: AlarmRunningState, registrations: [ScheduledAlarm]?) {
        let alarm = alarms[index]
        var kept = protectedBridges(for: alarm, retaining: state.retainedBridges)
        for entry in registrations ?? [] where alarm.activeOverride?.bridgeAlarmIDs.contains(entry.id) == true {
            if entry.state != .scheduled || alertReferenceStore.reference(alarmKitID: entry.id)?.isSnooze == true {
                kept.append(entry.id)
            }
        }
        retainBridges(at: index, keeping: kept)
        if alarm.hasArmedEdit, let registrations {
            if let parent = registrations.first(where: { $0.id == alarm.id }) {
                if parent.state == .scheduled, case .relative(_, _, let days) = parent.schedule, days.isEmpty,
                   cancelAuxiliaryRegistration(id: alarm.id) {
                    alarms[index].armedEditDate = nil
                }
            } else {
                alarms[index].armedEditDate = nil
            }
        } else {
            removeScheduledWeeklyParent(alarm, registrations: registrations, running: true)
        }
        if alarms[index] != alarm { saveAlarms() }
    }

    private func protectedBridges(for alarm: UserAlarm, retaining active: [UUID]) -> [UUID] {
        let now = environment.now()
        // The intent can start after AlarmKit has stopped reporting the alert.
        return (alarm.activeOverride?.bridgeAlarmIDs ?? []).filter { id in
            active.contains(id)
                || alertReferenceStore.reference(alarmKitID: id)?.isRecentlyDue(at: now) == true
        }
    }

    private func retainBridges(at index: Int, keeping ids: [UUID]) {
        guard var override = alarms[index].activeOverride else { return }
        override.bridgeAlarmIDs.removeAll { !ids.contains($0) && cancelAuxiliaryRegistration(id: $0) }
        guard override != alarms[index].activeOverride || alarms[index].nextTriggerOverrideDate != nil else { return }
        alarms[index].activeOverride = override.bridgeAlarmIDs.isEmpty ? nil : override
        alarms[index].nextTriggerOverrideDate = nil
    }

    // Only called after a successful read and an empty running state. Stop and
    // Snooze may still be between the end of the alert and their intent write.
    private func finishOff(at index: Int, registrations: [ScheduledAlarm]) {
        let alarm = alarms[index]
        let ids = [alarm.id] + (alarm.activeOverride?.bridgeAlarmIDs ?? [])
        let owned = registrations.filter { ids.contains($0.id) }
        let now = environment.now()
        guard alarm.type == .regular, alarm.lifecycleState != .completed,
              !owned.isEmpty || alarm.activeOverride != nil || alarm.changedWhileRunning || alarm.armedEditDate != nil
                || runtimePhases[alarm.id] != .idle,
              intentGraceEnd(for: alarm, now: now) == nil,
              !nearWidgetRing(alarm, registrations: registrations, now: now) else { return }
        var remaining = Set<UUID>()
        for entry in owned {
            if entry.state != .scheduled || !cancelAuxiliaryRegistration(id: entry.id) { remaining.insert(entry.id) }
        }
        alarms[index].activeOverride?.bridgeAlarmIDs.removeAll { !remaining.contains($0) }
        if alarms[index].activeOverride?.bridgeAlarmIDs.isEmpty == true {
            alarms[index].activeOverride = nil
            alarms[index].nextTriggerOverrideDate = nil
        }
        alarms[index].changedWhileRunning = false
        alarms[index].armedEditDate = nil
        // The persisted model uses scheduled for an idle, disabled alarm.
        alarms[index].lifecycleState = .scheduled
        runtimePhases[alarm.id] = .idle
        saveAlarms()
    }

    // MARK: - Create Nap (unified code path)

    func createNap(from draft: NapDraft) async throws {
        if permissionStatus != .authorized {
            let status = await requestPermissionIfNeeded()
            guard status == .authorized else {
                throw AlarmStoreError.permissionDenied
            }
        }

        // Remove existing nap if any
        if let existingNap = activeNap {
            deleteAlarm(existingNap, reason: "nap-replaced")
        }

        // 0 minutes = 5 seconds (testing mode)
        let napDuration: TimeInterval = draft.totalMinutes == 0
            ? SchedulingConstants.debugSentinelSeconds
            : TimeInterval(draft.totalMinutes * 60)
        let targetDate = Date.now.addingTimeInterval(napDuration)
        let alarm = UserAlarm.makeNap(
            from: draft,
            defaultSharedSettings: resolvedNapDefaults,
            targetDate: targetDate
        )

        try insertAlarm(alarm)
        backUpAlarmSettingsAfterLocalChange()

        await process(event: .enabled, for: alarm.id, reason: "nap-created")
        syncNapLiveActivity()
    }

    // MARK: - Pause Nap

    func pauseNap() async {
        guard let nap = activeNap, !nap.isPaused else { return }

        let remaining = nap.remainingSeconds()

        guard let index = alarms.firstIndex(where: { $0.id == nap.id }) else { return }
        alarms[index].pausedRemainingSeconds = remaining
        alarms[index].updatedAt = .now
        saveAlarms()

        await process(event: .disabled, for: nap.id, reason: "nap-pause")
        syncNapLiveActivity()
    }

    // MARK: - Resume Nap

    func resumeNap() async {
        guard let nap = activeNap, nap.isPaused,
              let remaining = nap.pausedRemainingSeconds else { return }

        let newTarget = Date.now.addingTimeInterval(remaining)

        guard let index = alarms.firstIndex(where: { $0.id == nap.id }) else { return }
        alarms[index].fixedTriggerDate = newTarget
        alarms[index].pausedRemainingSeconds = nil
        alarms[index].updatedAt = .now
        saveAlarms()

        await process(event: .enabled, for: nap.id, reason: "nap-resume")
        syncNapLiveActivity()
    }

    // MARK: - Extend Nap

    func extendNap(byMinutes minutes: Int) async {
        await extendNap(byMinutes: minutes, matchingID: nil)
    }

    func extendNap(byMinutes minutes: Int, matchingID napID: UUID?) async {
        guard minutes > 0, let nap = activeNap,
              napID == nil || nap.id == napID,
              let index = alarms.firstIndex(where: { $0.id == nap.id }) else { return }

        let addedSeconds = TimeInterval(minutes * 60)
        alarms[index].durationMinutes = max(0, (alarms[index].durationMinutes ?? 0) + minutes)
        alarms[index].updatedAt = .now

        if let pausedRemaining = alarms[index].pausedRemainingSeconds {
            alarms[index].pausedRemainingSeconds = pausedRemaining + addedSeconds
            saveAlarms()
            syncNapLiveActivity()
            return
        }

        let currentTarget = alarms[index].fixedTriggerDate ?? .now
        alarms[index].fixedTriggerDate = currentTarget.addingTimeInterval(addedSeconds)
        saveAlarms()

        await process(event: .updated, for: nap.id, reason: "nap-extend")
        syncNapLiveActivity()
    }

    // MARK: - Delete Nap

    func deleteNap() {
        guard let nap = activeNap else { return }
        deleteAlarm(nap, reason: "nap-delete")
    }

    // MARK: - Schedule Try-Out (unified code path)

    func scheduleTryOut(sharedSettings: SharedAlarmSettings, after seconds: TimeInterval) async throws {
        if permissionStatus != .authorized {
            let status = await requestPermissionIfNeeded()
            guard status == .authorized else {
                throw AlarmStoreError.permissionDenied
            }
        }

        // Remove existing tryOuts
        let existing = alarms.filter { $0.isTryOut }
        for alarm in existing {
            deleteAlarm(alarm, reason: "try-out-replaced")
        }

        let triggerDate = Date.now.addingTimeInterval(seconds)
        let id = UUID()
        var alarm = UserAlarm(
            id: id,
            name: "",
            trigger: .fixed(triggerDate),
            recurrence: .none,
            type: .tryOut,
            deleteAfterUse: true,
            settingsMode: .custom(sharedSettings),
            nextTriggerOverrideDate: nil,
            isEnabled: true,
            activeOverride: nil,
            snoozeCount: 0,
            lifecycleState: .scheduled,
            createdAt: .now,
            updatedAt: .now
        )
        AlarmTypePolicy.normalizeOnWrite(&alarm)

        try insertAlarm(alarm)

        await process(event: .enabled, for: alarm.id, reason: "try-out")
    }

    // MARK: - Settings

    func updateDefaultSharedSettings(_ settings: SharedAlarmSettings) {
        guard defaultSharedSettings != settings else {
            // Saving unchanged settings is still an explicit user confirmation
            // (onboarding accepts defaults this way); it must close the
            // restore window so a late cloud delivery cannot overwrite them.
            if settingsBackupCoordinator?.isAwaitingInitialRestore == true {
                confirmCurrentAlarmSettings()
            }
            return
        }
        defaultSharedSettings = settings
        persistence.saveDefaultSharedSettings(settings)
        backUpAlarmSettingsAfterLocalChange()

        // Running alarms pick up the defaults when their current occurrence ends.
        let previousTask = settingsRescheduleTask
        settingsRescheduleTask = Task { @MainActor [weak self, previousTask] in
            await previousTask?.value
            guard let self else { return }
            for alarm in self.alarms where !alarm.isFullyDisabled && !alarm.isPaused {
                if case .useDefault = alarm.settingsMode {
                    // Skip naps that have their own nap defaults
                    if alarm.isNap, self.napDefaultSharedSettings != nil { continue }
                    await self.forceRescheduleAlarm(alarm)
                }
            }
        }
    }

    func updateTestingModeEnabled(_ enabled: Bool) {
        testingModeEnabled = enabled
        persistence.saveTestingModeEnabled(enabled)
    }

    func updateTestingSectionUnlocked(_ unlocked: Bool) {
        testingSectionUnlocked = unlocked
        persistence.saveTestingSectionUnlocked(unlocked)
    }

    func updatePinAlarmVolumeEnabled(_ enabled: Bool) {
        pinAlarmVolumeEnabled = enabled
        persistence.savePinAlarmVolumeEnabled(enabled)
        backUpAlarmSettingsAfterLocalChange()
    }

    @discardableResult
    func refreshLiveActivityAuthorizationStatus() -> Bool {
        let enabled = environment.liveActivitiesEnabled()
        liveActivitiesSystemEnabled = enabled

        if !enabled && liveActivitiesEnabled {
            liveActivitiesEnabled = false
            persistence.saveLiveActivitiesEnabled(false)
        }

        if areNapLiveActivitiesEnabled {
            syncNapLiveActivity()
        } else {
            environment.stopNapActivity()
        }

        return enabled
    }

    func updateLiveActivitiesEnabled(_ enabled: Bool) {
        guard liveActivitiesEnabled != enabled else { return }
        liveActivitiesEnabled = enabled
        persistence.saveLiveActivitiesEnabled(enabled)

        if areNapLiveActivitiesEnabled {
            syncNapLiveActivity()
        } else {
            environment.stopNapActivity()
        }
    }

    func updateNapDefaultSharedSettings(_ settings: SharedAlarmSettings?) {
        guard napDefaultSharedSettings != settings else { return }
        napDefaultSharedSettings = settings
        persistence.saveNapDefaultSharedSettings(settings)
        backUpAlarmSettingsAfterLocalChange()

        // Reschedule active nap alarms so new config takes effect immediately.
        let previousTask = settingsRescheduleTask
        settingsRescheduleTask = Task { @MainActor [weak self, previousTask] in
            await previousTask?.value
            guard let self else { return }
            for alarm in self.alarms where alarm.isEnabled && alarm.isNap && !alarm.isPaused {
                if case .useDefault = alarm.settingsMode {
                    await self.forceRescheduleAlarm(alarm)
                }
            }
        }
    }

    func updateDefaultNapDurationMinutes(_ minutes: Int) {
        defaultNapDurationMinutes = max(0, minutes)
        persistence.saveDefaultNapDurationMinutes(defaultNapDurationMinutes)
        backUpAlarmSettingsAfterLocalChange()
    }

    func confirmCurrentAlarmSettings() {
        persistence.saveDefaultSharedSettings(defaultSharedSettings)
        persistence.saveNapDefaultSharedSettings(napDefaultSharedSettings)
        persistence.saveDefaultNapDurationMinutes(defaultNapDurationMinutes)
        persistence.savePinAlarmVolumeEnabled(pinAlarmVolumeEnabled)
        backUpAlarmSettingsAfterLocalChange()
    }

    func openSettings() {
        environment.openSettings()
    }

    // MARK: - Permissions

    @discardableResult
    func requestPermissionIfNeeded() async -> AlarmPermissionStatus {
        let status = await permissionService.requestAuthorization()
        permissionStatus = status
        return status
    }

    @discardableResult
    func refreshNotificationPermissionStatus() async -> NotificationPermissionStatus {
        let status = await notificationPermissionService.currentStatus()
        notificationPermissionStatus = status
        return status
    }

    func requestNotificationPermissionIfNeeded() async -> NotificationPermissionStatus {
        let status = await notificationPermissionService.requestAuthorization()
        notificationPermissionStatus = status
        return status
    }

    // MARK: - Wake-Up Check

    func disableWakeUpCheckFeatureGlobally() async {
        load()
        // Disable in global defaults
        var settings = defaultSharedSettings
        settings.wakeUpCheckEnabled = false
        updateDefaultSharedSettings(settings)

        // Disable in nap defaults if present
        if var napSettings = napDefaultSharedSettings {
            napSettings.wakeUpCheckEnabled = false
            updateNapDefaultSharedSettings(napSettings)
        }

        // Disable in all per-alarm custom settings
        var changed = false
        for index in alarms.indices {
            if !alarms[index].useDefaultSharedSettings && alarms[index].customSharedSettings.wakeUpCheckEnabled {
                alarms[index].customSharedSettings.wakeUpCheckEnabled = false
                alarms[index].updatedAt = .now
                changed = true
            }
        }

        if changed { saveAlarms() }
    }

    private func hasOpenTasks(for alarmID: UUID) -> Bool {
        disarmPresentation?.id == alarmID
            || persistence.loadPendingDisarmAlarmIDs().contains { resolveParentAlarm(for: $0)?.alarm.id == alarmID }
    }

    @discardableResult
    private func endWakeCheckSession(for alarmID: UUID, session: WakeCheckSession, reason: String) -> Bool {
        // Clean up grace tracking
        var graceApplied = loadGraceAppliedIDs()
        graceApplied.remove(alarmID)
        saveGraceAppliedIDs(graceApplied)

        wakeCheckNotificationService.cancelNotification(id: session.notificationID)
        let tasksPending = hasOpenTasks(for: alarmID)
        let keepWeekly = tasksPending && {
            guard let registrations = try? alarmManager.alarms else { return true }
            return registrations.first { $0.id == alarmID }?.schedule?.isRecurring == true
        }()
        let armedEdit = alarms.first { $0.id == alarmID }?.hasArmedEdit == true
        if let backup = session.separateBackupID {
            cancelSeparateBackup(backup, for: alarmID)
        } else if !keepWeekly && !armedEdit {
            try? alarmManager.stop(id: session.backupID)
            cancelRegistration(id: session.backupID, reason: reason)
        }

        wakeCheckSessions.removeValue(forKey: alarmID)
        persistence.saveWakeCheckSessions(wakeCheckSessions)

        // Remove from pending confirmation IDs
        var pendingIDs = persistence.loadPendingWakeUpCheckShowConfirmUIIDs()
        pendingIDs.remove(alarmID)
        persistence.savePendingWakeUpCheckShowConfirmUIIDs(pendingIDs)

        // Dismiss the confirmation UI
        if wakeUpCheckConfirmationPresentation?.id == alarmID {
            wakeUpCheckConfirmationPresentation = nil
        }
        return tasksPending
    }

    func confirmWakeUpCheck(for alarmID: UUID) async {
        guard let session = wakeCheckSessions[alarmID] else { return }
        let tasksPending = endWakeCheckSession(for: alarmID, session: session, reason: "wake-check-confirmed")
        guard !tasksPending else { return }
        clearEditedOverride(for: alarmID)

        // Restore alarm state via state machine
        guard let alarm = alarms.first(where: { $0.id == alarmID }) else { return }

        if runtimePhases[alarmID] == nil { runtimePhases[alarmID] = .awaitingWakeCheck }
        await process(event: .wakeCheckConfirmed(modifiedDuringSession: alarm.changedWhileRunning), for: alarmID)
        await restoreExhaustedOverride(for: alarmID)
        if let current = alarms.first(where: { $0.id == alarmID }), current.isFullyDisabled {
            updatePendingOffState(for: current)
        }
    }

    /// Tracks which alarm IDs have already received a notification-tap grace
    /// period extension, persisted so force-quit doesn't re-extend.
    // Shared with the intent lifecycle helpers.

    func applyWakeUpCheckGracePeriodIfNeeded(for alarmID: UUID) async -> Date? {
        guard var session = wakeCheckSessions[alarmID] else { return nil }

        let remaining = session.deadlineAt.timeIntervalSinceNow
        let minimumGrace = SchedulingConstants.wakeCheckGraceMinimumSeconds

        // Only extend if opened via notification tap (pending confirm UI ID present)
        // AND less than 1 minute remaining AND not already extended
        if remaining < minimumGrace, remaining > 0 {
            let graceApplied = loadGraceAppliedIDs()
            let wasTappedFromNotification = !graceApplied.contains(alarmID)
                && pendingConfirmUIContains(alarmID)

            if wasTappedFromNotification {
                let newDeadline = Date.now.addingTimeInterval(minimumGrace)
                session.deadlineAt = newDeadline
                wakeCheckSessions[alarmID] = session
                persistence.saveWakeCheckSessions(wakeCheckSessions)

                // Mark as extended so it won't extend again
                var applied = graceApplied
                applied.insert(alarmID)
                saveGraceAppliedIDs(applied)

                // Reschedule backup alarm
                if let alarm = alarms.first(where: { $0.id == alarmID }) {
                    let settings = resolvedSettingsForAlarm(alarm)
                    let ringtoneID = currentRingtoneID(
                        for: alarm,
                        settings: settings,
                        preferredID: session.ringtoneID
                    )
                    let config = AlarmSchedulingRequest.makeWakeCheckBackupConfiguration(
                        for: alarm,
                        deadlineAt: newDeadline,
                        resolvedSettings: settings,
                        ringtoneID: ringtoneID
                    )
                    try? alarmManager.stop(id: session.backupID)
                    cancelRegistration(id: session.backupID, reason: "wake-check-grace")
                    recordAlertReference(
                        alarmKitID: session.backupID,
                        expectedFireDate: newDeadline,
                        ringtoneID: ringtoneID,
                        parentAlarmID: alarm.id
                    )
                    let written: Void? = try? await scheduleParent(
                        id: session.backupID, configuration: config, reason: "wake-check-grace", at: newDeadline.ISO8601Format()
                    )
                    if let backup = session.separateBackupID {
                        if persistence.loadWakeCheckSessions()[alarmID]?.separateBackupID != backup {
                            cancelSeparateBackup(backup, for: alarmID)
                        }
                    } else if wakeCheckSessions[alarmID] != session {
                        await reconcileLateWrite(alarmID: alarmID, reason: "late-grace", writeFailed: written == nil)
                    }
                }

                return newDeadline
            }
        }

        return session.deadlineAt
    }

    private func pendingConfirmUIContains(_ alarmID: UUID) -> Bool {
        persistence.loadPendingWakeUpCheckShowConfirmUIIDs().contains(alarmID)
    }

    private func loadGraceAppliedIDs() -> Set<UUID> {
        AlarmIntentLifecycle.loadGraceAppliedIDs(defaults: defaults)
    }

    private func saveGraceAppliedIDs(_ ids: Set<UUID>) {
        AlarmIntentLifecycle.saveGraceAppliedIDs(ids, defaults: defaults)
    }

    func shouldPresentWakeCheckPermissionDeniedPromptOnLaunch() async -> Bool {
        let status = await notificationPermissionService.currentStatus()
        notificationPermissionStatus = status

        guard status == .denied else { return false }

        // Check if any alarm has wake-check enabled
        let hasWakeCheckEnabled = alarms.contains { alarm in
            let settings = resolvedSettingsForAlarm(alarm)
            return settings.wakeUpCheckEnabled
        }

        return hasWakeCheckEnabled
    }

    // MARK: - Disarm Challenge

    private func processPendingDisarmChallenges() async {
        guard !isProcessingPendingDisarms else { return }

        // Never present challenge covers from a process the user cannot see.
        guard isInteractivelyVisible else {
            if !loggedBlockedDisarm, !persistence.loadPendingDisarmAlarmIDs().isEmpty {
                loggedBlockedDisarm = true
                IntentDiagnostics.log("AlarmStore disarm presentation blocked interactiveVisible=false", defaults: defaults)
            }
            return
        }
        loggedBlockedDisarm = false

        isProcessingPendingDisarms = true
        defer { isProcessingPendingDisarms = false }

        // If challenge screen is already showing, don't replace it.
        // Re-creating the presentation causes a sound race between old/new TaskSoundManager.
        guard disarmPresentation == nil else { return }

        var pendingIDs = persistence.loadPendingDisarmAlarmIDs()
        var resolvedPendingDisarm: (alarmKitID: UUID, index: Int)?

        // Resolve parent alarm — alarmKitID may be a bridge UUID. Drain stale
        // entries so they cannot starve a valid pending challenge behind them.
        while let alarmKitID = pendingIDs.first {
            if let (_, index) = resolveParentAlarm(for: alarmKitID) {
                resolvedPendingDisarm = (alarmKitID, index)
                break
            }
            pendingIDs.remove(alarmKitID)
            persistence.savePendingDisarmAlarmIDs(pendingIDs)
        }

        guard let resolvedPendingDisarm else { return }
        let alarmKitID = resolvedPendingDisarm.alarmKitID
        let index = resolvedPendingDisarm.index

        // Mark alarm as awaiting disarm challenge (StopIntent only writes the pending ID,
        // all lifecycle logic lives here in the app).
        if alarms[index].lifecycleState != .awaitingDisarmChallenge {
            alarms[index].lifecycleState = .awaitingDisarmChallenge
            alarms[index].snoozeCount = 0
            alarms[index].updatedAt = .now
            saveAlarms()
            await process(event: .disarmRequested(alarmKitID: alarmKitID), for: alarms[index].id)
        }

        let alarm = alarms[index]
        let settings = resolvedSettingsForAlarm(alarm)
        let reference = alertReferenceStore.reference(alarmKitID: alarmKitID)
        let alertStartedAt = AlertReferenceResolver.alertStartedAt(
            recorded: reference,
            alarmHour: alarm.hour,
            alarmMinute: alarm.minute,
            now: .now,
            calendar: .autoupdatingCurrent
        )
        let ringtone = RingtoneCatalog.resolve(
            reference?.ringtoneID
                ?? LastRingtoneStore.lastRingtoneID(forAlarm: alarm.id, defaults: defaults)
                ?? settings.ringtoneID
        )
        var playbackSettings = settings
        playbackSettings.ringtoneID = ringtone.id
        if wakeUpCheckConfirmationPresentation?.id == alarm.id {
            wakeUpCheckConfirmationPresentation = nil
        }
        // Fallback for a ring that ran no app code.
        AlarmIntentLifecycle.removeMissedCheckNotification(
            for: alarm.id, persistence: persistence, remove: wakeCheckNotificationService.cancelNotification
        )
        disarmPresentation = DisarmPresentation(
            id: alarms[index].id,
            alarm: alarm,
            tasks: persistence.effectiveTasks(from: settings),
            resolvedSettings: playbackSettings,
            alertStartedAt: alertStartedAt,
            ringtone: ringtone
        )
        IntentDiagnostics.log("AlarmStore disarm presentation shown alarm=\(alarm.id.uuidString)", defaults: defaults)
    }

    private func clearEditedOverride(for alarmID: UUID) {
        guard let index = alarms.firstIndex(where: { $0.id == alarmID }),
              alarms[index].changedWhileRunning, alarms[index].activeOverride != nil else { return }
        let alarm = alarms[index]
        let state = runningState(alarm, registrations: try? alarmManager.alarms)
        retainBridges(at: index, keeping: protectedBridges(for: alarm, retaining: state.retainedBridges))
    }

    func completeDisarmChallenge(for alarmID: UUID) async {
        // A second completion must not consume the backup of a check already started.
        if runtimePhases[alarmID] == .awaitingWakeCheck {
            guard disarmPresentation?.id == alarmID else { return }
            runtimePhases[alarmID] = .awaitingDisarmChallenge(alarmKitID: alarmID)
        }
        let completedAlarmKitID: UUID
        if case .awaitingDisarmChallenge(let activeAlarmKitID) = runtimePhases[alarmID] {
            completedAlarmKitID = activeAlarmKitID
        } else {
            completedAlarmKitID = alarmID
        }
        let completedRingtoneID = alertReferenceStore.reference(
            alarmKitID: completedAlarmKitID
        )?.ringtoneID

        // Remove from pending disarm — pending set may contain bridge UUID or parent ID
        var pendingIDs = persistence.loadPendingDisarmAlarmIDs()
        // Stop may have retired the bridge after this challenge opened.
        if completedAlarmKitID != alarmID, pendingIDs.contains(alarmID) { load() }
        pendingIDs.remove(alarmID)
        pendingIDs.remove(completedAlarmKitID)
        // Also remove any bridge IDs for this alarm
        if let override = alarms.first(where: { $0.id == alarmID })?.activeOverride {
            for bridgeID in override.bridgeAlarmIDs {
                pendingIDs.remove(bridgeID)
            }
        }
        persistence.savePendingDisarmAlarmIDs(pendingIDs)
        alertReferenceStore.clear(alarmKitID: completedAlarmKitID)

        // Dismiss the UI
        if disarmPresentation?.id == alarmID {
            disarmPresentation = nil
        }

        guard let alarm = alarms.first(where: { $0.id == alarmID }) else { return }
        let settings = resolvedSettingsForAlarm(alarm)

        if !settings.wakeUpCheckEnabled {
            if let session = wakeCheckSessions[alarmID] {
                endWakeCheckSession(for: alarmID, session: session, reason: "wake-check-tasks-completed")
            }
            clearEditedOverride(for: alarmID)
        }
        await process(event: .challengeCompleted(alarmKitID: completedAlarmKitID), for: alarmID)

        let phase = runtimePhases[alarmID]

        if settings.wakeUpCheckEnabled && phase == .awaitingWakeCheck {
            await startWakeCheckSession(
                for: alarmID,
                alarm: alarm,
                settings: settings,
                ringtoneID: completedRingtoneID
            )
        }

        await restoreExhaustedOverride(for: alarmID)
        if let current = alarms.first(where: { $0.id == alarmID }), current.isFullyDisabled {
            updatePendingOffState(for: current)
        }

        // Revoke any backstop slot survivor. The manager's own registration was
        // already stopped by complete(), so anything in the slot here is a LATE
        // StopIntent backstop write that landed during this completion (its
        // schedule call has no cycle guard). Without this, the sweep would keep
        // it alive through an active wake-check session and it would re-ring
        // mid-cycle (R-7.9 violation). Paired with StopIntent's post-write
        // pending-disarm re-check, one side always sees the other's write.
        if let staleBackstopID = BackstopSlotStore.backstopID(forParent: alarmID, defaults: defaults) {
            if cancelAuxiliaryRegistration(id: staleBackstopID) {
                BackstopSlotStore.clear(forParent: alarmID, defaults: defaults)
                IntentDiagnostics.log("AlarmStore completion revoked late backstop parent=\(alarmID.uuidString) id=\(staleBackstopID.uuidString)", defaults: defaults)
            } else {
                IntentDiagnostics.log("AlarmStore completion backstop cancel failed retained parent=\(alarmID.uuidString) id=\(staleBackstopID.uuidString)", defaults: defaults)
            }
        }

        // Process next pending disarm if any
        await processPendingDisarmChallenges()
    }

    func startWakeCheckSession(
        for alarmID: UUID,
        alarm: AlarmDefinition,
        settings: SharedAlarmSettings,
        ringtoneID preferredRingtoneID: String? = nil
    ) async {
        let previousSession = wakeCheckSessions[alarmID]
        let existingCycle = previousSession?.cycle ?? 0
        let newCycle = existingCycle + 1

        // Cancel previous notification
        if let previousNotificationID = previousSession?.notificationID {
            wakeCheckNotificationService.cancelNotification(id: previousNotificationID)
        }

        // Clear grace period
        var graceApplied = loadGraceAppliedIDs()
        graceApplied.remove(alarmID)
        saveGraceAppliedIDs(graceApplied)

        // Clear pending confirm UI
        var pendingConfirmUIIDs = persistence.loadPendingWakeUpCheckShowConfirmUIIDs()
        pendingConfirmUIIDs.remove(alarmID)
        persistence.savePendingWakeUpCheckShowConfirmUIIDs(pendingConfirmUIIDs)
        if wakeUpCheckConfirmationPresentation?.id == alarmID {
            wakeUpCheckConfirmationPresentation = nil
        }

        let checkDelay = WakeUpCheckTimingPolicy.checkDelayInterval(for: settings.wakeUpCheckDelayMinutes)
        let responseTimeout = WakeUpCheckTimingPolicy.responseTimeoutInterval(for: settings.wakeUpCheckResponseTimeoutMinutes)
        let checkAt = Date.now.addingTimeInterval(checkDelay)
        let deadlineAt = checkAt.addingTimeInterval(responseTimeout)
        let notificationID = WakeUpCheckNotificationConstants.notificationID(alarmID: alarmID, cycle: newCycle)
        let ringtoneID = currentRingtoneID(
            for: alarm,
            settings: settings,
            preferredID: preferredRingtoneID
        )

        var session = WakeCheckSession(
            alarmID: alarmID,
            cycle: newCycle,
            checkAt: checkAt,
            deadlineAt: deadlineAt,
            notificationID: notificationID,
            ringtoneID: ringtoneID
        )
        if let backup = previousSession?.separateBackupID { cancelSeparateBackup(backup, for: alarmID) }
        if alarm.hasArmedEdit { session.separateBackupID = UUID() }
        wakeCheckSessions[alarmID] = session
        persistence.saveWakeCheckSessions(wakeCheckSessions)

        // Lifecycle state (.awaitingWakeCheck) was already persisted by the
        // state machine's `.persist` effect before this session starts.

        // Schedule notification
        guard isCurrentWakeCheckSession(alarmID: alarmID, cycle: newCycle) else { return }
        await wakeCheckNotificationService.scheduleWakeCheckNotification(
            alarmID: alarmID,
            cycle: newCycle,
            triggerDate: checkAt,
            shouldSchedule: { [weak self] in
                self?.isCurrentWakeCheckSession(alarmID: alarmID, cycle: newCycle) ?? false
            }
        )
        compensateWakeCheckStartupIfAlarmWasDeleted(alarmID: alarmID, notificationID: notificationID)
        guard isCurrentWakeCheckSession(alarmID: alarmID, cycle: newCycle) else {
            // The session moved on while the add was in flight; the pre-write
            // check inside the service cannot see a removal that lands during
            // the add itself, so drop the possibly-registered notification.
            wakeCheckNotificationService.cancelNotification(id: notificationID)
            return
        }

        // A one-time edit already armed by Stop must survive the entire check.
        let backupID = session.backupID
        let config = AlarmSchedulingRequest.makeWakeCheckBackupConfiguration(
            for: alarm,
            deadlineAt: deadlineAt,
            resolvedSettings: settings,
            ringtoneID: ringtoneID
        )
        guard isCurrentWakeCheckSession(alarmID: alarmID, cycle: newCycle) else { return }
        // Stop may already have restored the regular registration under this ID.
        try? alarmManager.stop(id: backupID)
        cancelRegistration(id: backupID, reason: "wake-check-backup")
        recordAlertReference(
            alarmKitID: backupID,
            expectedFireDate: deadlineAt,
            ringtoneID: ringtoneID,
            parentAlarmID: alarm.id
        )
        let written: Void? = try? await scheduleParent(
            id: backupID, configuration: config, reason: "wake-check-backup", at: deadlineAt.ISO8601Format()
        )
        compensateWakeCheckStartupIfAlarmWasDeleted(alarmID: alarmID, notificationID: notificationID)
        if let backup = session.separateBackupID {
            if persistence.loadWakeCheckSessions()[alarmID]?.separateBackupID != backup {
                cancelSeparateBackup(backup, for: alarmID)
            }
        } else if !isCurrentWakeCheckSession(alarmID: alarmID, cycle: newCycle) {
            await reconcileLateWrite(alarmID: alarmID, reason: "late-backup", writeFailed: written == nil)
        }
    }

    private func wantedRegistration(for id: UUID, previous: AlarmSchedulingRequest?) -> AlarmSchedulingRequest? {
        guard let index = alarms.firstIndex(where: { $0.id == id }) else { return nil }
        let alarm = alarms[index]
        if let session = wakeCheckSessions[id], session.backupID == id, session.deadlineAt > .now {
            let settings = resolvedSettingsForAlarm(alarm)
            let tone = currentRingtoneID(for: alarm, settings: settings, preferredID: session.ringtoneID)
            return .makeWakeCheckBackupConfiguration(
                for: alarm, deadlineAt: session.deadlineAt, resolvedSettings: settings, ringtoneID: tone
            )
        }
        guard !alarm.isFullyDisabled else { return nil }
        if let override = alarm.activeOverride {
            guard isExhausted(override) else { return nil }
            retireOverride(at: index)
            for bridge in override.bridgeAlarmIDs {
                try? alarmManager.stop(id: bridge)
                cancelRegistration(id: bridge, reason: nil)
            }
        }
        let current = alarms[index]
        guard current.isEnabled else { return nil }
        let schedule = AlarmSchedule.runtimeSchedule(for: current)
        if let previous, case .primary(_, _, _, _, let tone?) = previous {
            let request = makeConfiguration(for: current, schedule: schedule, ringtoneID: tone)
            if request.matchesParentRegistration(previous) { return request }
        }
        return makeConfiguration(for: current, schedule: schedule, ringtoneID: nextRingtoneID(for: current))
    }

    private func writeRegistration(_ request: AlarmSchedulingRequest, id: UUID, reason: String) async -> Bool {
        let at: String
        switch request {
        case .primary(let alarm, _, _, _, let tone?):
            recordAlertReference(alarmKitID: id, for: alarm, parentAlarmID: id, ringtoneID: tone)
            at = alarm.trigger.diagnosticTime
        case .wakeCheckBackup(_, let deadline, _, let tone?):
            recordAlertReference(alarmKitID: id, expectedFireDate: deadline, ringtoneID: tone, parentAlarmID: id)
            at = deadline.ISO8601Format()
        default:
            return false
        }
        do {
            try await scheduleParent(id: id, configuration: request, reason: reason, at: at)
            return true
        } catch {
            return false
        }
    }

    // Stop and the backup both reuse the parent ID. Completion can claim it
    // during any write, including the write that repairs an earlier race.
    private func reconcileLateWrite(
        alarmID id: UUID, reason: String, writeFailed: Bool = false, written: AlarmSchedulingRequest? = nil
    ) async {
        var wanted = wantedRegistration(for: id, previous: written)
        if let written, wanted?.matchesParentRegistration(written) == true {
            if case .primary(_, _, _, _, let tone?) = written {
                persistLastScheduledRingtoneID(tone, for: id)
            }
            return
        }
        var failed = writeFailed
        var unchanged = false
        for _ in 0..<3 {
            guard let request = wanted else { break }
            if failed {
                // A duplicate-ID rejection leaves the concurrent write intact.
                // Retry without canceling it, and only in a slot that is empty or,
                // if the read fails too, for a request that nothing has replaced.
                let entries = try? alarmManager.alarms
                guard entries.map({ !$0.contains { $0.id == id } }) ?? unchanged else { return }
            } else {
                if case .wakeCheckBackup(_, let deadline, _, _) = request,
                   (try? alarmManager.alarms.first { $0.id == id }?.schedule) == AlarmSchedule.fixed(deadline) { return }
                try? alarmManager.stop(id: id)
                cancelRegistration(id: id, reason: reason)
            }

            failed = !(await writeRegistration(request, id: id, reason: reason))
            wanted = wantedRegistration(for: id, previous: request)
            unchanged = wanted?.matchesParentRegistration(request) == true
            if !failed, unchanged {
                if case .primary(_, _, _, _, let tone?) = request {
                    persistLastScheduledRingtoneID(tone, for: id)
                }
                return
            }
        }
        if wanted == nil {
            try? alarmManager.stop(id: id)
            cancelRegistration(id: id, reason: reason)
            if !alarms.contains(where: { $0.id == id }) {
                alertReferenceStore.clear(alarmKitID: id)
                LastRingtoneStore.clear(forAlarm: id, defaults: defaults)
            }
        }
    }

    // MARK: - Internal Scheduling (unified code path)

    /// Replace a parent in its shared slot. Keep each bridge until its replacement succeeds.
    func forceRescheduleAlarm(_ alarm: UserAlarm) async {
        load()
        guard let index = alarms.firstIndex(where: { $0.id == alarm.id }) else { return }
        var current = alarms[index]
        guard !current.isFullyDisabled, !current.isPaused else { return }
        var retained = [UUID]()
        let running = isRunning(current) { retained.append($0) }
        let rebuild = current.activeOverride != nil && current.isRepeating && !current.changedWhileRunning
        // A settings change can wait while AlarmKit cannot confirm that the last observed ring is over.
        var observedRing = false
        if !running, case .alerting(let id) = runtimePhases[current.id] {
            observedRing = (try? alarmManager.alarms)?.contains { $0.id == id && $0.state == .alerting } != false
        }
        if observedRing || (running && !rebuild && !current.hasArmedEdit) {
            if current.isRepeating && current.activeOverride == nil && !current.changedWhileRunning
                && wakeCheckSessions[current.id] == nil {
                alarms[index].changedWhileRunning = true
                saveAlarms()
            }
            return
        }
        let bridges = Set(alarm.activeOverride?.bridgeAlarmIDs ?? [])
            .union(current.activeOverride?.bridgeAlarmIDs ?? [])
        if !running {
            current.changedWhileRunning = false
            if !current.isNap { current.snoozeCount = 0 }
        }
        if rebuild, let override = current.activeOverride {
            let covered = Set(retained.compactMap { alertReferenceStore.reference(alarmKitID: $0)?.expectedFireDate })
            let dates = BridgeDateCalculator.rebuiltBridgeDates(
                hour: current.hour, minute: current.minute, repeatDays: current.repeatDays,
                override: override, nextTriggerOverrideDate: current.nextTriggerOverrideDate,
                referenceDate: .now
            ).filter { !covered.contains($0) }
            let previous = override.bridgeAlarmIDs.filter { !retained.contains($0) }
            var slots = dates.map { date in
                previous.last { alertReferenceStore.reference(alarmKitID: $0)?.expectedFireDate == date }
            }
            let obsolete = bridges.subtracting(retained + slots.compactMap { $0 })
            for id in obsolete.subtracting(persistence.loadPendingDisarmAlarmIDs()) {
                if !cancelAuxiliaryRegistration(id: id, replacingBridge: true) { retained.append(id) }
            }
            alarms[index] = current
            var owner = index
            for (position, date) in dates.enumerated() {
                let old = slots[position], id = UUID()
                alarms[owner].activeOverride?.bridgeAlarmIDs = retained + slots.compactMap { $0 } + [id]
                saveAlarms()
                let written = await scheduleBridges([id], dates: [date], parentID: current.id)
                load()
                guard let after = alarms.firstIndex(where: { $0.id == current.id }),
                      alarms[after].activeOverride?.bridgeAlarmIDs.contains(id) == true else {
                    cancelReplacedBridges([id])
                    return
                }
                // Stop or Snooze can claim the old ID while the new write suspends.
                owner = after
                let claimed = old.map { persistence.loadPendingDisarmAlarmIDs().contains($0)
                    || alertReferenceStore.reference(alarmKitID: $0)?.isSnooze == true } ?? false
                if written, !claimed, old.map({ cancelAuxiliaryRegistration(id: $0, replacingBridge: true) }) ?? true {
                    slots[position] = id
                } else if !cancelAuxiliaryRegistration(id: id, replacingBridge: true) {
                    slots.append(id) // Recovery scans in reverse and keeps the newest registration.
                }
                alarms[owner].activeOverride?.bridgeAlarmIDs = retained + slots.compactMap { $0 }
                saveAlarms()
            }
            rebuildRuntimePhases(repairBridges: false, keepIfUnreadable: true)
        } else {
            cancelReplacedBridges(bridges.subtracting(retained))
            current.activeOverride = nil
            current.nextTriggerOverrideDate = nil
            if current != alarms[index] {
                alarms[index] = current
                saveAlarms()
            }
            let alarm = current
            let runtimeSchedule = AlarmSchedule.runtimeSchedule(for: alarm)
            let ringtoneID = nextRingtoneID(for: alarm)
            let config = makeConfiguration(
                for: alarm,
                schedule: runtimeSchedule,
                ringtoneID: ringtoneID
            )
            let reference = recordAlertReference(
                alarmKitID: alarm.id,
                for: alarm,
                parentAlarmID: alarm.id,
                ringtoneID: ringtoneID
            )
            for attempt in 0...1 {
                try? alarmManager.stop(id: alarm.id)
                let replaced = cancelRegistration(id: alarm.id, reason: nil)
                do {
                    try await scheduleParent(
                        id: alarm.id, configuration: config, reason: attempt == 0 ? "settings-changed" : "settings-retry",
                        at: alarm.trigger.diagnosticTime, replaced: attempt == 0 ? replaced : nil
                    )
                    await reconcileLateWrite(alarmID: alarm.id, reason: "settings-changed", written: config)
                    return
                } catch {
                    // A snooze or another replacement can claim the shared ID during the write.
                    guard alertReferenceStore.reference(alarmKitID: alarm.id) == reference else { return }
                    if attempt == 0, wantedRegistration(for: alarm.id, previous: config)?.matchesParentRegistration(config) == true {
                        continue
                    }
                    alertReferenceStore.clear(alarmKitID: alarm.id)
                    Self.logger.error("Force reschedule failed for \(alarm.id): \((error as NSError).domain):\((error as NSError).code)")
                    return
                }
            }
        }
    }

    @discardableResult
    private func cancelRegistration(id: UUID, reason: String?) -> Result<Void, Error> {
        do {
            try alarmManager.cancelAndRefreshWidget(id: id)
            if let reason { IntentDiagnostics.alarm(.cancel, id: id, reason: reason, defaults: defaults) }
            return .success(())
        } catch {
            if let reason { IntentDiagnostics.alarm(.cancel, id: id, reason: reason, error: error, defaults: defaults) }
            return .failure(error)
        }
    }

    private func scheduleParent(
        id: UUID, configuration: AlarmSchedulingRequest, reason: String, at: String,
        replaced: Result<Void, Error>? = nil
    ) async throws {
        func logSchedule(error: Error? = nil) {
            // Only settings changes combine a cancel and a schedule in one entry.
            if let replaced {
                func resultKey(_ error: Error?) -> String {
                    guard let error = error as NSError? else { return "ok" }
                    return "\(error.domain):\(error.code)"
                }
                let cancelResult: String = switch replaced {
                case .success: "ok"
                case .failure(let failure): resultKey(failure)
                }
                let outcome = (resultKey(error), cancelResult)
                let now = ContinuousClock.now
                if let last = lastSettingsLog[id], last.outcome == outcome, now - last.instant < .seconds(60) { return }
                lastSettingsLog[id] = (outcome, now)
            }
            IntentDiagnostics.alarm(
                .schedule, id: id, reason: reason, at: at, error: error, replaced: replaced, defaults: defaults
            )
        }

        do {
            try await alarmManager.scheduleAndRefreshWidget(id: id, configuration: configuration)
            logSchedule()
        } catch {
            logSchedule(error: error)
            throw error
        }
    }

    private func scheduleAlarm(_ alarm: UserAlarm, reason: String) async {
        guard !alarm.isFullyDisabled else { return }
        if alarm.activeOverride != nil {
            Self.logger.warning("Skipping canonical schedule for \(alarm.id) because override is still active")
            return
        }

        let runtimeSchedule = AlarmSchedule.runtimeSchedule(for: alarm)
        let ringtoneID = nextRingtoneID(for: alarm)
        let config = makeConfiguration(
            for: alarm,
            schedule: runtimeSchedule,
            ringtoneID: ringtoneID
        )

        if !(await writeRegistration(config, id: alarm.id, reason: reason)) {
            guard wantedRegistration(for: alarm.id, previous: config)?.matchesParentRegistration(config) == true else {
                await reconcileLateWrite(alarmID: alarm.id, reason: reason, writeFailed: true)
                return
            }
            try? alarmManager.stop(id: alarm.id)
            cancelRegistration(id: alarm.id, reason: "schedule-retry")
            guard await writeRegistration(config, id: alarm.id, reason: "schedule-retry") else { return }
        }
        await reconcileLateWrite(alarmID: alarm.id, reason: reason, written: config)
    }

    private func clearOverrideAndRestore(alarmIndex index: Int, fromWidget: Bool = false, now: Date = .now) async {
        let alarm = alarms[index]
        let bridgeIDs = Set(alarm.activeOverride?.bridgeAlarmIDs ?? [])
        var retained = [UUID]()
        let running = !fromWidget && isRunning(alarm) { retained.append($0) }
        alarms[index].changedWhileRunning = running
        if await leaveOutTodayIfNeeded(at: index, now: now) { return }
        alarms[index].activeOverride?.bridgeAlarmIDs = retained
        if retained.isEmpty { alarms[index].activeOverride = nil }
        alarms[index].nextTriggerOverrideDate = nil
        alarms[index].isEnabled = true
        if !running {
            alarms[index].snoozeCount = 0
            alarms[index].lifecycleState = .scheduled
        }
        alarms[index].updatedAt = .now
        alarms = sortAlarms(alarms)
        saveAlarms()

        if running {
            cancelReplacedBridges(bridgeIDs.subtracting(retained))
            return
        }
        await process(event: .overrideRestored(bridgeAlarmIDs: bridgeIDs), for: alarm.id)
    }

    // A bridge ID belongs to one override. A replacement always gets new IDs.
    private func keepBridge(_ id: UUID, parentID: UUID, reference: AlertReference) -> Bool {
        if let alarm = alarms.first(where: { $0.id == parentID }),
           alarm.activeOverride?.bridgeAlarmIDs.contains(id) == true { return true }
        try? alarmManager.stop(id: id)
        try? alarmManager.cancelAndRefreshWidget(id: id)
        if alertReferenceStore.reference(alarmKitID: id) == reference {
            alertReferenceStore.clear(alarmKitID: id)
        }
        return false
    }

    @discardableResult
    private func scheduleBridges(_ ids: [UUID], dates: [Date], parentID: UUID) async -> Bool {
        var success = true
        for (id, date) in zip(ids, dates) {
            guard var parent = alarms.first(where: { $0.id == parentID }) else { return false }
            parent.snoozeCount = 0
            let tone = nextRingtoneID(for: parent)
            let config = AlarmSchedulingRequest.makeBridgeConfiguration(
                for: parent, bridgeID: id, schedule: .fixed(date),
                defaultSharedSettings: resolvedDefaultsForAlarm(parent), ringtoneID: tone
            )
            for attempt in 1...2 {
                let reference = recordAlertReference(
                    alarmKitID: id, expectedFireDate: date, ringtoneID: tone, parentAlarmID: parentID
                )
                do {
                    try await alarmManager.scheduleAndRefreshWidget(id: id, configuration: config)
                    guard keepBridge(id, parentID: parentID, reference: reference) else { return false }
                    persistLastScheduledRingtoneID(tone, for: parentID)
                    break
                } catch {
                    guard keepBridge(id, parentID: parentID, reference: reference) else { return false }
                    if attempt == 1 {
                        Self.logger.warning("Bridge schedule failed for \(id), retrying: \((error as NSError).domain):\((error as NSError).code)")
                        try? alarmManager.stop(id: id)
                        try? alarmManager.cancelAndRefreshWidget(id: id)
                    } else {
                        success = false
                        if alertReferenceStore.reference(alarmKitID: id) == reference {
                            alertReferenceStore.clear(alarmKitID: id)
                        }
                        Self.logger.error("Bridge retry failed for \(id): \((error as NSError).domain):\((error as NSError).code)")
                    }
                }
            }
        }
        return success
    }

    private func makeConfiguration(
        for alarm: UserAlarm,
        schedule: AlarmSchedule,
        ringtoneID: String
    ) -> AlarmSchedulingRequest {
        AlarmSchedulingRequest.makeConfiguration(
            for: alarm,
            schedule: schedule,
            defaultSharedSettings: resolvedDefaultsForAlarm(alarm),
            ringtoneID: ringtoneID
        )
    }

    private func nextRingtoneID(for alarm: UserAlarm) -> String {
        let settings = resolvedSettingsForAlarm(alarm)
        return RingtoneCatalog.randomSelectionID(
            from: settings.selectedRingtoneIDs,
            excluding: LastRingtoneStore.lastRingtoneID(forAlarm: alarm.id, defaults: defaults)
        )
    }

    private func currentRingtoneID(
        for alarm: UserAlarm,
        settings: SharedAlarmSettings,
        preferredID: String? = nil
    ) -> String {
        RingtoneCatalog.resolve(
            preferredID
                ?? LastRingtoneStore.lastRingtoneID(forAlarm: alarm.id, defaults: defaults)
                ?? settings.ringtoneID
        ).id
    }

    private func persistLastScheduledRingtoneID(_ ringtoneID: String, for alarmID: UUID) {
        LastRingtoneStore.set(ringtoneID, forAlarm: alarmID, defaults: defaults)
    }

    /// Returns the effective default settings for the given alarm.
    /// Nap alarms use nap-specific defaults (if configured), others use global defaults.
    private func resolvedDefaultsForAlarm(_ alarm: UserAlarm) -> SharedAlarmSettings {
        alarm.isNap ? resolvedNapDefaults : defaultSharedSettings
    }

    /// Returns the fully resolved settings for the given alarm (custom or cascaded defaults).
    private func resolvedSettingsForAlarm(_ alarm: UserAlarm) -> SharedAlarmSettings {
        alarm.resolvedSharedSettings(defaults: resolvedDefaultsForAlarm(alarm))
    }

    @discardableResult
    private func recordAlertReference(
        alarmKitID: UUID,
        expectedFireDate: Date,
        ringtoneID: String,
        parentAlarmID: UUID
    ) -> AlertReference {
        let reference = AlertReference(
            expectedFireDate: expectedFireDate,
            ringtoneID: RingtoneCatalog.resolve(ringtoneID).id,
            parentAlarmID: parentAlarmID
        )
        alertReferenceStore.record(reference, alarmKitID: alarmKitID)
        return reference
    }

    @discardableResult
    private func recordAlertReference(
        alarmKitID: UUID,
        for alarm: UserAlarm,
        parentAlarmID: UUID,
        ringtoneID: String
    ) -> AlertReference {
        // Schedule may proceed even when recurrence math cannot yield a date;
        // write a conservative reference so every registration still has a parent mapping.
        let expectedFireDate = nextExpectedFireDate(for: alarm) ?? .now
        return recordAlertReference(
            alarmKitID: alarmKitID,
            expectedFireDate: expectedFireDate,
            ringtoneID: ringtoneID,
            parentAlarmID: parentAlarmID
        )
    }

    private func nextExpectedFireDate(for alarm: UserAlarm) -> Date? {
        if case .fixed(let date) = alarm.trigger {
            return date
        }

        let calendar = Calendar.autoupdatingCurrent
        if alarm.repeatDays.isEmpty {
            return alarm.nextOneTimeDate(after: .now)
        }

        return alarm.repeatDays.compactMap { day in
            var weekdayComponents = DateComponents(hour: alarm.hour, minute: alarm.minute, second: 0)
            weekdayComponents.weekday = day.rawValue
            return calendar.nextDate(
                after: .now,
                matching: weekdayComponents,
                matchingPolicy: .nextTime,
                repeatedTimePolicy: .first,
                direction: .forward
            )
        }.min()
    }

    // MARK: - Bridge Alarm Resolution

    /// Resolves from the loaded model first, then from a schedule-time registry
    /// entry whose parent still exists in that same model snapshot.
    func resolveParentAlarm(for alarmKitID: UUID) -> (alarm: AlarmDefinition, index: Int)? {
        if let index = alarms.firstIndex(where: { $0.id == alarmKitID }) {
            return (alarms[index], index)
        }
        if let index = alarms.firstIndex(where: { $0.activeOverride?.bridgeAlarmIDs.contains(alarmKitID) == true }) {
            return (alarms[index], index)
        }
        if let parentAlarmID = alertReferenceStore.reference(alarmKitID: alarmKitID)?.parentAlarmID,
           let index = alarms.firstIndex(where: { $0.id == parentAlarmID }) {
            return (alarms[index], index)
        }
        return nil
    }

    // MARK: - State Machine

    /// Routes a state-changing event through AlarmStateMachine and executes
    /// the returned side effects. This keeps transitions explicit and testable.
    func process(event: AlarmEvent, for alarmID: UUID, reason: String? = nil) async {
        guard let alarm = alarms.first(where: { $0.id == alarmID }) else { return }

        let currentPhase = runtimePhases[alarmID] ?? .idle
        let settings = resolvedSettingsForAlarm(alarm)

        let result = AlarmStateMachine.transition(
            current: currentPhase,
            event: event,
            alarm: alarm,
            resolvedSettings: settings
        )

        runtimePhases[alarmID] = result.phase

        // Effects that follow a `.persist` must see the updated alarm (e.g. a
        // reset snooze count when the re-arm configuration is built).
        var effectAlarm = alarm
        for effect in result.effects {
            await executeSideEffect(effect, for: effectAlarm, reason: reason ?? event.diagnosticReason)
            if case .persist(let updated) = effect {
                effectAlarm = updated
            }
        }
    }

    private func executeSideEffect(_ effect: SchedulingSideEffect, for alarm: AlarmDefinition, reason: String) async {
        switch effect {
        case .scheduleAlarmKit:
            await scheduleAlarm(alarm, reason: reason)
        case .cancelAlarmKit(let ids):
            for id in ids {
                try? alarmManager.stop(id: id)
                cancelRegistration(id: id, reason: id == alarm.id ? reason : nil)
            }
        case .deleteAlarm(let id):
            alarms.removeAll { $0.id == id }
            runtimePhases.removeValue(forKey: id)
            remoteStates.removeValue(forKey: id)
            LastRingStore.clear(for: id, defaults: defaults)
            LastRingtoneStore.clear(forAlarm: id, defaults: defaults)
            saveAlarms()
            IntentDiagnostics.alarm(.delete, id: id, reason: reason, defaults: defaults)
        case .persist(let updatedAlarm):
            if let index = alarms.firstIndex(where: { $0.id == updatedAlarm.id }) {
                alarms[index] = updatedAlarm
                saveAlarms()
            }
        }
    }

    // Builds 114 through 116 wrote the fire date without marking the snooze.
    private var needsSnoozeMigration = true

    private func restoreLegacySnoozeMarks(_ registrations: [ScheduledAlarm]?) {
        guard needsSnoozeMigration, let registrations else { return }
        needsSnoozeMigration = false
        let now = Date.now
        for alarm in alarms where alarm.snoozeCount > 0 && !alarm.isNap {
            let bridges = alarm.activeOverride?.bridgeAlarmIDs ?? []
            for entry in registrations where entry.id == alarm.id || bridges.contains(entry.id) {
                guard var ref = alertReferenceStore.reference(alarmKitID: entry.id),
                      AlarmRunningState.isLegacySnooze(entry, alarm: alarm, reference: ref,
                                                       session: wakeCheckSessions[alarm.id], now: now) else { continue }
                ref.isSnooze = true
                alertReferenceStore.record(ref, alarmKitID: entry.id)
            }
        }
    }

    func rebuildRuntimePhases() { rebuildRuntimePhases(repairBridges: false) }

    @discardableResult
    private func rebuildRuntimePhases(repairBridges: Bool, keepIfUnreadable: Bool = false) -> [ScheduledAlarm]? {
        let runtimeAlarms = try? alarmManager.alarms
        // A settings pass must not forget the observed ring of another alarm.
        if keepIfUnreadable && runtimeAlarms == nil { return nil }
        restoreLegacySnoozeMarks(runtimeAlarms)
        let runtimeByID = Dictionary(uniqueKeysWithValues: (runtimeAlarms ?? []).map { ($0.id, $0) })
        if runtimeAlarms == nil { runtimePhases = [:] }
        let pendingDisarmIDs = persistence.loadPendingDisarmAlarmIDs()

        var needsSave = false

        alarmLoop: for index in alarms.indices {
            var alarm = alarms[index]
            // A settings write can leave both IDs registered if the app exits before cancellation.
            if repairBridges, let ids = alarm.activeOverride?.bridgeAlarmIDs {
                var seen = Set<Date>()
                for id in ids.reversed() {
                    guard let entry = runtimeByID[id], entry.state == .scheduled,
                          case .fixed(let date) = entry.schedule, !pendingDisarmIDs.contains(id),
                          alertReferenceStore.reference(alarmKitID: id)?.isSnooze != true,
                          !seen.insert(date).inserted, cancelAuxiliaryRegistration(id: id) else { continue }
                    alarm.activeOverride?.bridgeAlarmIDs.removeAll { $0 == id }
                    alarms[index] = alarm
                    needsSave = true
                }
            }
            // Persisted lifecycle state takes priority for post-alerting phases.
            // AlarmKit may still report .alerting briefly after StopIntent runs.
            let pending = pendingDisarmIDs.first { resolveParentAlarm(for: $0)?.alarm.id == alarm.id }
            if alarm.lifecycleState == .awaitingDisarmChallenge || pending != nil {
                runtimePhases[alarm.id] = .awaitingDisarmChallenge(alarmKitID: pending ?? alarm.id)
            } else if wakeCheckSessions[alarm.id] != nil && (runtimeAlarms == nil || alarm.lifecycleState == .awaitingWakeCheck) {
                runtimePhases[alarm.id] = .awaitingWakeCheck
                continue alarmLoop
            } else {
                guard runtimeAlarms != nil else { continue }
                if alarm.lifecycleState == .awaitingWakeCheck {
                    alarm.lifecycleState = .scheduled
                    alarms[index] = alarm
                    needsSave = true
                }

                if let override = alarm.activeOverride {
                // Override-active alarms: check bridge IDs in AlarmKit
                // The canonical alarm.id is NOT in AlarmKit when an override is active —
                // only bridge IDs are registered.
                for bridgeID in override.bridgeAlarmIDs {
                    if let bridgeRuntime = runtimeByID[bridgeID] {
                        switch bridgeRuntime.state {
                        case .alerting:
                            runtimePhases[alarm.id] = .alerting(alarmKitID: bridgeID)
                            continue alarmLoop
                        case .paused:
                            runtimePhases[alarm.id] = .snoozed(alarmKitID: bridgeID)
                            continue alarmLoop
                        case .scheduled, .countdown:
                            break  // bridge is alive, will be collected below
                        case .unknown:
                            break
                        }
                    }
                }

                // No bridge in active lifecycle — set to overrideActive with live bridge IDs
                let liveBridgeIDs = Set(override.bridgeAlarmIDs.filter { runtimeByID[$0] != nil })
                runtimePhases[alarm.id] = .overrideActive(bridgeAlarmIDs: liveBridgeIDs)
                continue alarmLoop
                } else if let runtime = runtimeByID[alarm.id] {
                switch runtime.state {
                case .alerting:
                    runtimePhases[alarm.id] = .alerting(alarmKitID: alarm.id)
                case .scheduled, .countdown:
                    if alertReferenceStore.reference(alarmKitID: alarm.id)?.isPendingSnooze(at: .now) == true {
                        runtimePhases[alarm.id] = .snoozed(alarmKitID: alarm.id)
                    } else {
                        runtimePhases[alarm.id] = .scheduled(alarmKitIDs: [alarm.id])
                    }
                case .paused:
                    runtimePhases[alarm.id] = .snoozed(alarmKitID: alarm.id)
                case .unknown:
                    runtimePhases[alarm.id] = .idle
                }
                } else if alarm.isEnabled {
                    runtimePhases[alarm.id] = .idle
                } else {
                    runtimePhases[alarm.id] = .idle
                }
            }
        }

        if needsSave {
            saveAlarms()
        }
        return runtimeAlarms
    }

    // MARK: - Observe AlarmKit Updates

    private func observeAlarmUpdates() {
        guard let alarmUpdates = alarmManager.alarmUpdatesForStore() else { return }
        alarmUpdatesTask = Task { [weak self] in
            guard let self else { return }
            for await incoming in alarmUpdates {
                guard !Task.isCancelled else { return }
                WidgetSnapshotPublisher.installed?.refresh()
                await self.applyRemoteAlarms(incoming)
            }
        }
    }

    private func applyRemoteAlarms(_ incoming: [ScheduledAlarm]) async {
        // Intents write the truth to persistence. We just reload and sync.
        let persistedAlarms = persistence.loadUserAlarms()
        wakeCheckSessions = persistence.loadWakeCheckSessions()

        // Update remote states for UI
        let remoteByID = Dictionary(uniqueKeysWithValues: incoming.map { ($0.id, $0) })
        var newRemoteStates: [UUID: ScheduledAlarm.State] = [:]
        for (id, alarm) in remoteByID {
            newRemoteStates[id] = alarm.state
        }
        remoteStates = newRemoteStates

        // Pure reload — no cleanup, no deletion, no races with intents.
        load(persistedAlarms)
        restoreLegacySnoozeMarks(incoming)
        for entry in incoming where entry.state == .alerting {
            if let parent = resolveParentAlarm(for: entry.id)?.alarm {
                AlarmIntentLifecycle.recordRing(
                    entry.id, for: parent, alarmManager: alarmManager, defaults: defaults, registrations: incoming
                )
                AlarmIntentLifecycle.removeMissedCheckNotification(
                    for: parent.id, persistence: persistence, remove: wakeCheckNotificationService.cancelNotification
                )
            }
        }

        let registrations = rebuildRuntimePhases(repairBridges: false)
        sweepStaleBackstops()

        await reconcileOverrides(registrations: registrations)

        // Process any pending wake-check confirmation UI
        processPendingWakeCheckConfirmations()

        // Process any pending disarm challenges
        await processPendingDisarmChallenges()
    }

    private func reconcileOverrides(registrations: [ScheduledAlarm]?) async {
        // Use the phase read before any override restoration suspends.
        refreshPendingOffStates(registrations: registrations, finish: true)
        let now = Date.now
        let alarmIDs = alarms.map(\.id)

        for alarmID in alarmIDs {
            guard let index = alarms.firstIndex(where: { $0.id == alarmID }) else { continue }
            let alarm = alarms[index]
            guard !alarm.isFullyDisabled, let override = alarm.activeOverride else { continue }
            guard now > override.restoreAnchorDate else { continue }

            await restoreOverride(at: index, alarm: alarm, override: override)
        }
    }

    private func isExhausted(_ override: OverrideState) -> Bool {
        override.isExhausted(at: .now, registrations: try? alarmManager.alarms) {
            alertReferenceStore.reference(alarmKitID: $0)?.expectedFireDate
        }
    }

    private func restoreExhaustedOverride(for id: UUID) async {
        guard case .overrideActive = runtimePhases[id],
              let index = alarms.firstIndex(where: { $0.id == id }),
              let override = alarms[index].activeOverride, isExhausted(override) else { return }
        await restoreOverride(at: index, alarm: alarms[index], override: override)
    }

    private func retireOverride(at index: Int) {
        let alarm = alarms[index]
        alarms[index].activeOverride = nil
        alarms[index].nextTriggerOverrideDate = nil
        if alarm.isSkippingNext {
            alarms[index].isEnabled = true
        }
        if case .awaitingDisarmChallenge = runtimePhases[alarm.id] {
            alarms[index].lifecycleState = .awaitingDisarmChallenge
        } else {
            alarms[index].lifecycleState = .scheduled
        }
        alarms[index].changedWhileRunning = false
        alarms[index].snoozeCount = 0
        alarms[index].updatedAt = .now
        saveAlarms()
    }

    private func restoreOverride(at index: Int, alarm: UserAlarm, override: OverrideState) async {
        // Stop or Snooze can arrive after AlarmKit stops reporting the fired bridge.
        let now = environment.now()
        guard !override.bridgeAlarmIDs.contains(where: { id in
            alertReferenceStore.reference(alarmKitID: id)?.isRecentlyDue(at: now) == true
        }) else {
            // An exhausted edit has no future bridges. Restore the weekly ring
            // now, even if the app gets no further updates before tomorrow.
            if alarm.isRepeating, hasResumedBridge(alarm), isExhausted(override),
               let entries = try? alarmManager.alarms, !entries.contains(where: { $0.id == alarm.id }),
               !isRunning(alarm, registrations: entries) {
                await resumeParent(for: alarm.id)
            }
            return
        }
        guard !alarm.isFullyDisabled, !isRunning(alarm) else { return }
        retireOverride(at: index)
        // Cancels remaining bridges and re-registers the canonical schedule.
        await process(
            event: .overrideRestored(bridgeAlarmIDs: Set(override.bridgeAlarmIDs)),
            for: alarm.id
        )
        // Stop can retire another override while the registration is in flight.
        // Each change was already saved before scheduling.
        load()
    }

    // cleanupStaleAlarms removed — every alarm that fires goes through
    // StopIntent → pendingDisarm → completeDisarmChallenge → state machine,
    // which handles deletion/re-arm. No cleanup needed on the hot path.

    private func sweepStaleBackstops(registrationsKnown: Bool = true) {
        let pendingDisarmIDs = persistence.loadPendingDisarmAlarmIDs()

        for (parentID, backstopID) in BackstopSlotStore.allSlots(defaults: defaults) {
            let parentExists = alarms.contains { $0.id == parentID }
            let hasPendingDisarm = pendingDisarmIDs.contains { pendingID in
                resolveParentAlarm(for: pendingID)?.alarm.id == parentID
            }
            let hasDisarmPresentation = disarmPresentation?.id == parentID
            let hasWakeCheckSession = wakeCheckSessions[parentID] != nil
            let shouldKeep = parentExists && (hasPendingDisarm || hasDisarmPresentation || hasWakeCheckSession)

            guard !shouldKeep else { continue }

            guard cancelAuxiliaryRegistration(id: backstopID) else { continue }
            if BackstopSlotStore.backstopID(forParent: parentID, defaults: defaults) == backstopID {
                BackstopSlotStore.clear(forParent: parentID, defaults: defaults)
            }
            IntentDiagnostics.log("AlarmStore backstop swept parent=\(parentID.uuidString) id=\(backstopID.uuidString)", defaults: defaults)
        }

        // An unreadable registration list cannot prove that a bridge is gone.
        guard registrationsKnown else { return }
        let activeIDs = Set(alarms.map(\.id)).union(pendingDisarmIDs)
            .union(alarms.flatMap { $0.activeOverride?.bridgeAlarmIDs ?? [] })
            .union(BackstopSlotStore.allSlots(defaults: defaults).values)
        alertReferenceStore.sweep(
            // Keep the owner of a bridge whose cancellation failed after
            // the model dropped it, including across relaunch.
            keeping: activeIDs.union(remoteStates.keys),
            existingParentAlarmIDs: Set(alarms.map(\.id))
        )
    }

    // MARK: - Wake-Up Check Helpers

    private func isCurrentWakeCheckSession(alarmID: UUID, cycle: Int) -> Bool {
        wakeCheckSessions[alarmID]?.cycle == cycle
    }

    private func cancelSeparateBackup(_ id: UUID, for parent: UUID) {
        guard !cancelAuxiliaryRegistration(id: id),
              BackstopSlotStore.backstopID(forParent: parent, defaults: defaults) == nil else { return }
        BackstopSlotStore.set(backstopID: id, forParent: parent, defaults: defaults)
    }

    private func cancelAuxiliaryRegistration(id: UUID, replacingBridge: Bool = false) -> Bool {
        func attempt() -> Bool {
            try? alarmManager.stop(id: id)
            let cancelled: Void? = try? alarmManager.cancelAndRefreshWidget(id: id)
            guard let runtime = try? alarmManager.alarms else {
                // Dropping the replacement after a successful cancel would lose both bridges.
                // Backstops keep their slot until a read confirms removal.
                return replacingBridge && cancelled != nil
            }
            return !runtime.contains { $0.id == id }
        }
        return attempt() || attempt()
    }

    private func compensateWakeCheckStartupIfAlarmWasDeleted(alarmID: UUID, notificationID: String) {
        guard !alarms.contains(where: { $0.id == alarmID }) else { return }
        wakeCheckNotificationService.cancelNotification(id: notificationID)
        try? alarmManager.stop(id: alarmID)
        cancelRegistration(id: alarmID, reason: "deleted-during-start")
        alertReferenceStore.clear(alarmKitID: alarmID)
    }

    private func loadWakeCheckSessionsFromPersistence() {
        wakeCheckSessions = persistence.loadWakeCheckSessions()

        // Move edits saved by earlier versions to the alarm before the next cycle.
        var cleaned = false
        for (id, session) in wakeCheckSessions where session.modifiedDuringSession {
            guard let index = alarms.firstIndex(where: { $0.id == id }) else { continue }
            if alarms[index].activeOverride == nil { alarms[index].changedWhileRunning = true }
            wakeCheckSessions[id]?.modifiedDuringSession = false
            cleaned = true
        }
        if cleaned { saveAlarms() }

        for (alarmID, session) in wakeCheckSessions {
            let alarmExists = alarms.contains { $0.id == alarmID }
            if !alarmExists {
                if let backup = session.separateBackupID { cancelSeparateBackup(backup, for: alarmID) }
                wakeCheckSessions.removeValue(forKey: alarmID)
                wakeCheckNotificationService.cancelNotification(id: session.notificationID)
                cleaned = true
            }
        }
        if cleaned {
            persistence.saveWakeCheckSessions(wakeCheckSessions)
        }
    }

    private func processPendingWakeCheckConfirmations() {
        guard isInteractivelyVisible else {
            if !loggedBlockedConfirmation, !persistence.loadPendingWakeUpCheckShowConfirmUIIDs().isEmpty {
                loggedBlockedConfirmation = true
                IntentDiagnostics.log("AlarmStore wake-check presentation blocked interactiveVisible=false", defaults: defaults)
            }
            return
        }
        loggedBlockedConfirmation = false

        // Drop requests that can no longer confirm their check, even behind an open confirmation.
        let storedIDs = persistence.loadPendingWakeUpCheckShowConfirmUIIDs()
        let pendingIDs = storedIDs.filter { id in
            guard let session = wakeCheckSessions[id] else { return false }
            return session.deadlineAt > .now && !hasOpenTasks(for: id)
        }
        if pendingIDs != storedIDs { persistence.savePendingWakeUpCheckShowConfirmUIIDs(pendingIDs) }

        guard wakeUpCheckConfirmationPresentation == nil else { return }
        guard let firstID = pendingIDs.first, let session = wakeCheckSessions[firstID] else { return }

        // Only show confirmation UI after the check delay has passed
        if session.checkAt > .now {
            // Schedule showing the UI when checkAt arrives. Cancel any earlier
            // pending presentation so repeated triggers don't stack sleeps.
            let delay = session.checkAt.timeIntervalSinceNow
            pendingWakeCheckUITask?.cancel()
            pendingWakeCheckUITask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(max(0.1, delay)))
                guard !Task.isCancelled else { return }
                self?.processPendingWakeCheckConfirmations()
            }
            return
        }

        wakeUpCheckConfirmationPresentation = WakeUpCheckConfirmationPresentation(id: firstID)
    }

    /// Shows the wake-check confirmation UI if there's an active session
    /// past its checkAt time, even if the user didn't tap the notification.
    private func showWakeCheckConfirmationIfNeeded() {
        guard isInteractivelyVisible else {
            let now = Date.now
            if !loggedBlockedDueCheck, wakeCheckSessions.values.contains(where: { $0.checkAt <= now && now < $0.deadlineAt }) {
                loggedBlockedDueCheck = true
                IntentDiagnostics.log("AlarmStore wake-check due presentation blocked interactiveVisible=false", defaults: defaults)
            }
            return
        }
        loggedBlockedDueCheck = false

        guard wakeUpCheckConfirmationPresentation == nil else { return }

        // Find any active session where checkAt has passed and deadline hasn't
        for (alarmID, session) in wakeCheckSessions {
            guard session.checkAt <= .now, session.deadlineAt > .now else { continue }
            guard alarms.contains(where: { $0.id == alarmID }) else { continue }
            guard !hasOpenTasks(for: alarmID) else { continue }

            wakeUpCheckConfirmationPresentation = WakeUpCheckConfirmationPresentation(id: alarmID)
            return
        }
    }

    // MARK: - Persistence Helpers

    private func insertAlarm(_ alarm: UserAlarm) throws {
        alarms.append(alarm)
        alarms = sortAlarms(alarms)
        guard saveAlarms() else {
            alarms.removeAll { $0.id == alarm.id }
            throw AlarmStoreError.scheduleFailed
        }
    }

    @discardableResult
    private func saveAlarms() -> Bool {
        guard alarms != lastLoadedAlarms else { return true }
        let previous = Dictionary(lastLoadedAlarms.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let removed = Set(previous.keys).subtracting(alarms.map(\.id))
        let changes = alarms.filter { previous[$0.id] != $0 }
        // Keep indices in callers stable. Never resurrect an intent-deleted nap.
        let saved = persistence.updateUserAlarms(onCorruption: .replaceWith(alarms)) { stored in
            stored.removeAll { removed.contains($0.id) }
            for alarm in changes {
                if let index = stored.firstIndex(where: { $0.id == alarm.id }) {
                    guard let old = previous[alarm.id] else { continue }
                    stored[index].applyChanges(from: old, to: alarm)
                } else if previous[alarm.id] == nil {
                    stored.append(alarm)
                }
            }
            stored = sortAlarms(stored)
        }
        if saved { lastLoadedAlarms = alarms }
        return saved
    }

    private func observeICloudSettingsIfNeeded() {
        guard
            let settingsBackupCoordinator,
            settingsBackupCoordinator.needsCloudObservation,
            iCloudSettingsObserver == nil
        else {
            return
        }

        iCloudSettingsObserver = NotificationCenter.default.addObserver(
            forName: NSUbiquitousKeyValueStore.didChangeExternallyNotification,
            object: settingsBackupCoordinator.notificationObject,
            queue: .main
        ) { [weak self] notification in
            let initialSyncCompleted = ICloudAlarmSettingsStore.isInitialSync(notification)
            Task { @MainActor [weak self] in
                self?.handleICloudSettingsChange(initialSyncCompleted: initialSyncCompleted)
            }
        }
    }

    private func handleICloudSettingsChange(initialSyncCompleted: Bool) {
        guard let settingsBackupCoordinator else {
            return
        }

        let restored = settingsBackupCoordinator.handleCloudChange(
            initialSyncCompleted: initialSyncCompleted
        )

        if restored {
            defaultSharedSettings = persistence.loadDefaultSharedSettings()
            napDefaultSharedSettings = persistence.loadNapDefaultSharedSettings()
            defaultNapDurationMinutes = persistence.loadDefaultNapDurationMinutes()
            pinAlarmVolumeEnabled = persistence.loadPinAlarmVolumeEnabled()
            restoredAlarmSettingsFromICloud = true
        }

        stopObservingICloudSettingsIfResolved()
    }

    private func backUpAlarmSettingsAfterLocalChange() {
        settingsBackupCoordinator?.localAlarmConfigurationDidChange()
        stopObservingICloudSettingsIfResolved()
    }

    private func stopObservingICloudSettingsIfResolved() {
        guard
            settingsBackupCoordinator?.needsCloudObservation != true,
            let iCloudSettingsObserver
        else {
            return
        }

        NotificationCenter.default.removeObserver(iCloudSettingsObserver)
        self.iCloudSettingsObserver = nil
    }

    private func sortAlarms(_ alarms: [UserAlarm]) -> [UserAlarm] {
        alarms.sorted(by: UserAlarm.orderedByTime)
    }
}
