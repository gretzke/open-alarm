import Foundation
#if os(iOS)
import UserNotifications
#endif

extension AlarmPersistence {
    func updateNap(_ id: UUID, change: (inout UserAlarm) -> Void) -> UserAlarm? {
        var updated: UserAlarm?
        guard updateUserAlarms({ alarms in
            guard let index = alarms.firstIndex(where: { $0.id == id && $0.isNap }) else { return }
            change(&alarms[index])
            updated = alarms[index]
        }) else { return nil }
        return updated
    }
}

enum AlarmIntentLifecycle {
    enum SnoozeResult {
        case snoozed(UserAlarm, Date)
        case limitReached([UserAlarm])
        case notFound
    }

    @MainActor
    static func snooze(
        id: UUID, persistence: AlarmPersistence, alarmManager: any AlarmManagerScheduling,
        defaults: UserDefaults = OpenAlarmSharedDefaults.userDefaults, now: Date = .now
    ) -> SnoozeResult {
        if let parent = resolveParentAlarm(
            for: id, in: persistence.loadUserAlarms(), persistence: persistence,
            alertReferenceStore: AlertReferenceStore(defaults: defaults)
        ) {
            recordRing(id, for: parent.alarm, alarmManager: alarmManager, defaults: defaults, now: now)
        }
        var result = SnoozeResult.notFound
        let saved = persistence.updateUserAlarms { alarms in
            guard let index = alarms.firstIndex(where: { $0.id == id })
                    ?? alarms.firstIndex(where: { $0.activeOverride?.bridgeAlarmIDs.contains(id) == true }) else { return }
            var alarm = alarms[index]
            let settings = resolvedAlarm(for: alarm, persistence: persistence).settings
            guard settings.canSnoozeAgain(currentCount: alarm.snoozeCount) else {
                result = .limitReached(alarms)
                return
            }
            clearEarlierDisarmForSnooze(
                alarm: &alarm, alarms: alarms, persistence: persistence, alarmManager: alarmManager, defaults: defaults
            )
            let seconds = settings.snoozeDurationMinutes == 0 ? SchedulingConstants.debugSentinelSeconds
                : TimeInterval(settings.snoozeDurationMinutes * 60)
            let fireDate = now.addingTimeInterval(seconds)
            alarm.snoozeCount += 1
            alarm.updatedAt = now
            if alarm.isNap {
                alarm.fixedTriggerDate = fireDate
                alarm.pausedRemainingSeconds = nil
            }
            alarms[index] = alarm
            result = .snoozed(alarm, fireDate)
        }
        return saved ? result : .notFound
    }

    static func extendNap(id: UUID, minutes: Int, persistence: AlarmPersistence) -> UserAlarm? {
        guard minutes > 0 else { return nil }
        return persistence.updateNap(id) { nap in
            let addedSeconds = TimeInterval(minutes * 60)
            nap.durationMinutes = max(0, (nap.durationMinutes ?? 0) + minutes)
            nap.updatedAt = .now
            if let remaining = nap.pausedRemainingSeconds {
                nap.pausedRemainingSeconds = remaining + addedSeconds
            } else {
                nap.fixedTriggerDate = (nap.fixedTriggerDate ?? .now).addingTimeInterval(addedSeconds)
                nap.isEnabled = true
                nap.lifecycleState = .scheduled
            }
        }
    }

    struct ResolvedAlarm {
        var alarm: AlarmDefinition
        var settings: SharedAlarmSettings
    }

    static func resolveParentAlarm(
        for alarmKitID: UUID,
        in alarms: [AlarmDefinition],
        persistence: AlarmPersistence,
        alertReferenceStore: AlertReferenceStore = AlertReferenceStore()
    ) -> ResolvedAlarm? {
        let index = alarms.firstIndex { alarm in
            alarm.id == alarmKitID
        } ?? alarms.firstIndex { alarm in
            alarm.activeOverride?.bridgeAlarmIDs.contains(alarmKitID) == true
        }
        if let index {
            return resolvedAlarm(for: alarms[index], persistence: persistence)
        }
        guard let parentAlarmID = alertReferenceStore.reference(alarmKitID: alarmKitID)?.parentAlarmID,
              let parentIndex = alarms.firstIndex(where: { $0.id == parentAlarmID }) else {
            return nil
        }
        return resolvedAlarm(for: alarms[parentIndex], persistence: persistence)
    }

