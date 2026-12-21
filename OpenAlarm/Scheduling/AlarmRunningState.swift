import Foundation

/// A single read can contain several reasons to protect the same alarm.
struct AlarmRunningState {
    enum Reason: Hashable {
        case ringing, snoozed, recentlyDue, tasks, wakeCheck
    }

    private(set) var reasons: Set<Reason> = []
    private(set) var retainedBridges: [UUID] = []

    func defersOff(settings: SharedAlarmSettings, persistence: AlarmPersistence) -> Bool {
        !reasons.isEmpty && (reasons.contains(.wakeCheck) || settings.wakeUpCheckEnabled
            || !persistence.effectiveTasks(from: settings).isEmpty)
    }

    func rowState(settings: SharedAlarmSettings) -> WidgetSnapshot.Row.State? {
        if reasons.contains(.ringing) { return .ringing }
        if reasons.contains(.tasks) { return settings.tasksEnabled && !settings.tasks.isEmpty ? .tasks : .stopped }
        if reasons.contains(.wakeCheck) { return .wakeCheck }
        if reasons.contains(.snoozed) { return .snoozed }
        return reasons.isEmpty ? nil : .ringing
    }

    init(
        alarm: UserAlarm, registrations: [ScheduledAlarm]?, references: [UUID: AlertReference],
        pendingParents: Set<UUID>, session: WakeCheckSession?, now: Date,
        awaitingMigration: Bool = false, additionalIDs: [UUID] = [], pendingIDs: Set<UUID> = [],
        calendar: Calendar = .autoupdatingCurrent
    ) {
        let bridges = alarm.activeOverride?.bridgeAlarmIDs ?? []
        for id in [alarm.id] + bridges + additionalIDs {
            let reference = references[id]
            let entry = registrations?.first { $0.id == id }
            let alerting = entry?.state == .alerting || (alarm.isRepeating && (id == alarm.id || bridges.contains(id))
                && entry.map { Self.isFiring($0, reference: reference, pending: pendingIDs, now: now, calendar: calendar) } == true)
            let due = registrations == nil && reference?.isRecentlyDue(at: now) == true
            let legacy = awaitingMigration && !alarm.isNap && alarm.snoozeCount > 0
                && reference.map { $0.expectedFireDate > now && $0.expectedFireDate.timeIntervalSince(now) <= 3600 } == true
            let snoozed = reference?.isPendingSnooze(at: now) == true || legacy
            if alerting { reasons.insert(.ringing) }
            if due { reasons.insert(.recentlyDue) }
            if snoozed { reasons.insert(.snoozed) }
            if (alerting || due || snoozed) && bridges.contains(id) { retainedBridges.append(id) }
        }
        if alarm.lifecycleState == .awaitingDisarmChallenge || pendingParents.contains(alarm.id) {
            reasons.insert(.tasks)
        }
        if session != nil { reasons.insert(.wakeCheck) }
    }

    static func isFiring(
        _ entry: ScheduledAlarm, reference: AlertReference?, pending: Set<UUID>, now: Date,
        calendar: Calendar = .autoupdatingCurrent
    ) -> Bool {
        guard entry.state == .scheduled, !pending.contains(entry.id),
              let date = occurrence(entry, through: now, calendar: calendar),
              (0...5).contains(now.timeIntervalSince(date)) else { return false }
        // This ring is over, or the alarm is newer, if the reference names the next one.
        // After travel the reference matches no local occurrence and proves nothing.
        guard let expected = reference?.expectedFireDate, expected > now,
              case .relative(let hour, let minute, let days) = entry.schedule else { return true }
        let next = BridgeDateCalculator.nextOccurrences(
            count: 1, hour: hour, minute: minute, repeatDays: days, after: now, calendar: calendar
        ).first
        return next.map { AlarmWidgetEvidence.sameOccurrence(expected, $0) } != true
    }

    static func occurrence(_ entry: ScheduledAlarm, through end: Date, calendar: Calendar) -> Date? {
        switch entry.schedule {
        case .fixed(let date): return date
        case .relative(let hour, let minute, let days):
            return BridgeDateCalculator.latestOccurrence(
                hour: hour, minute: minute, repeatDays: days, at: end, calendar: calendar
            )
        case nil: return nil
        }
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
