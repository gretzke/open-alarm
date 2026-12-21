import Foundation

enum AlarmIntentLifecycle {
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
        do {
            // Keyed by the PARENT id: the backstop's StopIntent carries the parent
            // UUID, so that's the pending-disarm id the reference lookup uses.
            AlertReferenceStore(defaults: defaults).record(
                AlertReference(
                    expectedFireDate: fireDate,
                    ringtoneID: ringtoneID,
                    // This overwrites the parent-keyed registration by design; the
                    // parent mapping remains identical while alertStartedAt updates.
                    parentAlarmID: alarm.id
                ),
                alarmKitID: alarm.id
            )
            try await alarmManager.schedule(id: newID, configuration: config)
        } catch {
            IntentDiagnostics.log("StopIntent backstop schedule retry id=\(newID.uuidString) parent=\(alarm.id.uuidString) error=\((error as NSError).domain):\((error as NSError).code)")
            try? alarmManager.stop(id: newID)
            try? alarmManager.cancel(id: newID)
            do {
                AlertReferenceStore(defaults: defaults).record(
                    AlertReference(
                        expectedFireDate: fireDate,
                        ringtoneID: ringtoneID,
                        // Preserve the same parent mapping on the retry overwrite.
                        parentAlarmID: alarm.id
                    ),
                    alarmKitID: alarm.id
                )
                try await alarmManager.schedule(id: newID, configuration: config)
            } catch {
                IntentDiagnostics.log("StopIntent backstop schedule failed id=\(newID.uuidString) parent=\(alarm.id.uuidString) error=\((error as NSError).domain):\((error as NSError).code)")
                return
            }
        }

        IntentDiagnostics.log("StopIntent backstop schedule success id=\(newID.uuidString) parent=\(alarm.id.uuidString)")
        BackstopSlotStore.set(backstopID: newID, forParent: alarm.id, defaults: defaults)

        if let previousBackstopID {
            try? alarmManager.stop(id: previousBackstopID)
            try? alarmManager.cancel(id: previousBackstopID)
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
            try? alarmManager.cancel(id: newID)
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
    static func clearEarlierDisarmForSnooze(
        alarm: inout AlarmDefinition, alarms: [AlarmDefinition], persistence: AlarmPersistence,
        alertReferenceStore: AlertReferenceStore = AlertReferenceStore()
    ) {
        let pending = persistence.loadPendingDisarmAlarmIDs()
        let remaining = pending.filter { id in
            resolveParentAlarm(
                for: id, in: alarms, persistence: persistence, alertReferenceStore: alertReferenceStore
            )?.alarm.id != alarm.id
        }
        if remaining != pending { persistence.savePendingDisarmAlarmIDs(remaining) }
        if alarm.lifecycleState == .awaitingDisarmChallenge { alarm.lifecycleState = .scheduled }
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
            try? alarmManager.cancel(id: backstopID)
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
        var alarms = persistence.loadUserAlarms()
        let previousCount = alarms.count
        alarms.removeAll { $0.id == napID }
        persistence.saveUserAlarms(alarms)
        if alarms.count < previousCount {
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
            try? alarmManager.cancel(id: backstopID)
        }

        try? alarmManager.stop(id: napID)
        do {
            try alarmManager.cancel(id: napID)
            IntentDiagnostics.alarm(.cancel, id: napID, reason: "nap-delete", defaults: defaults)
        } catch {
            IntentDiagnostics.alarm(.cancel, id: napID, reason: "nap-delete", error: error, defaults: defaults)
        }
    }
}

// MARK: - Regular registration after Stop

extension AlarmIntentLifecycle {
    enum RestoreDecision { case leave, resetCount, register }

    static func restoreDecision(
        alarm: AlarmDefinition?, intentID: UUID, pending: Set<UUID>, session: WakeCheckSession?,
        bridgeDates: [UUID: Date], registrations: [ScheduledAlarm]?, now: Date
    ) -> RestoreDecision {
        guard let alarm, pending.contains(intentID) || pending.contains(alarm.id),
              !alarm.isNap, alarm.isRepeating, alarm.isEnabled || alarm.isSkippingNext else { return .leave }
        if let session, session.deadlineAt > now { return .leave }

        if let override = alarm.activeOverride {
            if override.restoreAnchorDate > now { return .resetCount }
            for id in override.bridgeAlarmIDs {
                guard let date = bridgeDates[id], date > now else { continue }
                if registrations?.contains(where: { $0.id == id }) != false { return .resetCount }
            }
        }

        guard let registrations else {
            return alarm.snoozeCount > 0 || session != nil || alarm.activeOverride != nil ? .register : .leave
        }
        switch registrations.first(where: { $0.id == alarm.id })?.schedule {
        case .recurring: return .resetCount
        case .fixed(let date) where date > now: return .leave
        default: return .register
        }
    }

