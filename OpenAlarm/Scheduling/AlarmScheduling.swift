import Foundation

/// The runtime state needed by the app, independent of AlarmKit's value types.
struct ScheduledAlarm: Sendable {
    enum State: Equatable, Sendable {
        case scheduled
        case countdown
        case paused
        case alerting
        case unknown
    }

    let id: UUID
    let state: State
    var schedule: AlarmSchedule?
}

extension AlarmTrigger {
    var diagnosticTime: String {
        switch self {
        case .fixed(let date): date.ISO8601Format()
        case .time(let hour, let minute): String(format: "%02d:%02d", hour, minute)
        }
    }
}

enum AlarmSchedule: Equatable, Sendable {
    case fixed(Date)
    case relative(hour: Int, minute: Int, repeatDays: [AlarmWeekday])

    var isRecurring: Bool {
        guard case .relative(_, _, let days) = self else { return false }
        return !days.isEmpty
    }

    static func runtimeSchedule(for alarm: AlarmDefinition) -> Self {
        if (alarm.isNap || alarm.isTryOut), let fixedDate = alarm.fixedTriggerDate {
            return .fixed(fixedDate)
        }
        return .relative(hour: alarm.hour, minute: alarm.minute, repeatDays: alarm.sortedRepeatDays)
    }
}

/// A request is converted to the real AlarmKit configuration by AlarmKitScheduler.
enum AlarmSchedulingRequest: Sendable {
    case primary(AlarmDefinition, AlarmSchedule, SharedAlarmSettings, forceDisableSnooze: Bool, ringtoneID: String?)
    case bridge(AlarmDefinition, bridgeID: UUID, AlarmSchedule, SharedAlarmSettings, ringtoneID: String?)
    case wakeCheckBackup(AlarmDefinition, deadlineAt: Date, SharedAlarmSettings, ringtoneID: String?)
    case forceClose(AlarmDefinition, fireAt: Date, SharedAlarmSettings, ringtoneID: String?)

    // Opening the challenge updates bookkeeping without changing the next ring.
    func matchesParentRegistration(_ other: Self) -> Bool {
        func sameAlarm(_ lhs: AlarmDefinition, _ rhs: AlarmDefinition) -> Bool {
            var copy = lhs
            copy.lifecycleState = rhs.lifecycleState
            copy.updatedAt = rhs.updatedAt
            copy.snoozeCount = rhs.snoozeCount
            return copy == rhs
        }
        switch (self, other) {
        case let (.primary(a, schedule, defaults, disabled, tone), .primary(b, next, settings, force, sound)):
            return schedule == next && defaults == settings && disabled == force && tone == sound && sameAlarm(a, b)
        case let (.wakeCheckBackup(a, date, settings, tone), .wakeCheckBackup(b, next, updated, sound)):
            return date == next && settings == updated && tone == sound && sameAlarm(a, b)
        default:
            return false
        }
    }

    static func makeConfiguration(
        for alarm: AlarmDefinition,
        schedule: AlarmSchedule,
        defaultSharedSettings: SharedAlarmSettings,
        forceDisableSnooze: Bool = false,
        ringtoneID: String? = nil
    ) -> Self {
        .primary(alarm, schedule, defaultSharedSettings, forceDisableSnooze: forceDisableSnooze, ringtoneID: ringtoneID)
    }

    static func makeBridgeConfiguration(
        for alarm: AlarmDefinition,
        bridgeID: UUID,
        schedule: AlarmSchedule,
        defaultSharedSettings: SharedAlarmSettings,
        ringtoneID: String? = nil
    ) -> Self {
        .bridge(alarm, bridgeID: bridgeID, schedule, defaultSharedSettings, ringtoneID: ringtoneID)
    }

    static func makeWakeCheckBackupConfiguration(
        for alarm: AlarmDefinition,
        deadlineAt: Date,
        resolvedSettings: SharedAlarmSettings,
        ringtoneID: String? = nil
    ) -> Self {
        .wakeCheckBackup(alarm, deadlineAt: deadlineAt, resolvedSettings, ringtoneID: ringtoneID)
    }

    static func makeForceCloseAlarmConfiguration(
        for alarm: AlarmDefinition,
        fireAt: Date,
        resolvedSettings: SharedAlarmSettings,
        ringtoneID: String? = nil
    ) -> Self {
        .forceClose(alarm, fireAt: fireAt, resolvedSettings, ringtoneID: ringtoneID)
    }
}

@MainActor
protocol AlarmManagerScheduling: AnyObject {
    var alarms: [ScheduledAlarm] { get throws }
    func alarmUpdatesForStore() -> AsyncStream<[ScheduledAlarm]>?
    func schedule(id: UUID, configuration: AlarmSchedulingRequest) async throws
    func stop(id: UUID) throws
    func cancel(id: UUID) throws
}

extension AlarmManagerScheduling {
    // A save can publish before AlarmKit finishes writing. Read again after the
    // attempt, even if a stop succeeded and the following cancel threw.
    func scheduleAndRefreshWidget(id: UUID, configuration: AlarmSchedulingRequest) async throws {
        defer { WidgetSnapshotPublisher.installed?.refresh() }
        try await schedule(id: id, configuration: configuration)
    }

    func cancelAndRefreshWidget(id: UUID) throws {
        defer { WidgetSnapshotPublisher.installed?.refresh() }
        try cancel(id: id)
    }
}
