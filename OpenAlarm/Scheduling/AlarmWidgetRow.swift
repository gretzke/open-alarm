import CryptoKit
import Foundation
import os

enum AlarmWidgetTarget: String, CaseIterable, Sendable {
    case on, off, skipNext, undoSkip
}

@MainActor
enum AlarmWidgetAction {
    static var handler: ((UUID, AlarmWidgetTarget, String, Date?) async -> Void)?

    private nonisolated static let signposter = OSSignposter(subsystem: "com.gretzke.openalarm", category: "WidgetAction")

    static func perform(id: String, target: String, revision: String, occurrence: Date? = nil) async {
        // Repeated taps overlap, so each call needs its own intervals.
        let signpost = signposter.makeSignpostID()
        // On a cold launch the process age is the launch latency.
        signposter.emitEvent("Process age", id: signpost, "\(processAge, format: .fixed(precision: 3), privacy: .public) s")
        let action = signposter.beginInterval("Perform", id: signpost)
        defer { signposter.endInterval("Perform", action) }
        func handle() async {
            let interval = signposter.beginInterval("Handler", id: signpost)
            defer { signposter.endInterval("Handler", interval) }
            if let id = UUID(uuidString: id), let target = AlarmWidgetTarget(rawValue: target) {
                await handler?(id, target, revision, occurrence)
            }
        }
        guard let publisher = WidgetSnapshotPublisher.installed else { return await handle() }
        var refresh: OSSignpostIntervalState?
        await publisher.refresh {
            await handle()
            refresh = signposter.beginInterval("Refresh", id: signpost)
        }
        if let refresh { signposter.endInterval("Refresh", refresh) }
    }

    private static var processAge: TimeInterval {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var name = [CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()]
        guard sysctl(&name, UInt32(name.count), &info, &size, nil, 0) == 0 else { return -1 }
        let start = info.kp_proc.p_starttime
        return Date.now.timeIntervalSince1970 - Double(start.tv_sec) - Double(start.tv_usec) / 1_000_000
    }
}

extension WidgetSnapshot {
    struct Row: Codable, Equatable, Sendable, Identifiable {
        enum State: String, Codable, Sendable {
            case on, off, skipped, mismatch, ringing, snoozed, tasks, stopped, wakeCheck

            var label: String {
                switch self {
                case .on: String(localized: "widget_on")
                case .off: String(localized: "widget_off")
                case .skipped: String(localized: "widget_skipped")
                case .ringing: String(localized: "widget_ringing")
                case .snoozed: String(localized: "widget_snoozed")
                case .tasks: String(localized: "widget_tasks")
                case .stopped: String(localized: "widget_stopped")
                case .wakeCheck: String(localized: "widget_wake")
                case .mismatch: String(localized: "widget_mismatch")
                }
            }

            var running: Bool {
                switch self {
                case .on, .off, .skipped, .mismatch: false
                default: true
                }
            }

            var locked: Bool { running || self == .mismatch }
        }

        let id: UUID
        let hour: Int
        let minute: Int
        let repeatDays: [AlarmWeekday]
        var state: State
        var canSkip: Bool
        var skippedDate: Date?
        var nextOccurrence: Date?
        var revision: String

        func allows(_ target: AlarmWidgetTarget) -> Bool {
            switch target {
            case .on: state == .off
            case .off: state == .on || state == .skipped
            case .skipNext: state == .on && canSkip && !repeatDays.isEmpty
            case .undoSkip: state == .skipped
            }
        }

        static func visible(_ rows: [Self], slots: Int) -> [Self] {
            guard rows.count > slots else { return rows }
            let ordered = rows.filter { $0.state.running } + rows.filter { $0.state == .mismatch }
                + rows.filter { !$0.state.locked }
            return Array(ordered.prefix(max(0, slots - 1)))
        }

        static func revision(for alarm: UserAlarm) -> String {
            let override = alarm.activeOverride
            let values = [
                String(alarm.hour), String(alarm.minute), alarm.repeatDays.map { String($0.rawValue) }.joined(),
                String(alarm.isEnabled), override?.kind.rawValue ?? "",
                override?.bridgeAlarmIDs.map(\.uuidString).joined() ?? "",
                String(override?.restoreAnchorDate.timeIntervalSinceReferenceDate.bitPattern ?? 0),
                String(alarm.nextTriggerOverrideDate?.timeIntervalSinceReferenceDate.bitPattern ?? 0),
                String(alarm.updatedAt.timeIntervalSinceReferenceDate.bitPattern)
            ]
            return Data(SHA256.hash(data: Data(values.joined(separator: "|").utf8))).base64EncodedString()
        }
    }
}

/// Captured once per read, including references for bridges no longer in the model.
struct AlarmWidgetEvidence {
    static let ringLead: TimeInterval = 2
    private static let ringGrace: TimeInterval = 10