    @MainActor
    static func recordRing(
        _ id: UUID, for alarm: AlarmDefinition, alarmManager: any AlarmManagerScheduling,
        defaults: UserDefaults = OpenAlarmSharedDefaults.userDefaults,
        registrations: [ScheduledAlarm]? = nil, now: Date = .now, isAuxiliary: Bool = false
    ) {
        guard !isAuxiliary, alarm.isRepeating else { return }
        let date: Date?
        if id == alarm.id {
            let entries = registrations ?? (try? alarmManager.alarms) ?? (try? alarmManager.alarms)
            guard case .relative(let hour, let minute, let days) = entries?.first(where: { $0.id == id })?.schedule,
                  !days.isEmpty else { return }
            date = BridgeDateCalculator.latestOccurrence(
                hour: hour, minute: minute, repeatDays: days, at: now, calendar: .autoupdatingCurrent
            )
        } else {
            // Backstops and check backups have their own IDs too. Only a bridge is a real ring.
            guard alarm.activeOverride?.bridgeAlarmIDs.contains(id) == true,
                  let reference = AlertReferenceStore(defaults: defaults).reference(alarmKitID: id),
                  reference.parentAlarmID == alarm.id, reference.isSnooze != true else { return }
            date = reference.expectedFireDate
        }
        if let date { LastRingStore.record(date, for: alarm.id, defaults: defaults) }
    }

    private static func resolvedAlarm(
        for alarm: AlarmDefinition,
        persistence: AlarmPersistence
    ) -> ResolvedAlarm {
        let defaultSharedSettings = persistence.loadDefaultSharedSettings()
        let effectiveDefaults: SharedAlarmSettings = alarm.isNap
            ? (persistence.loadNapDefaultSharedSettings() ?? defaultSharedSettings)
            : defaultSharedSettings
        return ResolvedAlarm(
            alarm: alarm,
            settings: alarm.resolvedSharedSettings(defaults: effectiveDefaults)
        )
    }