    enum ParentSlot: Equatable {
        case regular(AlarmSchedule)
        case backup(Date)
        case empty
    }

    static func parentSlot(alarm: AlarmDefinition?, session: WakeCheckSession?, now: Date) -> ParentSlot {
        guard let alarm else { return .empty }
        if let session, session.deadlineAt > now { return .backup(session.deadlineAt) }
        guard alarm.isEnabled, alarm.isRepeating, alarm.activeOverride == nil else { return .empty }
        return .regular(.runtimeSchedule(for: alarm))
    }

    @MainActor
    static func restoreRegularRing(
        parentID: UUID, intentID: UUID, persistence: AlarmPersistence,
        alarmManager: any AlarmManagerScheduling, defaults: UserDefaults = OpenAlarmSharedDefaults.userDefaults
    ) async {
        let references = AlertReferenceStore(defaults: defaults)
        for _ in 0..<2 {
            let registrations = try? alarmManager.alarms
            var alarms = persistence.loadUserAlarms()
            guard let index = alarms.firstIndex(where: { $0.id == parentID }) else { return }
            var alarm = alarms[index]
            let pending = persistence.loadPendingDisarmAlarmIDs()
            var bridgeDates: [UUID: Date] = [:]
            for id in alarm.activeOverride?.bridgeAlarmIDs ?? [] {
                bridgeDates[id] = references.reference(alarmKitID: id)?.expectedFireDate
            }
            let decision = restoreDecision(
                alarm: alarm, intentID: intentID, pending: pending,
                session: persistence.loadWakeCheckSessions()[parentID], bridgeDates: bridgeDates,
                registrations: registrations, now: .now
            )
            guard decision != .leave else { return }
            alarm.snoozeCount = 0
            let retired = decision == .register ? alarm.activeOverride : nil
            if retired != nil {
                if alarm.isSkippingNext { alarm.isEnabled = true }
                alarm.activeOverride = nil
                alarm.nextTriggerOverrideDate = nil
            }
            if alarm != alarms[index] {
                alarms[index] = alarm
                persistence.saveUserAlarms(alarms)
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

            let written = ParentSlot.regular(.runtimeSchedule(for: alarm))
            let tone = references.reference(alarmKitID: intentID)?.ringtoneID
                ?? LastRingtoneStore.lastRingtoneID(forAlarm: parentID, defaults: defaults)
            guard await writeSlot(
                written, id: parentID, alarm: alarm, tone: tone, persistence: persistence,
                alarmManager: alarmManager, defaults: defaults
            ) else { continue }

            // The store may have completed the challenge or edited the alarm
            // during schedule. Pending IDs alone cannot tell who owns the slot.
            let current = persistence.loadUserAlarms().first { $0.id == parentID }
            let session = persistence.loadWakeCheckSessions()[parentID]
            let expected = parentSlot(alarm: current, session: session, now: .now)
            if expected != written {
                _ = await writeSlot(
                    expected, id: parentID, alarm: current, tone: session?.ringtoneID ?? tone,
                    persistence: persistence, alarmManager: alarmManager, defaults: defaults
                )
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
            try alarmManager.cancel(id: id)
            IntentDiagnostics.alarm(.cancel, id: id, reason: "stop-rearm", defaults: defaults)
        } catch {
            IntentDiagnostics.alarm(.cancel, id: id, reason: "stop-rearm", error: error, defaults: defaults)
        }
    }

    @MainActor
    private static func writeSlot(
        _ slot: ParentSlot, id: UUID, alarm: AlarmDefinition?, tone: String?,
        persistence: AlarmPersistence, alarmManager: any AlarmManagerScheduling, defaults: UserDefaults
    ) async -> Bool {
        cancelForRestore(id, alarmManager: alarmManager, defaults: defaults)
        guard let alarm else { return true }
        let shared = persistence.loadDefaultSharedSettings()
        let settings = alarm.resolvedSharedSettings(defaults: shared)
        let ringtone = RingtoneCatalog.resolve(tone ?? settings.ringtoneID).id
        let request: AlarmSchedulingRequest
        let at: String
        switch slot {
        case .regular(let schedule):
            request = .makeConfiguration(
                for: alarm, schedule: schedule, defaultSharedSettings: shared, ringtoneID: ringtone
            )
            at = alarm.trigger.diagnosticTime
        case .backup(let deadline):
            request = .makeWakeCheckBackupConfiguration(
                for: alarm, deadlineAt: deadline, resolvedSettings: settings, ringtoneID: ringtone
            )
            at = deadline.ISO8601Format()
        case .empty: return true
        }
        do {
            try await alarmManager.schedule(id: id, configuration: request)
            IntentDiagnostics.alarm(.schedule, id: id, reason: "stop-rearm", at: at, defaults: defaults)
            return true
        } catch {
            IntentDiagnostics.alarm(.schedule, id: id, reason: "stop-rearm", at: at, error: error, defaults: defaults)
            return false
        }
    }
}
