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
    @Published var remoteStates: [UUID: ScheduledAlarm.State] = [:]
    @Published private(set) var restoredAlarmSettingsFromICloud: Bool

    @Published var disarmPresentation: DisarmPresentation?
    @Published var wakeUpCheckConfirmationPresentation: WakeUpCheckConfirmationPresentation?
    private(set) var wakeCheckSessions: [UUID: WakeCheckSession] = [:]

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
        rebuildRuntimePhases()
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

    private func load() {
        alarms = sortAlarms(persistence.loadUserAlarms())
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
        await refreshRemoteState()
        loadWakeCheckSessionsFromPersistence()
        rebuildRuntimePhases()
        sweepStaleBackstops()
        processPendingWakeCheckConfirmations()
        showWakeCheckConfirmationIfNeeded()
        await processPendingDisarmChallenges()
        await recoverFinishedWakeChecks()
        syncNapLiveActivity()
    }

    private func recoverFinishedWakeChecks() async {
        for alarmID in wakeCheckSessions.keys {
            guard let session = wakeCheckSessions[alarmID],
                  Date.now.timeIntervalSince(session.deadlineAt) > SchedulingConstants.dueBridgeGraceSeconds,
                  let alarm = alarms.first(where: { $0.id == alarmID }),
                  !resolvedSettingsForAlarm(alarm).wakeUpCheckEnabled,
                  !hasDisarmInProgress(for: alarm),
                  !keepsRegistrationOnSettingsChange(alarm),
                  let registrations = try? alarmManager.alarms else { continue }

            // A persisted check takes precedence over AlarmKit in rebuildRuntimePhases.
            // The backup uses the parent ID even while an override owns the bridges.
            let inProgress = registrations.contains { registration in
                if registration.id == alarmID && alarm.snoozeCount > 0 { return true }
                guard registration.state == .alerting || registration.state == .paused else { return false }
                return resolveParentAlarm(for: registration.id)?.alarm.id == alarmID
            }
            guard !inProgress else { continue }

            IntentDiagnostics.log("AlarmStore recovering finished wake check alarm=\(alarmID.uuidString)", defaults: defaults)
            runtimePhases[alarmID] = .awaitingWakeCheck
            await confirmWakeUpCheck(for: alarmID)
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

    private func refreshRemoteState() async {
        do {
            let remote = try alarmManager.alarms
            await applyRemoteAlarms(remote)
        } catch {
            remoteStates = [:]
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

        alarms.append(alarm)
        alarms = sortAlarms(alarms)
        saveAlarms()
        if !alarm.isTryOut {
            backUpAlarmSettingsAfterLocalChange()
        }

        await process(event: .enabled, for: alarm.id, reason: "created")
    }

    // MARK: - Update Alarm

    func updateAlarm(_ alarm: UserAlarm, with draft: AlarmDraft, clearNextOverride: Bool = false) async throws {
        if permissionStatus != .authorized {
            let status = await requestPermissionIfNeeded()
            guard status == .authorized else {
                throw AlarmStoreError.permissionDenied
            }
        }

        guard let index = alarms.firstIndex(where: { $0.id == alarm.id }) else { return }
        let bridgeIDsToCancel = Set(alarm.activeOverride?.bridgeAlarmIDs ?? [])
            .union(alarms[index].activeOverride?.bridgeAlarmIDs ?? [])

        var updated = draft.toUserAlarm(
            id: alarm.id,
            existingCreatedAt: alarm.createdAt,
            defaultSharedSettings: defaultSharedSettings
        )

        if wakeCheckSessions[alarm.id] != nil {
            updated.lifecycleState = .awaitingWakeCheck
        }

        alarms[index] = updated

        // Any schedule change clears overrides
        alarms[index].activeOverride = nil
        alarms[index].nextTriggerOverrideDate = nil

        // Cancel bridge IDs from both snapshots: the caller may be stale.
        for bridgeID in bridgeIDsToCancel {
            try? alarmManager.stop(id: bridgeID)
            try? alarmManager.cancel(id: bridgeID)
        }

        alarms = sortAlarms(alarms)
        saveAlarms()
        backUpAlarmSettingsAfterLocalChange()

        markWakeCheckSessionModified(for: alarm.id)

        await process(event: .updated, for: alarm.id)
    }

    // MARK: - Update Next Alarm Occurrence

    func updateNextAlarmOccurrence(_ alarm: UserAlarm, with draft: AlarmDraft) async throws {
        if permissionStatus != .authorized {
            let status = await requestPermissionIfNeeded()
            guard status == .authorized else {
                throw AlarmStoreError.permissionDenied
            }
        }

        guard let index = alarms.firstIndex(where: { $0.id == alarm.id }) else { return }
        guard alarm.isRepeating else { return }

        let calendar = Calendar.autoupdatingCurrent
        let draftComponents = calendar.dateComponents([.hour, .minute], from: draft.time)
        let modifiedHour = draftComponents.hour ?? alarm.hour
        let modifiedMinute = draftComponents.minute ?? alarm.minute

        let result = BridgeDateCalculator.bridgeDates(
            hour: alarm.hour, minute: alarm.minute,
            repeatDays: alarm.repeatDays,
            overrideKind: .modifyNext,
            modifiedTime: (hour: modifiedHour, minute: modifiedMinute),
            referenceDate: .now,
            calendar: calendar
        )

        // Cancel existing override if any
        if let existingOverride = alarms[index].activeOverride {
            for bridgeID in existingOverride.bridgeAlarmIDs {
                try? alarmManager.stop(id: bridgeID)
                try? alarmManager.cancel(id: bridgeID)
            }
        }

        let bridgeIDs = (0..<SchedulingConstants.bridgeWindowSize).map { _ in UUID() }

        alarms[index].activeOverride = OverrideState(
            kind: .modifyNext,
            bridgeAlarmIDs: bridgeIDs,
            restoreAnchorDate: result.restoreAnchorDate
        )
        alarms[index].nextTriggerOverrideDate = result.bridgeDates[0]  // the modified first bridge date
        alarms[index].isEnabled = true
        alarms[index].snoozeCount = 0
        alarms[index].updatedAt = .now
        alarms = sortAlarms(alarms)
        saveAlarms()
        backUpAlarmSettingsAfterLocalChange()

        markWakeCheckSessionModified(for: alarm.id)

        // Cancel canonical schedule and enter override phase via the state machine
        await process(event: .overrideActivated(bridgeAlarmIDs: Set(bridgeIDs)), for: alarm.id)

        // Schedule bridge alarms
        guard let parentAlarm = alarms.first(where: { $0.id == alarm.id }) else { return }
        for (i, bridgeID) in bridgeIDs.enumerated() {
            await scheduleBridgeAlarm(
                bridgeID: bridgeID,
                trigger: .fixed(result.bridgeDates[i]),
                parentAlarm: parentAlarm
            )
        }
    }

    func removeNextOccurrenceOverride(_ alarm: UserAlarm) async throws {
        if permissionStatus != .authorized {
            let status = await requestPermissionIfNeeded()
            guard status == .authorized else {
                throw AlarmStoreError.permissionDenied
            }
        }

        guard let index = alarms.firstIndex(where: { $0.id == alarm.id }) else { return }
        guard alarms[index].activeOverride?.kind == .modifyNext else { return }

        await clearOverrideAndRestore(alarmIndex: index)
        backUpAlarmSettingsAfterLocalChange()
    }

    // MARK: - Delete Alarm

    func deleteAlarm(_ alarm: UserAlarm, reason: String = "user-delete") {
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
            try? alarmManager.cancel(id: backstopID)
        }
        LastRingtoneStore.clear(forAlarm: alarm.id, defaults: defaults)

        // Clean up wake-check session if active
        if let session = wakeCheckSessions[alarm.id] {
            wakeCheckNotificationService.cancelNotification(id: session.notificationID)
            wakeCheckSessions.removeValue(forKey: alarm.id)
            persistence.saveWakeCheckSessions(wakeCheckSessions)
        }

        if wakeUpCheckConfirmationPresentation?.id == alarm.id {
            wakeUpCheckConfirmationPresentation = nil
        }

        // Cancel and remove via state machine effects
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
                for id in ids {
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

    // MARK: - Set Alarm Enabled

    func setAlarmEnabled(_ alarm: UserAlarm, enabled: Bool, skipNext: Bool? = nil) async throws {
        if enabled {
            let status = await requestPermissionIfNeeded()
            guard status == .authorized else {
                throw AlarmStoreError.permissionDenied
            }
        }

        guard let index = alarms.firstIndex(where: { $0.id == alarm.id }) else { return }
        let hasWakeCheckSession = wakeCheckSessions[alarm.id] != nil

        // Un-skip: toggling on while skip-next is active
        if enabled, alarms[index].activeOverride?.kind == .skipNext {
            await clearOverrideAndRestore(alarmIndex: index)
            backUpAlarmSettingsAfterLocalChange()
            return
        }

        // Skip-next: only for repeating alarms
        if !enabled, skipNext == true, alarm.isRepeating {
            await activateSkipNext(alarmIndex: index)
            backUpAlarmSettingsAfterLocalChange()
            return
        }

        // Normal enable/disable
        alarms[index].isEnabled = enabled
        alarms[index].snoozeCount = 0
        alarms[index].updatedAt = .now

        // If disabling and there's an active override, clear it
        if !enabled, let override = alarms[index].activeOverride {
            for bridgeID in override.bridgeAlarmIDs {
                try? alarmManager.stop(id: bridgeID)
                try? alarmManager.cancel(id: bridgeID)
            }
            alarms[index].activeOverride = nil
            alarms[index].nextTriggerOverrideDate = nil
        }

        if enabled, !hasWakeCheckSession {
            alarms[index].lifecycleState = .scheduled
        }

        alarms = sortAlarms(alarms)
        saveAlarms()
        backUpAlarmSettingsAfterLocalChange()

        markWakeCheckSessionModified(for: alarm.id)

        await process(event: enabled ? .enabled : .disabled, for: alarm.id, reason: enabled ? "enabled" : "disabled")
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

        alarms.append(alarm)
        alarms = sortAlarms(alarms)
        saveAlarms()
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

        alarms.append(alarm)
        alarms = sortAlarms(alarms)
        saveAlarms()

        await process(event: .enabled, for: alarm.id, reason: "try-out")
    }

    // MARK: - Settings

    // SnoozeIntent can update another alarm before a settings change saves the whole list.
    private func reloadAlarmsForSettingsChange() {
        let saved = sortAlarms(persistence.loadUserAlarms())
        if saved != alarms { alarms = saved }
    }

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

        // Reschedule all enabled alarms using defaults so new config takes effect.
        // This includes naps — settings are pointers, changes propagate immediately.
        let previousTask = settingsRescheduleTask
        settingsRescheduleTask = Task { @MainActor [weak self, previousTask] in
            await previousTask?.value
            guard let self else { return }
            let alarmIDs = self.alarms.map(\.id)
            for alarmID in alarmIDs {
                self.reloadAlarmsForSettingsChange()
                guard let alarm = self.alarms.first(where: { $0.id == alarmID }),
                      alarm.isEnabled, !alarm.isPaused,
                      case .useDefault = alarm.settingsMode else { continue }
                // Skip naps that have their own nap defaults
                if alarm.isNap, self.napDefaultSharedSettings != nil { continue }
                await self.forceRescheduleAlarm(alarm)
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
            let alarmIDs = self.alarms.map(\.id)
            for alarmID in alarmIDs {
                self.reloadAlarmsForSettingsChange()
                guard let alarm = self.alarms.first(where: { $0.id == alarmID }),
                      alarm.isEnabled, alarm.isNap, !alarm.isPaused,
                      case .useDefault = alarm.settingsMode else { continue }
                await self.forceRescheduleAlarm(alarm)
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
        reloadAlarmsForSettingsChange()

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

        // Cancel all active wake-check sessions, then restore normal lifecycle
        // reconstruction and canonical scheduling for the affected alarms.
        let sessions = wakeCheckSessions
        var alarmIDsToFinish: [UUID] = []
        var alarmIDsToRearm: [UUID] = []
        for (alarmID, session) in sessions {
            wakeCheckNotificationService.cancelNotification(id: session.notificationID)
            try? alarmManager.stop(id: alarmID)
            cancelRegistration(id: alarmID, reason: "wake-check-disabled")

            guard let index = alarms.firstIndex(where: { $0.id == alarmID }) else { continue }
            let alarm = alarms[index]
            if alarm.isEnabled, !alarm.isRepeating, alarm.activeOverride == nil, !session.modifiedDuringSession {
                if !hasDisarmInProgress(for: alarm) {
                    alarmIDsToFinish.append(alarmID)
                } else if alarm.lifecycleState == .awaitingDisarmChallenge {
                    let id: UUID
                    if case .awaitingDisarmChallenge(let activeID) = runtimePhases[alarmID] {
                        id = activeID
                    } else {
                        id = pendingDisarmAlarmKitID(for: alarm, pendingIDs: persistence.loadPendingDisarmAlarmIDs())
                    }
                    runtimePhases[alarmID] = .awaitingDisarmChallenge(alarmKitID: id)
                } else {
                    // The pending stop will start the challenge when the app opens.
                    alarms[index].lifecycleState = .scheduled
                    runtimePhases[alarmID] = .idle
                }
                changed = true
                continue
            }
            alarms[index].lifecycleState = .scheduled
            if alarms[index].isEnabled, alarms[index].activeOverride == nil {
                runtimePhases[alarmID] = .idle
                alarmIDsToRearm.append(alarmID)
            } else if let override = alarms[index].activeOverride {
                runtimePhases[alarmID] = .overrideActive(bridgeAlarmIDs: Set(override.bridgeAlarmIDs))
            } else {
                runtimePhases[alarmID] = .idle
            }
            changed = true
        }
        wakeCheckSessions.removeAll()
        persistence.saveWakeCheckSessions(wakeCheckSessions)

        // Clear pending confirmation IDs
        persistence.savePendingWakeUpCheckShowConfirmUIIDs([])
        wakeUpCheckConfirmationPresentation = nil

        if changed {
            saveAlarms()
        }

        // Finish before the first schedule can suspend and let the settings task run.
        for alarmID in alarmIDsToFinish {
            runtimePhases[alarmID] = .awaitingWakeCheck
            await process(event: .wakeCheckConfirmed(modifiedDuringSession: false), for: alarmID)
        }

        // Re-arm before returning so a suspension right after this call cannot
        // leave enabled alarms unregistered. Eligibility is re-checked per
        // alarm: earlier iterations suspend, and a concurrent mutation may
        // have disabled or deleted an alarm in the meantime.
        for alarmID in alarmIDsToRearm {
            guard let alarm = alarms.first(where: { $0.id == alarmID }),
                  alarm.isEnabled,
                  alarm.activeOverride == nil,
                  wakeCheckSessions[alarmID] == nil else { continue }
            await process(event: .enabled, for: alarmID, reason: "wake-check-disabled")
        }
    }

    private func endWakeCheckSession(for alarmID: UUID, session: WakeCheckSession, reason: String) {
        // Clean up grace tracking
        var graceApplied = loadGraceAppliedIDs()
        graceApplied.remove(alarmID)
        saveGraceAppliedIDs(graceApplied)

        wakeCheckNotificationService.cancelNotification(id: session.notificationID)
        let keepWeekly = disarmPresentation?.id == alarmID && {
            guard let registrations = try? alarmManager.alarms else { return true }
            return registrations.first { $0.id == alarmID }?.schedule?.isRecurring == true
        }()
        if !keepWeekly {
            try? alarmManager.stop(id: alarmID)
            cancelRegistration(id: alarmID, reason: reason)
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
    }

    func confirmWakeUpCheck(for alarmID: UUID) async {
        guard let session = wakeCheckSessions[alarmID] else { return }
        endWakeCheckSession(for: alarmID, session: session, reason: "wake-check-confirmed")

        // Restore alarm state via state machine
        guard let alarm = alarms.first(where: { $0.id == alarmID }) else { return }

        let currentPhase = runtimePhases[alarmID] ?? .awaitingWakeCheck
        let settings = resolvedSettingsForAlarm(alarm)
        let result = AlarmStateMachine.transition(
            current: currentPhase,
            event: .wakeCheckConfirmed(modifiedDuringSession: session.modifiedDuringSession),
            alarm: alarm,
            resolvedSettings: settings
        )
        await apply(result, to: alarm, reason: "wake-check-ended")
        if case .overrideActive = result.phase {
            await restoreExhaustedOverride(for: alarmID, registrations: try? alarmManager.alarms)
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
                    try? alarmManager.stop(id: alarmID)
                    cancelRegistration(id: alarmID, reason: "wake-check-grace")
                    recordAlertReference(
                        alarmKitID: alarmID,
                        expectedFireDate: newDeadline,
                        ringtoneID: ringtoneID,
                        parentAlarmID: alarm.id
                    )
                    try? await scheduleParent(
                        id: alarmID, configuration: config, reason: "wake-check-grace", at: newDeadline.ISO8601Format()
                    )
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

    func completeDisarmChallenge(for alarmID: UUID) async {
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

        let event = AlarmEvent.challengeCompleted(alarmKitID: completedAlarmKitID)
        let result = AlarmStateMachine.transition(
            current: runtimePhases[alarmID] ?? .idle,
            event: event,
            alarm: alarm,
            resolvedSettings: settings
        )
        // End the old cycle before any effect can suspend or register the next alarm.
        if result.phase != .awaitingWakeCheck, let session = wakeCheckSessions[alarmID] {
            endWakeCheckSession(for: alarmID, session: session, reason: "wake-check-tasks-completed")
        }
        await apply(result, to: alarm, reason: event.diagnosticReason)

        let phase = runtimePhases[alarmID]

        // Post-lifecycle bookkeeping (snooze reset, lifecycleState, disable) is
        // persisted by the state machine's `.persist` effect.

        // Handle wake-check (previously in StopIntent) — trust the state machine
        if phase == .awaitingWakeCheck {
            await startWakeCheckSession(
                for: alarmID,
                alarm: alarm,
                settings: settings,
                ringtoneID: completedRingtoneID
            )
        }

        // Refresh bridge runtime IDs after returning to override-active.
        if case .overrideActive = phase, let override = alarms.first(where: { $0.id == alarmID })?.activeOverride {
            let runtimeAlarms = try? alarmManager.alarms
            let runtimeIDs = Set((runtimeAlarms ?? []).map { $0.id })
            let liveBridgeIDs = Set(override.bridgeAlarmIDs.filter { runtimeIDs.contains($0) })
            runtimePhases[alarmID] = .overrideActive(bridgeAlarmIDs: liveBridgeIDs)
            await restoreExhaustedOverride(for: alarmID, registrations: runtimeAlarms)
        }

        // Revoke any backstop slot survivor. The manager's own registration was
        // already stopped by complete(), so anything in the slot here is a LATE
        // StopIntent backstop write that landed during this completion (its
        // schedule call has no cycle guard). Without this, the sweep would keep
        // it alive through an active wake-check session and it would re-ring
        // mid-cycle (R-7.9 violation). Paired with StopIntent's post-write
        // pending-disarm re-check, one side always sees the other's write.
        if let staleBackstopID = BackstopSlotStore.backstopID(forParent: alarmID, defaults: defaults) {
            if cancelBackstopRegistration(id: staleBackstopID) {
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

        let session = WakeCheckSession(
            alarmID: alarmID,
            cycle: newCycle,
            checkAt: checkAt,
            deadlineAt: deadlineAt,
            notificationID: notificationID,
            ringtoneID: ringtoneID
        )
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

        // Schedule backup alarm at deadline. Deliberately reuses the alarm's
        // own UUID as the AlarmKit ID: the canonical schedule is never active
        // during a wake check, and StopIntent must resolve the backup firing
        // back to this alarm.
        let config = AlarmSchedulingRequest.makeWakeCheckBackupConfiguration(
            for: alarm,
            deadlineAt: deadlineAt,
            resolvedSettings: settings,
            ringtoneID: ringtoneID
        )
        guard isCurrentWakeCheckSession(alarmID: alarmID, cycle: newCycle) else { return }
        // Stop may already have restored the regular registration under this ID.
        try? alarmManager.stop(id: alarmID)
        cancelRegistration(id: alarmID, reason: "wake-check-backup")
        recordAlertReference(
            alarmKitID: alarmID,
            expectedFireDate: deadlineAt,
            ringtoneID: ringtoneID,
            parentAlarmID: alarm.id
        )
        let written: Void? = try? await scheduleParent(
            id: alarmID, configuration: config, reason: "wake-check-backup", at: deadlineAt.ISO8601Format()
        )
        compensateWakeCheckStartupIfAlarmWasDeleted(alarmID: alarmID, notificationID: notificationID)
        if !isCurrentWakeCheckSession(alarmID: alarmID, cycle: newCycle) {
            await reconcileLateWrite(alarmID: alarmID, reason: "late-backup", writeFailed: written == nil)
            WidgetSnapshotPublisher.installed?.refresh()
        }
    }

    private func wantedRegistration(for id: UUID, previous: AlarmSchedulingRequest?) -> AlarmSchedulingRequest? {
        guard let index = alarms.firstIndex(where: { $0.id == id }) else { return nil }
        let alarm = alarms[index]
        if let session = wakeCheckSessions[id], session.deadlineAt > .now {
            let settings = resolvedSettingsForAlarm(alarm)
            let tone = currentRingtoneID(for: alarm, settings: settings, preferredID: session.ringtoneID)
            return .makeWakeCheckBackupConfiguration(
                for: alarm, deadlineAt: session.deadlineAt, resolvedSettings: settings, ringtoneID: tone
            )
        }
        if let override = alarm.activeOverride {
            guard override.isExhausted(at: .now, registrations: try? alarmManager.alarms, fireDate: {
                alertReferenceStore.reference(alarmKitID: $0)?.expectedFireDate
            }) else { return nil }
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
    private func reconcileLateWrite(alarmID id: UUID, reason: String, writeFailed: Bool = false) async {
        var wanted = wantedRegistration(for: id, previous: nil)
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

    private func isEnabledOrSkipping(_ id: UUID) -> Bool {
        alarms.contains { $0.id == id && ($0.isEnabled || $0.isSkippingNext) }
    }

    // MARK: - Internal Scheduling (unified code path)

    /// Force-reschedule: stops and cancels before scheduling.
    /// Used when updating config on an already-active alarm.
    func forceRescheduleAlarm(_ alarm: UserAlarm) async {
        let hasWakeCheckSession = wakeCheckSessions[alarm.id] != nil
        guard hasWakeCheckSession || !keepsRegistrationOnSettingsChange(alarm) else { return }

        let currentBridgeIDs = alarms.first(where: { $0.id == alarm.id })?.activeOverride?.bridgeAlarmIDs ?? []
        let bridgeIDsToCancel = Set(alarm.activeOverride?.bridgeAlarmIDs ?? [])
            .union(currentBridgeIDs)
        if let override = alarm.activeOverride {
            // Cancel all existing bridge alarms
            for bridgeID in bridgeIDsToCancel {
                try? alarmManager.stop(id: bridgeID)
                try? alarmManager.cancel(id: bridgeID)
            }

            let dates = BridgeDateCalculator.rebuiltBridgeDates(
                hour: alarm.hour, minute: alarm.minute, repeatDays: alarm.repeatDays,
                override: override, nextTriggerOverrideDate: alarm.nextTriggerOverrideDate,
                referenceDate: .now
            )

            let newBridgeIDs = (0..<SchedulingConstants.bridgeWindowSize).map { _ in UUID() }
            var updatedAlarm = alarm
            updatedAlarm.activeOverride = OverrideState(
                kind: override.kind,
                bridgeAlarmIDs: newBridgeIDs,
                restoreAnchorDate: override.restoreAnchorDate
            )

            if let index = alarms.firstIndex(where: { $0.id == alarm.id }) {
                alarms[index] = updatedAlarm
                saveAlarms()
            }

            if !hasWakeCheckSession {
                runtimePhases[alarm.id] = .overrideActive(bridgeAlarmIDs: Set(newBridgeIDs))
            }

            for (i, bridgeID) in newBridgeIDs.enumerated() {
                await scheduleBridgeAlarm(
                    bridgeID: bridgeID,
                    trigger: .fixed(dates[i]),
                    parentAlarm: updatedAlarm
                )
            }
        } else if !hasWakeCheckSession {
            try? alarmManager.stop(id: alarm.id)
            let replaced = cancelRegistration(id: alarm.id, reason: nil)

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
            do {
                try await scheduleParent(
                    id: alarm.id, configuration: config, reason: "settings-changed",
                    at: alarm.trigger.diagnosticTime, replaced: replaced
                )
                persistLastScheduledRingtoneID(ringtoneID, for: alarm.id)
            } catch {
                if alertReferenceStore.reference(alarmKitID: alarm.id) == reference {
                    alertReferenceStore.clear(alarmKitID: alarm.id)
                }
                Self.logger.error("Force reschedule failed for \(alarm.id): \((error as NSError).domain):\((error as NSError).code)")
            }
        }
    }

    @discardableResult
    private func cancelRegistration(id: UUID, reason: String?) -> Result<Void, Error> {
        do {
            try alarmManager.cancel(id: id)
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
            try await alarmManager.schedule(id: id, configuration: configuration)
            logSchedule()
        } catch {
            logSchedule(error: error)
            throw error
        }
    }

    private func scheduleAlarm(_ alarm: UserAlarm, reason: String) async {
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

        do {
            recordAlertReference(
                alarmKitID: alarm.id,
                for: alarm,
                parentAlarmID: alarm.id,
                ringtoneID: ringtoneID
            )
            try await scheduleParent(
                id: alarm.id, configuration: config, reason: reason,
                at: alarm.trigger.diagnosticTime
            )
            persistLastScheduledRingtoneID(ringtoneID, for: alarm.id)
        } catch {
            guard isEnabledOrSkipping(alarm.id) else { return }
            Self.logger.warning("Schedule failed for \(alarm.id), retrying: \((error as NSError).domain):\((error as NSError).code)")
            try? alarmManager.stop(id: alarm.id)
            cancelRegistration(id: alarm.id, reason: "schedule-retry")
            do {
                recordAlertReference(
                    alarmKitID: alarm.id,
                    for: alarm,
                    parentAlarmID: alarm.id,
                    ringtoneID: ringtoneID
                )
                try await scheduleParent(
                    id: alarm.id, configuration: config, reason: "schedule-retry",
                    at: alarm.trigger.diagnosticTime
                )
                persistLastScheduledRingtoneID(ringtoneID, for: alarm.id)
            } catch {
                Self.logger.error("Retry schedule failed for \(alarm.id): \((error as NSError).domain):\((error as NSError).code)")
            }
        }
    }

    private func activateSkipNext(alarmIndex index: Int) async {
        let alarm = alarms[index]
        let calendar = Calendar.autoupdatingCurrent

        let result = BridgeDateCalculator.bridgeDates(
            hour: alarm.hour, minute: alarm.minute,
            repeatDays: alarm.repeatDays,
            overrideKind: .skipNext,
            modifiedTime: nil,
            referenceDate: .now,
            calendar: calendar
        )

        let bridgeIDs = (0..<SchedulingConstants.bridgeWindowSize).map { _ in UUID() }

        if let existingOverride = alarms[index].activeOverride {
            for bridgeID in existingOverride.bridgeAlarmIDs {
                try? alarmManager.stop(id: bridgeID)
                try? alarmManager.cancel(id: bridgeID)
            }
        }

        alarms[index].isEnabled = false
        alarms[index].snoozeCount = 0
        alarms[index].activeOverride = OverrideState(
            kind: .skipNext,
            bridgeAlarmIDs: bridgeIDs,
            restoreAnchorDate: result.restoreAnchorDate
        )
        alarms[index].nextTriggerOverrideDate = nil
        alarms[index].updatedAt = .now
        alarms = sortAlarms(alarms)
        saveAlarms()

        markWakeCheckSessionModified(for: alarm.id)

        // Cancel canonical schedule and enter override phase via the state machine
        await process(event: .overrideActivated(bridgeAlarmIDs: Set(bridgeIDs)), for: alarm.id)

        // Schedule bridge alarms
        guard let parentAlarm = alarms.first(where: { $0.id == alarm.id }) else { return }
        for (i, bridgeID) in bridgeIDs.enumerated() {
            await scheduleBridgeAlarm(
                bridgeID: bridgeID,
                trigger: .fixed(result.bridgeDates[i]),
                parentAlarm: parentAlarm
            )
        }
    }

    private func clearOverrideAndRestore(alarmIndex index: Int) async {
        let alarm = alarms[index]
        let bridgeIDs = Set(alarm.activeOverride?.bridgeAlarmIDs ?? [])

        // The override must be cleared from the model BEFORE processing —
        // scheduleAlarm refuses to register an alarm with an active override.
        alarms[index].activeOverride = nil
        alarms[index].nextTriggerOverrideDate = nil
        alarms[index].isEnabled = true
        alarms[index].snoozeCount = 0
        if wakeCheckSessions[alarm.id] == nil {
            alarms[index].lifecycleState = .scheduled
        }
        alarms[index].updatedAt = .now
        alarms = sortAlarms(alarms)
        saveAlarms()

        markWakeCheckSessionModified(for: alarm.id)

        // Cancels bridges and re-registers the canonical schedule.
        await process(event: .overrideRestored(bridgeAlarmIDs: bridgeIDs), for: alarm.id)
    }

    private func scheduleBridgeAlarm(bridgeID: UUID, trigger: AlarmTrigger, parentAlarm: AlarmDefinition) async {
        guard case .fixed(let date) = trigger else { return }

        let currentParent = alarms.first(where: { $0.id == parentAlarm.id }) ?? parentAlarm
        let ringtoneID = nextRingtoneID(for: currentParent)

        let config = AlarmSchedulingRequest.makeBridgeConfiguration(
            for: currentParent,
            bridgeID: bridgeID,
            schedule: .fixed(date),
            defaultSharedSettings: resolvedDefaultsForAlarm(currentParent),
            ringtoneID: ringtoneID
        )

        do {
            recordAlertReference(
                alarmKitID: bridgeID,
                expectedFireDate: date,
                ringtoneID: ringtoneID,
                parentAlarmID: currentParent.id
            )
            try await alarmManager.schedule(id: bridgeID, configuration: config)
            persistLastScheduledRingtoneID(ringtoneID, for: currentParent.id)
        } catch {
            Self.logger.warning("Bridge schedule failed for \(bridgeID), retrying: \((error as NSError).domain):\((error as NSError).code)")
            try? alarmManager.stop(id: bridgeID)
            try? alarmManager.cancel(id: bridgeID)
            let reference = recordAlertReference(
                alarmKitID: bridgeID,
                expectedFireDate: date,
                ringtoneID: ringtoneID,
                parentAlarmID: currentParent.id
            )
            do {
                try await alarmManager.schedule(id: bridgeID, configuration: config)
                persistLastScheduledRingtoneID(ringtoneID, for: currentParent.id)
            } catch {
                if alertReferenceStore.reference(alarmKitID: bridgeID) == reference {
                    alertReferenceStore.clear(alarmKitID: bridgeID)
                }
                Self.logger.error("Bridge retry failed for \(bridgeID): \((error as NSError).domain):\((error as NSError).code)")
            }
        }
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
        var components = DateComponents()
        components.hour = alarm.hour
        components.minute = alarm.minute
        components.second = 0

        if alarm.repeatDays.isEmpty {
            return calendar.nextDate(
                after: .now,
                matching: components,
                matchingPolicy: .nextTime,
                repeatedTimePolicy: .first,
                direction: .forward
            )
        }

        return alarm.repeatDays.compactMap { day in
            var weekdayComponents = components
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

    private func isRegistrationInFlight(
        _ alarmKitID: UUID, snoozeInFlight: Bool, now: Date, verifyDueRegistration: Bool = false
    ) -> Bool {
        guard let reference = alertReferenceStore.reference(alarmKitID: alarmKitID) else { return false }
        let sinceFire = now.timeIntervalSince(reference.expectedFireDate)
        if sinceFire >= 0 {
            guard sinceFire < SchedulingConstants.dueBridgeGraceSeconds else { return false }
            // A failed schedule leaves a reference. Keep a possible ring if the read fails.
            guard verifyDueRegistration, let registrations = try? alarmManager.alarms else { return true }
            return registrations.contains { $0.id == alarmKitID }
        }
        return snoozeInFlight && sinceFire > -SchedulingConstants.snoozedBridgeHorizonSeconds
    }

    private func keepsRegistrationOnSettingsChange(_ alarm: UserAlarm) -> Bool {
        if hasDisarmInProgress(for: alarm) { return !alarm.isRepeating }
        if case .alerting = runtimePhases[alarm.id] { return true }
        // A nap stores its snooze date as the trigger, so rescheduling keeps that time.
        let snoozeInFlight = alarm.snoozeCount > 0 && !alarm.isNap
        let now = Date.now
        let ids = alarm.activeOverride?.bridgeAlarmIDs ?? [alarm.id]
        return ids.contains {
            isRegistrationInFlight($0, snoozeInFlight: snoozeInFlight, now: now, verifyDueRegistration: true)
        }
    }

    private func hasDisarmInProgress(for alarm: AlarmDefinition) -> Bool {
        if alarm.lifecycleState == .awaitingDisarmChallenge || disarmPresentation?.id == alarm.id { return true }
        if case .awaitingDisarmChallenge = runtimePhases[alarm.id] { return true }
        return persistence.loadPendingDisarmAlarmIDs().contains { resolveParentAlarm(for: $0)?.alarm.id == alarm.id }
    }

    private func pendingDisarmAlarmKitID(for alarm: AlarmDefinition, pendingIDs: Set<UUID>) -> UUID {
        if let bridgeID = alarm.activeOverride?.bridgeAlarmIDs.first(where: { pendingIDs.contains($0) }) {
            return bridgeID
        }
        if pendingIDs.contains(alarm.id) {
            return alarm.id
        }
        return alarm.id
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

        await apply(result, to: alarm, reason: reason ?? event.diagnosticReason)
    }

    private func apply(_ result: AlarmStateMachine.TransitionResult, to alarm: AlarmDefinition, reason: String) async {
        runtimePhases[alarm.id] = result.phase

        // Effects that follow a `.persist` must see the updated alarm (e.g. a
        // reset snooze count when the re-arm configuration is built).
        var effectAlarm = alarm
        for effect in result.effects {
            await executeSideEffect(effect, for: effectAlarm, reason: reason)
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

    func rebuildRuntimePhases() {
        let runtimeAlarms: [ScheduledAlarm]
        do {
            runtimeAlarms = try alarmManager.alarms
        } catch {
            runtimePhases = [:]
            for alarm in alarms where wakeCheckSessions[alarm.id] != nil {
                runtimePhases[alarm.id] = .awaitingWakeCheck
            }
            return
        }
        let runtimeByID = Dictionary(uniqueKeysWithValues: runtimeAlarms.map { ($0.id, $0) })
        let pendingDisarmIDs = persistence.loadPendingDisarmAlarmIDs()

        var healedLifecycleState = false

        alarmLoop: for index in alarms.indices {
            var alarm = alarms[index]
            // Persisted lifecycle state takes priority for post-alerting phases.
            // AlarmKit may still report .alerting briefly after StopIntent runs.
            if alarm.lifecycleState == .awaitingDisarmChallenge {
                runtimePhases[alarm.id] = .awaitingDisarmChallenge(
                    alarmKitID: pendingDisarmAlarmKitID(for: alarm, pendingIDs: pendingDisarmIDs)
                )
            } else if alarm.lifecycleState == .awaitingWakeCheck, wakeCheckSessions[alarm.id] != nil {
                runtimePhases[alarm.id] = .awaitingWakeCheck
                continue alarmLoop
            } else {
                if alarm.lifecycleState == .awaitingWakeCheck {
                    alarm.lifecycleState = .scheduled
                    alarms[index] = alarm
                    healedLifecycleState = true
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
                    if alarm.snoozeCount > 0 {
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

        if healedLifecycleState {
            saveAlarms()
        }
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
        alarms = sortAlarms(persistedAlarms)

        rebuildRuntimePhases()
        sweepStaleBackstops()

        // Restore canonical schedule for any overrides whose restore anchor has passed
        await reconcileOverrides()

        // Process any pending wake-check confirmation UI
        processPendingWakeCheckConfirmations()

        // Process any pending disarm challenges
        await processPendingDisarmChallenges()
    }

    private func reconcileOverrides() async {
        let now = Date.now
        let alarmIDs = alarms.map(\.id)

        for alarmID in alarmIDs {
            guard let index = alarms.firstIndex(where: { $0.id == alarmID }) else { continue }
            let alarm = alarms[index]
            guard let override = alarm.activeOverride else { continue }
            guard now > override.restoreAnchorDate else { continue }

            // Don't restore mid-disarm-cycle. The phase cannot see a stopped
            // bridge until pending-disarm processing runs later in this pass.
            let pendingDisarmIDs = persistence.loadPendingDisarmAlarmIDs()
            let hasPendingDisarm = pendingDisarmIDs.contains { pendingID in
                resolveParentAlarm(for: pendingID)?.alarm.id == alarm.id
            }
            guard !hasPendingDisarm, disarmPresentation?.id != alarm.id else {
                continue
            }

            // A bridge cycle may be in flight around its recorded fire date:
            // recently due (rang, stop not yet landed) or, when the model
            // shows a snooze in flight, near future (a SnoozeIntent rewrite
            // points a fired bridge at now + snooze, up to 60 minutes out;
            // the intent persists the parent's snoozeCount, so a zero count
            // means any near-future reference is a sibling occurrence — it
            // must not defer, or a failed sibling schedule could suppress the
            // canonical restore across a real occurrence). A failed bridge
            // retry clears its reference if it still matches that attempt.
            let snoozeInFlight = alarm.snoozeCount > 0
            let hasBridgeCycleInFlight = override.bridgeAlarmIDs.contains { bridgeID in
                isRegistrationInFlight(bridgeID, snoozeInFlight: snoozeInFlight, now: now)
            }
            guard !hasBridgeCycleInFlight else {
                continue
            }

            // Don't restore if a bridge alarm is mid-lifecycle
            let phase = runtimePhases[alarm.id] ?? .idle
            switch phase {
            case .alerting, .snoozed, .awaitingDisarmChallenge, .awaitingWakeCheck:
                continue  // bridge in flight, skip until lifecycle completes
            default:
                break
            }

            await restoreOverride(at: index, alarm: alarm, override: override)
        }
    }

    // A completed Stop is proof that the due bridge is over. Unlike an
    // unsolicited AlarmKit update it need not wait for the grace period.
    private func restoreExhaustedOverride(for id: UUID, registrations: [ScheduledAlarm]?) async {
        guard let index = alarms.firstIndex(where: { $0.id == id }),
              let override = alarms[index].activeOverride,
              override.isExhausted(at: .now, registrations: registrations, fireDate: {
                  alertReferenceStore.reference(alarmKitID: $0)?.expectedFireDate
              }) else { return }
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
        alarms[index].snoozeCount = 0
        alarms[index].updatedAt = .now
        saveAlarms()
    }

    private func restoreOverride(at index: Int, alarm: UserAlarm, override: OverrideState) async {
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

    private func sweepStaleBackstops() {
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

            try? alarmManager.stop(id: backstopID)
            try? alarmManager.cancel(id: backstopID)
            if BackstopSlotStore.backstopID(forParent: parentID, defaults: defaults) == backstopID {
                BackstopSlotStore.clear(forParent: parentID, defaults: defaults)
            }
            IntentDiagnostics.log("AlarmStore backstop swept parent=\(parentID.uuidString) id=\(backstopID.uuidString)", defaults: defaults)
        }

        let activeIDs = Set(alarms.map(\.id))
            .union(alarms.flatMap { $0.activeOverride?.bridgeAlarmIDs ?? [] })
            .union(BackstopSlotStore.allSlots(defaults: defaults).values)
        alertReferenceStore.sweep(
            keeping: activeIDs,
            existingParentAlarmIDs: Set(alarms.map(\.id))
        )
    }

    // MARK: - Wake-Up Check Helpers

    private func markWakeCheckSessionModified(for alarmID: UUID) {
        guard var session = wakeCheckSessions[alarmID], !session.modifiedDuringSession else { return }
        session.modifiedDuringSession = true
        wakeCheckSessions[alarmID] = session
        persistence.saveWakeCheckSessions(wakeCheckSessions)
    }

    private func isCurrentWakeCheckSession(alarmID: UUID, cycle: Int) -> Bool {
        wakeCheckSessions[alarmID]?.cycle == cycle
    }

    private func cancelBackstopRegistration(id: UUID) -> Bool {
        // stop() throws for registrations that are not alerting, and cancel()
        // throws for ids already removed — neither throw proves the
        // registration survived. Success is judged by the runtime read; a
        // failed read counts as retained so the sweep keeps ownership.
        func attempt() {
            try? alarmManager.stop(id: id)
            try? alarmManager.cancel(id: id)
        }
        func isRemoved() -> Bool {
            guard let runtime = try? alarmManager.alarms else { return false }
            return !runtime.contains { $0.id == id }
        }

        attempt()
        if isRemoved() { return true }
        attempt()
        return isRemoved()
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

        // Clean up expired sessions (deadline passed and alarm no longer exists or is not in wake-check state)
        var cleaned = false
        for (alarmID, session) in wakeCheckSessions {
            let alarmExists = alarms.contains { $0.id == alarmID }
            if !alarmExists {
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

        let pendingIDs = persistence.loadPendingWakeUpCheckShowConfirmUIIDs()
        guard let firstID = pendingIDs.first else { return }

        guard wakeUpCheckConfirmationPresentation == nil else { return }

        guard let session = wakeCheckSessions[firstID] else {
            // No active session, clear this pending ID
            var updated = pendingIDs
            updated.remove(firstID)
            persistence.savePendingWakeUpCheckShowConfirmUIIDs(updated)
            return
        }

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

            wakeUpCheckConfirmationPresentation = WakeUpCheckConfirmationPresentation(id: alarmID)
            return
        }
    }

    // MARK: - Persistence Helpers

    private func saveAlarms() {
        persistence.saveUserAlarms(alarms)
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
        alarms.sorted { lhs, rhs in
            if lhs.hour == rhs.hour {
                if lhs.minute == rhs.minute {
                    return lhs.id.uuidString < rhs.id.uuidString
                }
                return lhs.minute < rhs.minute
            }
            return lhs.hour < rhs.hour
        }
    }
}