    @MainActor
    static func scheduleDisarmBackstop(
        for alarm: AlarmDefinition,
        settings: SharedAlarmSettings,
        replacing previousBackstopID: UUID?,
        intentID: UUID,
        persistence: AlarmPersistence,
        alarmManager: any AlarmManagerScheduling,
        defaults: UserDefaults = OpenAlarmSharedDefaults.userDefaults
    ) async {
        let newID = UUID()
        let fireDate = Date.now.addingTimeInterval(SchedulingConstants.disarmBackstopSeconds)
        let ringtoneID = RingtoneCatalog.resolve(
            AlertReferenceStore(defaults: defaults).reference(alarmKitID: intentID)?.ringtoneID
                ?? LastRingtoneStore.lastRingtoneID(forAlarm: alarm.id, defaults: defaults)
                ?? settings.ringtoneID
        ).id
        let config = AlarmSchedulingRequest.makeForceCloseAlarmConfiguration(
            for: alarm,
            fireAt: fireDate,
            resolvedSettings: settings,
            ringtoneID: ringtoneID
        )

        IntentDiagnostics.log("StopIntent backstop schedule attempt id=\(newID.uuidString) parent=\(alarm.id.uuidString)")
        let references = AlertReferenceStore(defaults: defaults)
        func recordBackstop() {
            // A delayed Stop must not hide a newer snooze sharing the parent ID.
            guard references.reference(alarmKitID: alarm.id)?.isPendingSnooze(at: .now) != true else { return }
            references.record(
                AlertReference(expectedFireDate: fireDate, ringtoneID: ringtoneID, parentAlarmID: alarm.id),
                alarmKitID: alarm.id
            )
        }
        do {
            recordBackstop()
            try await alarmManager.scheduleAndRefreshWidget(id: newID, configuration: config)
        } catch {
            IntentDiagnostics.log("StopIntent backstop schedule retry id=\(newID.uuidString) parent=\(alarm.id.uuidString) error=\((error as NSError).domain):\((error as NSError).code)")
            try? alarmManager.stop(id: newID)
            try? alarmManager.cancelAndRefreshWidget(id: newID)
            do {
                recordBackstop()
                try await alarmManager.scheduleAndRefreshWidget(id: newID, configuration: config)
            } catch {
                IntentDiagnostics.log("StopIntent backstop schedule failed id=\(newID.uuidString) parent=\(alarm.id.uuidString) error=\((error as NSError).domain):\((error as NSError).code)")
                return
            }
        }

        IntentDiagnostics.log("StopIntent backstop schedule success id=\(newID.uuidString) parent=\(alarm.id.uuidString)")
        BackstopSlotStore.set(backstopID: newID, forParent: alarm.id, defaults: defaults)

        if let previousBackstopID {
            try? alarmManager.stop(id: previousBackstopID)
            try? alarmManager.cancelAndRefreshWidget(id: previousBackstopID)
            IntentDiagnostics.log("StopIntent backstop previous cancelled id=\(previousBackstopID.uuidString) parent=\(alarm.id.uuidString)")
        }

        // The schedule call above suspends with no cycle guard: the challenge
        // can complete while it is in flight, and this write would then park a
        // live 30s backstop in the slot that the wake-check sweep deliberately
        // preserves. Re-check pending-disarm AFTER the slot write (completion
        // removes it before its own slot revocation, so one side always sees
        // the other) and revoke our own write if the cycle already ended.
        let pendingAfterWrite = persistence.loadPendingDisarmAlarmIDs()
        let parentStillPending = pendingAfterWrite.contains(intentID)
            || pendingAfterWrite.contains(alarm.id)
        if !parentStillPending {
            if BackstopSlotStore.backstopID(forParent: alarm.id, defaults: defaults) == newID {
                BackstopSlotStore.clear(forParent: alarm.id, defaults: defaults)
            }
            try? alarmManager.stop(id: newID)
            try? alarmManager.cancelAndRefreshWidget(id: newID)
            IntentDiagnostics.log("StopIntent backstop revoked after late write id=\(newID.uuidString) parent=\(alarm.id.uuidString) reason=cycle-ended")
        }
    }

    // MARK: - Grace period helpers (shared key with AlarmStore)

    private static let graceAppliedKey = OpenAlarmSharedDefaults.Key.wakeCheckGraceAppliedIDs

    static func loadGraceAppliedIDs(defaults: UserDefaults = OpenAlarmSharedDefaults.userDefaults) -> Set<UUID> {
        guard let raw = defaults.array(forKey: graceAppliedKey) as? [String] else {
            return []
        }
        return Set(raw.compactMap(UUID.init(uuidString:)))
    }

    static func saveGraceAppliedIDs(_ ids: Set<UUID>, defaults: UserDefaults = OpenAlarmSharedDefaults.userDefaults) {
        defaults.set(ids.map(\.uuidString), forKey: graceAppliedKey)
    }

    // Backstops have no snooze button. A granted snooze belongs to a later ring.
    @MainActor
    static func clearEarlierDisarmForSnooze(
        alarm: inout AlarmDefinition, alarms: [AlarmDefinition], persistence: AlarmPersistence,
        alarmManager: any AlarmManagerScheduling, defaults: UserDefaults = OpenAlarmSharedDefaults.userDefaults
    ) {
        let references = AlertReferenceStore(defaults: defaults)
        let pending = persistence.loadPendingDisarmAlarmIDs()
        let remaining = pending.filter { id in
            resolveParentAlarm(
                for: id, in: alarms, persistence: persistence, alertReferenceStore: references
            )?.alarm.id != alarm.id
        }
        if alarm.lifecycleState == .awaitingDisarmChallenge { alarm.lifecycleState = .scheduled }
        if remaining != pending {
            persistence.savePendingDisarmAlarmIDs(remaining)
            if let slot = BackstopSlotStore.clear(forParent: alarm.id, defaults: defaults) {
                try? alarmManager.stop(id: slot)
                try? alarmManager.cancelAndRefreshWidget(id: slot)
            }
        }
        if let session = persistence.loadWakeCheckSessions()[alarm.id],
           (remaining != pending && session.deadlineAt <= .now) || session.precedesEditedRing(alarm, at: .now) {
            clearEarlierCheck(session, alarm: &alarm, persistence: persistence, alarmManager: alarmManager, defaults: defaults)
        }
    }