    /// A registration can still be scheduled while AlarmKit starts the ring.
    static func nearRing(
        _ registrations: [ScheduledAlarm], now: Date, calendar: Calendar = .autoupdatingCurrent
    ) -> Bool {
        let window = now.addingTimeInterval(-ringGrace)...now.addingTimeInterval(ringLead)
        let before = Date(timeIntervalSinceReferenceDate: window.lowerBound.timeIntervalSinceReferenceDate.nextDown)
        return registrations.contains { entry in
            let occurrence: Date?
            if case .relative(let hour, let minute, let days) = entry.schedule, days.isEmpty {
                occurrence = calendar.nextDate(
                    after: before, matching: DateComponents(hour: hour, minute: minute, second: 0),
                    matchingPolicy: .nextTime, repeatedTimePolicy: .first
                )
            } else {
                occurrence = AlarmRunningState.occurrence(entry, through: window.upperBound, calendar: calendar)
            }
            return occurrence.map(window.contains) ?? true
        }
    }

    static func sameOccurrence(_ date: Date, _ reference: Date) -> Bool {
        abs(date.timeIntervalSince(reference)) <= 1
    }

    private func matches(_ schedule: AlarmSchedule?, _ expected: AlarmSchedule) -> Bool {
        if case .fixed(let date) = schedule, case .fixed(let reference) = expected {
            return Self.sameOccurrence(date, reference)
        }
        return schedule == expected
    }

    var references: [UUID: AlertReference] = [:]
    var backstops: [UUID: UUID] = [:]
    var settings = SharedAlarmSettings.featureDefaults

    func ownedIDs(for alarm: UserAlarm, registrations: [ScheduledAlarm]) -> [UUID] {
        let ids = [alarm.id] + (alarm.activeOverride?.bridgeAlarmIDs ?? [])
        let others = registrations.map(\.id).filter {
            !ids.contains($0) && $0 != backstops[alarm.id] && references[$0]?.parentAlarmID == alarm.id
        }
        return ids + others.sorted { $0.uuidString < $1.uuidString }
    }

    func row(
        for alarm: UserAlarm, registrations: [ScheduledAlarm], session: WakeCheckSession?,
        pending: Set<UUID>, now: Date, calendar: Calendar = .autoupdatingCurrent
    ) -> WidgetSnapshot.Row {
        let ids = ownedIDs(for: alarm, registrations: registrations)
        let owned = registrations.filter { ids.contains($0.id) }
        let override = alarm.activeOverride
        let live = override.map { $0.restoreAnchorDate > now } == true
        let modified = live && override?.kind == .modifyNext
        let display = modified ? alarm.nextTriggerOverrideDate.flatMap { $0 > now ? $0 : nil } : nil

        var nextOccurrence: Date?
        func state() -> WidgetSnapshot.Row.State {
            var marks = references
            for registration in owned {
                guard let ref = marks[registration.id], AlarmRunningState.isLegacySnooze(
                    registration, alarm: alarm, reference: ref, session: session, now: now
                ) else { continue }
                marks[registration.id]?.isSnooze = true
            }
            let modelIDs = Set([alarm.id] + (override?.bridgeAlarmIDs ?? []))
            let extra = ids.filter { !modelIDs.contains($0) } + [backstops[alarm.id], session?.separateBackupID].compactMap { $0 }
            let parents = pending.map { ids.contains($0) ? alarm.id : references[$0]?.parentAlarmID ?? $0 }
            let running = AlarmRunningState(
                alarm: alarm, registrations: registrations, references: marks, pendingParents: Set(parents),
                session: session, now: now, additionalIDs: extra, pendingIDs: pending, calendar: calendar
            )
            if let state = running.rowState(settings: alarm.resolvedSharedSettings(defaults: settings)) {
                return state
            }

            let skipped = alarm.isSkippingNext
            if alarm.isFullyDisabled { return owned.isEmpty ? .off : .mismatch }
            guard let override else {
                guard owned.count == 1, let canonical = owned.first, canonical.id == alarm.id,
                      canonical.state == .scheduled, matches(canonical.schedule, .runtimeSchedule(for: alarm))
                else { return .mismatch }
                if alarm.isRepeating {
                    nextOccurrence = BridgeDateCalculator.nextOccurrences(
                        count: 1, hour: alarm.hour, minute: alarm.minute, repeatDays: alarm.repeatDays,
                        after: now, calendar: calendar
                    ).first
                }
                return .on
            }
            guard alarm.isRepeating else { return .mismatch }
            var earliest: Date?
            for registration in owned {
                guard override.bridgeAlarmIDs.contains(registration.id), registration.state == .scheduled,
                      case .fixed(let date) = registration.schedule else { return .mismatch }
                if date > now { earliest = min(earliest ?? date, date) }
            }
            let expected = BridgeDateCalculator.rebuiltBridgeDates(
                hour: alarm.hour, minute: alarm.minute, repeatDays: alarm.repeatDays, override: override,
                nextTriggerOverrideDate: alarm.nextTriggerOverrideDate, referenceDate: now, calendar: calendar
            ).first
            guard let earliest, let expected, Self.sameOccurrence(earliest, expected) else { return .mismatch }
            nextOccurrence = expected
            return skipped && live ? .skipped : .on
        }

        let value = state()
        return .init(id: alarm.id, hour: display.map { calendar.component(.hour, from: $0) } ?? alarm.hour,
                     minute: display.map { calendar.component(.minute, from: $0) } ?? alarm.minute,
                     repeatDays: alarm.repeatDays, state: value,
                     canSkip: value == .on && alarm.isRepeating && !modified,
                     skippedDate: value == .skipped ? override?.restoreAnchorDate : nil,
                     nextOccurrence: nextOccurrence, revision: WidgetSnapshot.Row.revision(for: alarm))
    }
}
