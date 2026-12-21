import Foundation

enum WidgetSnapshotBuilder {
    static func make(
        registrations: [ScheduledAlarm], alarms: [UserAlarm], sessions: [UUID: WakeCheckSession],
        pendingDisarmIDs: Set<UUID>, now: Date, evidence: AlarmWidgetEvidence = .init()
    ) -> WidgetSnapshot {
        let registered = Dictionary(grouping: registrations, by: \.id)
        var rings: [WidgetSnapshot.Ring] = []
        let rows = alarms.filter { $0.type == .regular }.sorted(by: UserAlarm.orderedByTime).map {
            evidence.row(for: $0, registrations: registrations, session: sessions[$0.id],
                         pending: pendingDisarmIDs, now: now)
        }
        for alarm in alarms where !alarm.isTryOut {
            let ids = evidence.ownedIDs(for: alarm, registrations: registrations).filter { id in
                if id == alarm.id || alarm.activeOverride?.bridgeAlarmIDs.contains(id) == true { return true }
                // Identify a surviving bridge by both its owner and original date.
                guard id != sessions[alarm.id]?.separateBackupID,
                      let date = evidence.references[id]?.expectedFireDate,
                      case .fixed(let registeredDate) = registered[id]?.first?.schedule else { return false }
                return AlarmWidgetEvidence.sameOccurrence(date, registeredDate)
            }
            let armedEdit = alarm.armedEditDate.map { $0 > now } == true
            let session = armedEdit ? nil : sessions[alarm.id]
            if let session {
                guard alarm.isRepeating, !alarm.isNap else { continue }
                if alarm.isEnabled, alarm.activeOverride == nil, now < session.deadlineAt {
                    rings.append(.init(
                        alarmID: alarm.id, isNap: false, name: alarm.name,
                        schedule: .wallClock(hour: alarm.hour, minute: alarm.minute, repeatDays: alarm.repeatDays),
                        startsAfter: session.deadlineAt
                    ))
                }
            }

            let disarming = alarm.lifecycleState == .awaitingDisarmChallenge || !pendingDisarmIDs.isDisjoint(with: ids)
            for id in ids {
                for registration in registered[id] ?? [] {
                    // Stop can replace the backup with the weekly registration
                    // while the expired session still awaits task completion.
                    if let session, id == alarm.id,
                       now < session.deadlineAt || registration.schedule?.isRecurring != true { continue }
                    let schedule: WidgetSnapshot.Ring.Schedule
                    switch registration.schedule {
                    case .fixed(let date):
                        guard registration.state == .scheduled, date > now else { continue }
                        schedule = .fixed(date)
                    case .relative(let hour, let minute, let days):
                        if alarm.isFullyDisabled && !days.isEmpty { continue }
                        // A ringing parent can stay until Stop while bridges own all future rings.
                        if registration.state == .alerting, id == alarm.id, alarm.activeOverride != nil,
                           !alarm.changedWhileRunning { continue }
                        if days.isEmpty {
                            guard registration.state == .scheduled, !disarming || armedEdit else { continue }
                        }
                        schedule = .wallClock(hour: hour, minute: minute, repeatDays: days)
                    case nil: continue
                    }
                    rings.append(.init(alarmID: alarm.id, isNap: alarm.isNap, name: alarm.name, schedule: schedule))
                }
            }
        }
        return WidgetSnapshot(publishedAt: now, rings: rings, rows: rows)
    }
}