    @MainActor
    private static func clearEarlierCheck(
        _ session: WakeCheckSession, alarm: inout AlarmDefinition, persistence: AlarmPersistence,
        alarmManager: any AlarmManagerScheduling, defaults: UserDefaults
    ) {
        var sessions = persistence.loadWakeCheckSessions()
        guard sessions[alarm.id] == session else { return }
        if let backup = session.separateBackupID {
            cancelForRestore(backup, alarmManager: alarmManager, defaults: defaults)
            if (try? alarmManager.alarms.contains { $0.id == backup }) != false {
                cancelForRestore(backup, alarmManager: alarmManager, defaults: defaults)
            }
        }
        removeNotification(id: session.notificationID)
        sessions[alarm.id] = nil
        persistence.saveWakeCheckSessions(sessions)
        saveGraceAppliedIDs(loadGraceAppliedIDs(defaults: defaults).subtracting([alarm.id]), defaults: defaults)
        persistence.savePendingWakeUpCheckShowConfirmUIIDs(
            persistence.loadPendingWakeUpCheckShowConfirmUIIDs().subtracting([alarm.id])
        )
        if alarm.lifecycleState == .awaitingWakeCheck { alarm.lifecycleState = .scheduled }
    }

    // A missed check can no longer be confirmed. Its session still owns the backup and the next cycle.
    @MainActor
    static func removeMissedCheckNotification(
        for alarmID: UUID, persistence: AlarmPersistence,
        remove: @MainActor (String) -> Void = removeNotification
    ) {
        guard let session = persistence.loadWakeCheckSessions()[alarmID], session.deadlineAt <= .now else { return }
        remove(session.notificationID)
    }

