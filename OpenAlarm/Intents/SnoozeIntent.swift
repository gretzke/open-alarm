import AlarmKit
import AppIntents
import Foundation

struct SnoozeIntent: LiveActivityIntent {
    static var title: LocalizedStringResource = "intent_snooze_title"
    static var description = IntentDescription("intent_snooze_description")
    static var openAppWhenRun: Bool = false

    @Parameter(title: "alarmID")
    var alarmID: String

    init(alarmID: String) {
        self.alarmID = alarmID
    }

    init() {
        self.alarmID = ""
    }

    @MainActor
    func perform() async throws -> some IntentResult {
        guard let id = UUID(uuidString: alarmID) else {
            return .result()
        }

        let persistence = AlarmPersistence(defaults: OpenAlarmSharedDefaults.userDefaults)
        let defaultSharedSettings = persistence.loadDefaultSharedSettings()
        var alarms = persistence.loadUserAlarms()

        // Look up by direct ID first, then by bridge ID
        var index = alarms.firstIndex(where: { $0.id == id })
        if index == nil {
            index = alarms.firstIndex(where: { $0.activeOverride?.bridgeAlarmIDs.contains(id) == true })
        }
        guard let index else {
            try? AlarmManager.shared.stop(id: id)
            await WidgetSnapshotPublisher.flush()
            return .result()
        }

        var alarm = alarms[index]
        let effectiveDefaults: SharedAlarmSettings = alarm.isNap
            ? (persistence.loadNapDefaultSharedSettings() ?? defaultSharedSettings)
            : defaultSharedSettings
        let settings = alarm.resolvedSharedSettings(defaults: effectiveDefaults)
        let fired = AlertReferenceStore().reference(alarmKitID: id)
        let ringtoneID = RingtoneCatalog.resolve(
            fired?.ringtoneID
                ?? LastRingtoneStore.lastRingtoneID(forAlarm: alarm.id)
                ?? settings.ringtoneID
        ).id

        guard settings.canSnoozeAgain(currentCount: alarm.snoozeCount) else {
            // A snooze press that cannot snooze (stale configuration still
            // showing the button) must behave like a stop, not silently
            // consume the ring: queue the disarm first, crash-safe, so the
            // dismiss flow runs when the app opens.
            await AlarmIntentLifecycle.routeLimitReachedToDisarm(
                intentID: id,
                alarms: alarms,
                persistence: persistence,
                alarmManager: AlarmKitScheduler()
            )
            NotificationCenter.default.post(name: .disarmChallengeRequested, object: nil)
            let refresh = Task { await WidgetSnapshotPublisher.flush() }
            await requestForegroundEscalation()
            await refresh.value
            IntentDiagnostics.log("SnoozeIntent limit reached, routed to disarm id=\(id.uuidString)")
            return .result()
        }

        AlarmIntentLifecycle.clearEarlierDisarmForSnooze(
            alarm: &alarm, alarms: alarms, persistence: persistence, alarmManager: AlarmKitScheduler()
        )
        alarm.snoozeCount += 1
        alarm.updatedAt = .now

        let snoozeSeconds = settings.snoozeDurationMinutes == 0
            ? SchedulingConstants.debugSentinelSeconds
            : TimeInterval(settings.snoozeDurationMinutes * 60)
        let snoozeDate = Date.now.addingTimeInterval(snoozeSeconds)

        if alarm.isNap {
            alarm.fixedTriggerDate = snoozeDate
            alarm.pausedRemainingSeconds = nil
        }

        alarms[index] = alarm
        persistence.saveUserAlarms(alarms)
        AlertReferenceStore().record(
            AlertReference(
                expectedFireDate: snoozeDate,
                ringtoneID: ringtoneID,
                parentAlarmID: alarm.id,
                isSnooze: true
            ),
            alarmKitID: id
        )

        let isBridgeAlarm = alarm.activeOverride?.bridgeAlarmIDs.contains(id) == true
        let config: AlarmManager.AlarmConfiguration<OpenAlarmMetadata>
        if isBridgeAlarm {
            config = AlarmConfigurationBuilder.makeBridgeConfiguration(
                for: alarm,
                bridgeID: id,
                schedule: .fixed(snoozeDate),
                defaultSharedSettings: effectiveDefaults,
                ringtoneID: ringtoneID
            )
        } else {
            config = AlarmConfigurationBuilder.makeConfiguration(
                for: alarm,
                schedule: .fixed(snoozeDate),
                defaultSharedSettings: effectiveDefaults,
                ringtoneID: ringtoneID
            )
        }

        // Stop first, cancel, then schedule fresh
        try? AlarmManager.shared.stop(id: id)
        do {
            try AlarmManager.shared.cancel(id: id)
            if id == alarm.id { IntentDiagnostics.alarm(.cancel, id: id, reason: "snooze") }
        } catch {
            if id == alarm.id { IntentDiagnostics.alarm(.cancel, id: id, reason: "snooze", error: error) }
        }
        var needsForeground = false
        do {
            _ = try await AlarmManager.shared.schedule(id: id, configuration: config)
            if id == alarm.id { IntentDiagnostics.alarm(.schedule, id: id, reason: "snooze", at: snoozeDate.ISO8601Format()) }
        } catch {
            if alarm.isRepeating, isBridgeAlarm, let fired {
                AlertReferenceStore().record(fired, alarmKitID: id)
            } else {
                AlertReferenceStore().clear(alarmKitID: id)
            }
            if id == alarm.id { IntentDiagnostics.alarm(.schedule, id: id, reason: "snooze", at: snoozeDate.ISO8601Format(), error: error) }
            if alarm.isRepeating {
                await AlarmIntentLifecycle.routeLimitReachedToDisarm(
                    intentID: id, alarms: persistence.loadUserAlarms(), persistence: persistence,
                    alarmManager: AlarmKitScheduler()
                )
                NotificationCenter.default.post(name: .disarmChallengeRequested, object: nil)
                needsForeground = true
            }
        }

        let refresh = WidgetSnapshotPublisher.installed?.refresh()
        if needsForeground { await requestForegroundEscalation() }
        if alarm.isNap {
            NapCountdownLiveActivityManager.shared.sync(with: alarm)
        }

        await refresh?.value
        return .result()
    }

    private func requestForegroundEscalation() async {
        do {
            try await continueInForeground(alwaysConfirm: false)
            IntentDiagnostics.log("SnoozeIntent foreground success case=limit")
        } catch {
            IntentDiagnostics.log("SnoozeIntent foreground failed case=limit error=\((error as NSError).domain):\((error as NSError).code)")
        }
    }
}
