import Foundation

enum WidgetSnapshotBuilder {
    static func make(
        registrations: [ScheduledAlarm], alarms: [UserAlarm], sessions: [UUID: WakeCheckSession],
        pendingDisarmIDs: Set<UUID>, now: Date
    ) -> WidgetSnapshot {
        let registered = Dictionary(grouping: registrations, by: \.id)
        var rings: [WidgetSnapshot.Ring] = []
        for alarm in alarms where !alarm.isTryOut {
            let bridges = alarm.activeOverride?.bridgeAlarmIDs ?? []
            let ids = [alarm.id] + bridges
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
        return WidgetSnapshot(publishedAt: now, rings: rings)
    }
}