    @MainActor
    static func removeNotification(id: String) {
        #if os(iOS)
        UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: [id])
        UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [id])
        #endif
    }

    @MainActor
    static func routeLimitReachedToDisarm(
        intentID: UUID,
        alarms: [AlarmDefinition],
        persistence: AlarmPersistence,
        alarmManager: any AlarmManagerScheduling,
        defaults: UserDefaults = OpenAlarmSharedDefaults.userDefaults
    ) async {
        var pendingDisarm = persistence.loadPendingDisarmAlarmIDs()
        pendingDisarm.insert(intentID)
        persistence.savePendingDisarmAlarmIDs(pendingDisarm)
        try? alarmManager.stop(id: intentID)

        let alertReferences = AlertReferenceStore(defaults: defaults)
        guard let resolved = Self.resolveParentAlarm(
            for: intentID,
            in: alarms,
            persistence: persistence,
            alertReferenceStore: alertReferences
        ) else {
            return
        }

        let effectiveTaskCount = persistence.effectiveTasks(from: resolved.settings).count
        let needsProtection = effectiveTaskCount > 0 || resolved.settings.wakeUpCheckEnabled
        IntentDiagnostics.log("SnoozeIntent limit parent=\(resolved.alarm.id.uuidString) tasks=\(effectiveTaskCount) wakeCheck=\(resolved.settings.wakeUpCheckEnabled) protect=\(needsProtection)")
        if needsProtection {
            await Self.scheduleDisarmBackstop(
                for: resolved.alarm,
                settings: resolved.settings,
                replacing: BackstopSlotStore.backstopID(forParent: resolved.alarm.id, defaults: defaults),
                intentID: intentID,
                persistence: persistence,
                alarmManager: alarmManager,
                defaults: defaults
            )
        } else if let backstopID = BackstopSlotStore.clear(forParent: resolved.alarm.id, defaults: defaults) {
            try? alarmManager.stop(id: backstopID)
            try? alarmManager.cancelAndRefreshWidget(id: backstopID)
            IntentDiagnostics.log("SnoozeIntent limit backstop cleared parent=\(resolved.alarm.id.uuidString) id=\(backstopID.uuidString) reason=no-protection")
        }
        await restoreRegularRing(
            parentID: resolved.alarm.id, intentID: intentID, persistence: persistence,
            alarmManager: alarmManager, defaults: defaults
        )
    }

    @MainActor
    static func deleteNap(
        napID: UUID,
        persistence: AlarmPersistence,
        alarmManager: any AlarmManagerScheduling,
        defaults: UserDefaults = OpenAlarmSharedDefaults.userDefaults,
        cancelNotification: @MainActor (String) -> Void
    ) async {
        var deleted = false
        persistence.updateUserAlarms { alarms in
            deleted = alarms.contains { $0.id == napID }
            alarms.removeAll { $0.id == napID }
        }
        if deleted {
            IntentDiagnostics.alarm(.delete, id: napID, reason: "nap-delete", defaults: defaults)
        }
        LastRingtoneStore.clear(forAlarm: napID, defaults: defaults)

        var pendingDisarm = persistence.loadPendingDisarmAlarmIDs()
        if pendingDisarm.remove(napID) != nil {
            persistence.savePendingDisarmAlarmIDs(pendingDisarm)
            IntentDiagnostics.log("NapDelete pending removal id=\(napID.uuidString)")
        }

        var wakeCheckSessions = persistence.loadWakeCheckSessions()
        if let session = wakeCheckSessions.removeValue(forKey: napID) {
            persistence.saveWakeCheckSessions(wakeCheckSessions)
            cancelNotification(session.notificationID)
            IntentDiagnostics.log(
                "NapDelete wake-check session removed id=\(napID.uuidString) notification=\(session.notificationID)"
            )
        }

        var pendingWakeCheckConfirmUIIDs = persistence.loadPendingWakeUpCheckShowConfirmUIIDs()
        if pendingWakeCheckConfirmUIIDs.remove(napID) != nil {
            persistence.savePendingWakeUpCheckShowConfirmUIIDs(pendingWakeCheckConfirmUIIDs)
            IntentDiagnostics.log("NapDelete wake-check confirm removal id=\(napID.uuidString)")
        }

        if let backstopID = BackstopSlotStore.clear(forParent: napID, defaults: defaults) {
            IntentDiagnostics.log("NapDelete backstop cleared parent=\(napID.uuidString) id=\(backstopID.uuidString)")
            try? alarmManager.stop(id: backstopID)
            try? alarmManager.cancelAndRefreshWidget(id: backstopID)
        }

        try? alarmManager.stop(id: napID)
        do {
            try alarmManager.cancelAndRefreshWidget(id: napID)
            IntentDiagnostics.alarm(.cancel, id: napID, reason: "nap-delete", defaults: defaults)
        } catch {
            IntentDiagnostics.alarm(.cancel, id: napID, reason: "nap-delete", error: error, defaults: defaults)
        }
    }
}

private extension WakeCheckSession {
    func precedesEditedRing(_ alarm: AlarmDefinition, at now: Date) -> Bool {
        guard separateBackupID != nil, let date = alarm.armedEditDate else { return false }
        return date <= now
    }
}

// MARK: - Regular registration after Stop

extension OverrideState {
    func isExhausted(
        at now: Date, registrations: [ScheduledAlarm]?, fireDate: (UUID) -> Date?
    ) -> Bool {
        restoreAnchorDate <= now && !bridgeAlarmIDs.contains { id in
            guard let date = fireDate(id), date > now else { return false }
            return registrations?.contains(where: { $0.id == id }) != false
        }
    }
}

extension AlarmIntentLifecycle {
    enum RestoreDecision { case leave, resetCount, cancelWeekly, register }

