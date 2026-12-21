import Foundation

/// A single read can contain several reasons to protect the same alarm.
struct AlarmRunningState {
    enum Reason: Hashable {
        case ringing, snoozed, recentlyDue, tasks, wakeCheck
    }

    private(set) var reasons: Set<Reason> = []
    private(set) var retainedBridges: [UUID] = []

    init(
        alarm: UserAlarm, registrations: [ScheduledAlarm]?, references: [UUID: AlertReference],
        pendingParents: Set<UUID>, session: WakeCheckSession?, now: Date,
        awaitingMigration: Bool = false, additionalIDs: [UUID] = []
    ) {
        let bridges = alarm.activeOverride?.bridgeAlarmIDs ?? []
        for id in [alarm.id] + bridges + additionalIDs {
            let reference = references[id]
            let alerting = registrations?.contains { $0.id == id && $0.state == .alerting } == true
            let due = registrations == nil && reference?.isRecentlyDue(at: now) == true
            let legacy = awaitingMigration && !alarm.isNap && alarm.snoozeCount > 0
                && reference.map { $0.expectedFireDate > now && $0.expectedFireDate.timeIntervalSince(now) <= 3600 } == true
            let snoozed = reference?.isPendingSnooze(at: now) == true || legacy
            if alerting { reasons.insert(.ringing) }
            if due { reasons.insert(.recentlyDue) }
            if snoozed { reasons.insert(.snoozed) }
            if (alerting || due || snoozed) && id != alarm.id { retainedBridges.append(id) }
        }
        if alarm.lifecycleState == .awaitingDisarmChallenge || pendingParents.contains(alarm.id) {
            reasons.insert(.tasks)
        }
        if session != nil { reasons.insert(.wakeCheck) }
    }

    /// Older installations recorded the date without the snooze flag.
    static func isLegacySnooze(
        _ entry: ScheduledAlarm, alarm: UserAlarm, reference: AlertReference,
        session: WakeCheckSession?, now: Date
    ) -> Bool {
        guard alarm.snoozeCount > 0, !alarm.isNap, case .fixed(let date) = entry.schedule,
              date > now, session?.backupID != entry.id, reference.isSnooze == nil,
              abs(reference.expectedFireDate.timeIntervalSince(date)) < 1 else { return false }
        if entry.id == alarm.id { return true }
        guard date.timeIntervalSince(now) <= 3600, alarm.isRepeating,
              let override = alarm.activeOverride, override.bridgeAlarmIDs.contains(entry.id) else { return false }
        return !BridgeDateCalculator.rebuiltBridgeDates(
            hour: alarm.hour, minute: alarm.minute, repeatDays: alarm.repeatDays,
            override: override, nextTriggerOverrideDate: alarm.nextTriggerOverrideDate, referenceDate: now
        ).contains(reference.expectedFireDate)
    }
}