    static func restoreDecision(
        alarm: AlarmDefinition?, intentID: UUID, pending: Set<UUID>, session: WakeCheckSession?,
        bridgeDates: [UUID: Date], registrations: [ScheduledAlarm]?, now: Date, retry: Bool = false,
        pendingSnooze: Bool = false
    ) -> RestoreDecision {
        guard let alarm, !pendingSnooze, pending.contains(intentID) || pending.contains(alarm.id),
              !alarm.isNap else { return .leave }
        if let session, session.deadlineAt > now { return .leave }

        let schedule = registrations?.first { $0.id == alarm.id }?.schedule
        if alarm.isFullyDisabled {
            return schedule?.isRecurring == true || registrations == nil ? .cancelWeekly : .leave
        }
        guard alarm.isRepeating || alarm.changedWhileRunning else { return .leave }
        if case .fixed(let date) = schedule, date > now { return .leave }
        // A full edit or undo retains the firing bridge only for intent resolution.
        if alarm.changedWhileRunning {
            return alarm.armedEditDate == nil ? .register : .resetCount
        }
        if let override = alarm.activeOverride {
            if override.isExhausted(at: now, registrations: registrations, fireDate: { bridgeDates[$0] }) {
                return .register
            }
            return schedule?.isRecurring == true ? .cancelWeekly : .resetCount
        }
        guard registrations != nil else {
            return retry || alarm.snoozeCount > 0 || session != nil ? .register : .leave
        }
        return schedule?.isRecurring == true ? .resetCount : .register
    }

    // The Live Activities target has no AlarmStore. In the app, await its repair
    // before returning from the intent so a suspension cannot strand the slot.
    @MainActor static var repairAfterStop: (@MainActor (UUID, UserDefaults) async -> Bool)?

    @MainActor
    static func restoreRegularRing(
        parentID: UUID, intentID: UUID, persistence: AlarmPersistence,
        alarmManager: any AlarmManagerScheduling, defaults: UserDefaults = OpenAlarmSharedDefaults.userDefaults, resuming: Bool = false
    ) async {
        let references = AlertReferenceStore(defaults: defaults)
        for attempt in 0..<2 {
            let registrations = try? alarmManager.alarms
            let pending = persistence.loadPendingDisarmAlarmIDs()
            let now = Date.now
            var decision = RestoreDecision.leave
            var retired: OverrideState?
            var updated: AlarmDefinition?
            let saved = persistence.updateUserAlarms { alarms in
                guard let index = alarms.firstIndex(where: { $0.id == parentID }) else { return }
                var alarm = alarms[index]
                let ids = [parentID] + (alarm.activeOverride?.bridgeAlarmIDs ?? [])
                var bridgeDates: [UUID: Date] = [:]
                var pendingSnooze = false
                for id in ids {
                    let reference = references.reference(alarmKitID: id)
                    if reference?.isPendingSnooze(at: now) == true { pendingSnooze = true }
                    bridgeDates[id] = reference?.expectedFireDate
                }
                var session = persistence.loadWakeCheckSessions()[parentID]
                // On can reclaim an empty parent slot before Stop. A ringing bridge,
                // its snooze and a separate check backup still own their own IDs.
                if resuming {
                    guard !alarm.isFullyDisabled, alarm.changedWhileRunning, alarm.armedEditDate == nil,
                          let registrations, !registrations.contains(where: { $0.id == parentID }),
                          session?.backupID != parentID,
                          references.reference(alarmKitID: parentID)?.isPendingSnooze(at: now) != true else { return }
                    decision = .register
                    // Only the next registration gets a fresh allowance.
                    alarm.snoozeCount = 0
                    updated = alarm
                    return
                }
                // The edited ring can arrive before the preceding check deadline.
                if let previous = session, previous.precedesEditedRing(alarm, at: now) {
                    clearEarlierCheck(previous, alarm: &alarm, persistence: persistence, alarmManager: alarmManager, defaults: defaults)
                    session = nil
                } else if let session, let backup = session.separateBackupID, session.deadlineAt <= now {
                    cancelForRestore(backup, alarmManager: alarmManager, defaults: defaults)
                }
                decision = restoreDecision(
                    alarm: alarm, intentID: intentID, pending: pending,
                    session: session, bridgeDates: bridgeDates,
                    registrations: registrations, now: now, retry: attempt > 0, pendingSnooze: pendingSnooze
                )
                guard decision != .leave else { return }
                alarm.snoozeCount = 0
                if let date = alarm.armedEditDate, date <= now {
                    alarm.changedWhileRunning = false
                    alarm.armedEditDate = nil
                }
                retired = decision == .register ? alarm.activeOverride : nil
                if retired != nil {
                    if alarm.isSkippingNext { alarm.isEnabled = true }
                    alarm.activeOverride = nil
                    alarm.nextTriggerOverrideDate = nil
                }
                alarms[index] = alarm
                updated = alarm
            }
            guard saved, let alarm = updated else { return }
            if decision == .cancelWeekly {
                cancelForRestore(parentID, alarmManager: alarmManager, defaults: defaults)
            }
            guard decision == .register else { return }
            if let retired {
                let ids = Set(retired.bridgeAlarmIDs)
                // Retired bridge references expire after 24 hours. Keep one durable
                // challenge for the parent even if several bridges were stopped.
                if !pending.isDisjoint(with: ids) {
                    if ids.contains(intentID), let reference = references.reference(alarmKitID: intentID) {
                        references.record(reference, alarmKitID: parentID)
                    }
                    persistence.savePendingDisarmAlarmIDs(pending.subtracting(ids).union([parentID]))
                }
                for entry in registrations ?? [] where ids.contains(entry.id) {
                    cancelForRestore(entry.id, alarmManager: alarmManager, defaults: defaults)
                }
            }

            let shared = persistence.loadDefaultSharedSettings()
            let tone = references.reference(alarmKitID: intentID)?.ringtoneID
                ?? LastRingtoneStore.lastRingtoneID(forAlarm: parentID, defaults: defaults)
                ?? alarm.resolvedSharedSettings(defaults: shared).ringtoneID
            let settings = alarm.resolvedSharedSettings(defaults: shared)
            let ringtoneID = RingtoneCatalog.resolve(settings.selectedRingtoneIDs.contains(tone) ? tone : settings.ringtoneID).id
            func registration(_ model: AlarmDefinition, _ settings: SharedAlarmSettings) -> AlarmSchedulingRequest {
                .makeConfiguration(for: model, schedule: .runtimeSchedule(for: model),
                                   defaultSharedSettings: settings, ringtoneID: ringtoneID)
            }
            let request = registration(alarm, shared)
            cancelForRestore(parentID, alarmManager: alarmManager, defaults: defaults)
            do {
                try await alarmManager.scheduleAndRefreshWidget(id: parentID, configuration: request)
                IntentDiagnostics.alarm(.schedule, id: parentID, reason: "stop-rearm",
                                        at: alarm.trigger.diagnosticTime, defaults: defaults)
            } catch {
                IntentDiagnostics.alarm(.schedule, id: parentID, reason: "stop-rearm",
                                        at: alarm.trigger.diagnosticTime, error: error, defaults: defaults)
                continue
            }

            var needsRepair = false
            var enabled = false
            let committed = persistence.updateUserAlarms { alarms in
                guard let index = alarms.firstIndex(where: { $0.id == parentID }) else {
                    needsRepair = true
                    return
                }
                let current = alarms[index]
                enabled = current.isEnabled
                let stillPending = persistence.loadPendingDisarmAlarmIDs()
                let session = persistence.loadWakeCheckSessions()[parentID]
                let reloaded = registration(current, persistence.loadDefaultSharedSettings())
                guard reloaded.matchesParentRegistration(request),
                      resuming || stillPending.contains(intentID) || stillPending.contains(parentID),
                      (resuming && session?.backupID != parentID) || (session?.deadlineAt ?? .distantPast) <= .now else {
                    needsRepair = true
                    return
                }
                if current.changedWhileRunning {
                    if current.isRepeating {
                        if !resuming { alarms[index].changedWhileRunning = false }
                    } else {
                        alarms[index].armedEditDate = current.nextOneTimeDate(after: now)
                    }
                }
            }
            if committed && needsRepair {
                let repaired = await repairAfterStop?(parentID, defaults)
                if repaired != true, !enabled {
                    cancelForRestore(parentID, alarmManager: alarmManager, defaults: defaults)
                }
            }
            return
        }
    }

    @MainActor
    private static func cancelForRestore(
        _ id: UUID, alarmManager: any AlarmManagerScheduling, defaults: UserDefaults
    ) {
        try? alarmManager.stop(id: id)
        do {
            try alarmManager.cancelAndRefreshWidget(id: id)
            IntentDiagnostics.alarm(.cancel, id: id, reason: "stop-rearm", defaults: defaults)
        } catch {
            IntentDiagnostics.alarm(.cancel, id: id, reason: "stop-rearm", error: error, defaults: defaults)
        }
    }
}
