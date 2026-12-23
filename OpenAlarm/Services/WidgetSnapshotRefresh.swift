import AlarmKit
import UIKit
import WidgetKit

@MainActor
enum WidgetSnapshotRefresh {
    static func install() {
        let store = WidgetSnapshotStore()
        let reload: @Sendable () -> Void = {
            WidgetCenter.shared.reloadTimelines(ofKind: WidgetSnapshot.nextAlarmKind)
            WidgetCenter.shared.reloadTimelines(ofKind: WidgetSnapshot.alarmListKind)
        }
        #if DEBUG && targetEnvironment(simulator)
        let arguments = ProcessInfo.processInfo.arguments
        let defaults = UserDefaults.standard
        let key = "uitestSeedWidget"
        let explicit = arguments.firstIndex(of: key).flatMap { arguments.dropFirst($0 + 1).first }
        if let explicit {
            defaults.set(explicit, forKey: key)
            store.write(seed(explicit))
            reload()
        }
        if let name = defaults.string(forKey: key) {
            // A background intent launch has no launch arguments. A normal
            // foreground launch ends the seed, retaining the tapped editor ID.
            seededRows = store.read()?.rows ?? []
            AlarmWidgetAction.handler = { id, target, revision, occurrence in
                defer { reload() }
                if name == "list-slow" { try? await Task.sleep(for: .seconds(3)) }
                guard var snapshot = store.read(),
                      let index = snapshot.rows.firstIndex(where: { $0.id == id && $0.revision == revision }),
                      snapshot.rows[index].allows(target) else { return }
                var row = snapshot.rows[index]
                row.state = target == .off ? .off : target == .skipNext ? .skipped : .on
                row.canSkip = row.state == .on && !row.repeatDays.isEmpty
                row.skippedDate = row.state == .skipped ? occurrence : nil
                row.nextOccurrence = nextOccurrence(row)
                row.revision = UUID().uuidString
                snapshot.rows[index] = row
                seededRows = snapshot.rows
                store.write(snapshot)
            }
            if explicit == nil {
                _ = NotificationCenter.default.addObserver(
                    forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main
                ) { _ in
                    Task { @MainActor in
                        guard UserDefaults.standard.string(forKey: key) != nil else { return }
                        UserDefaults.standard.removeObject(forKey: key)
                        install()
                    }
                }
            }
            return
        }
        #endif

        AlarmWidgetAction.handler = { id, target, revision, occurrence in
            await AlarmStore.shared.performWidgetAction(id: id, target: target, revision: revision, occurrence: occurrence)
        }
        let publisher = WidgetSnapshotPublisher(store: store, read: {
            let registrations = try AlarmManager.shared.alarms.map(AlarmKitScheduler.snapshot)
            return try AlarmPersistence.shared.widgetSnapshot(registrations: registrations, now: .now)
        }, reload: reload)
        WidgetSnapshotPublisher.installed = publisher
        publisher.observeChanges(in: .default, significantTimeChange: UIApplication.significantTimeChangeNotification)
        publisher.refresh()
    }

    static func enteredBackground() {
        guard let publisher = WidgetSnapshotPublisher.installed else { return }
        let application = UIApplication.shared
        var token = UIBackgroundTaskIdentifier.invalid
        @MainActor func end() {
            guard token != .invalid else { return }
            application.endBackgroundTask(token)
            token = .invalid
        }
        token = application.beginBackgroundTask(withName: "Widget snapshot") { end() }
        Task {
            await publisher.refresh(force: true).value
            end()
        }
    }

    #if DEBUG && targetEnvironment(simulator)
    private static var seededRows: [WidgetSnapshot.Row] = []

    static func seededAlarm(id: UUID) -> UserAlarm? {
        guard let row = seededRows.first(where: { $0.id == id && !$0.state.running }) else { return nil }
        return UserAlarm(id: id, trigger: .time(hour: row.hour, minute: row.minute),
                         recurrence: row.repeatDays.isEmpty ? .none : .weekly(row.repeatDays),
                         isEnabled: row.state != .off)
    }

    private static func nextOccurrence(_ row: WidgetSnapshot.Row) -> Date? {
        BridgeDateCalculator.nextOccurrences(count: 1, hour: row.hour, minute: row.minute,
                                             repeatDays: row.repeatDays, after: row.skippedDate ?? .now, calendar: .current).first
    }

    private static func listSeed(_ state: String) -> WidgetSnapshot {
        func sample(_ hour: Int, _ minute: Int, _ days: [AlarmWeekday], _ state: WidgetSnapshot.Row.State) -> WidgetSnapshot.Row {
            var row = WidgetSnapshot.Row(id: UUID(), hour: hour, minute: minute, repeatDays: days, state: state,
                                         canSkip: state == .on && !days.isEmpty, revision: UUID().uuidString)
            if state == .skipped { row.skippedDate = nextOccurrence(row) }
            row.nextOccurrence = nextOccurrence(row)
            return row
        }
        var rows = [
            sample(6, 45, [.monday, .tuesday, .wednesday, .thursday, .friday], .on),
            sample(7, 0, AlarmWeekday.allCases, .skipped),
            sample(7, 30, [], .off),
            sample(8, 5, [.saturday, .sunday], .on),
            sample(10, 30, [.monday, .wednesday, .friday], .on),
            sample(22, 30, [], .on)
        ]
        switch state {
        case "list-soon":
            let time = Calendar.current.dateComponents([.hour, .minute], from: Date.now.addingTimeInterval(468 * 60))
            let daily = sample(time.hour ?? 0, time.minute ?? 0, AlarmWeekday.allCases, .on)
            let ring = WidgetSnapshot.Ring(alarmID: daily.id, isNap: false, name: "",
                                           schedule: .wallClock(hour: daily.hour, minute: daily.minute, repeatDays: daily.repeatDays))
            return WidgetSnapshot(publishedAt: .now, rings: [ring], rows: [daily, rows[2], rows[1]])
        case "list-empty": rows = []
        case "list-one": rows = [rows[0]]
        case "list-strip": rows = [sample(6, 45, AlarmWeekday.allCases.filter { $0 != .friday }, .off)]
        case "list-two": rows = [rows[1], rows[2]]
        case "list-overflow":
            rows.insert(sample(11, 45, [], .on), at: 5)
            rows.insert(sample(13, 30, [], .off), at: 6)
        case "list-active":
            rows = zip(rows, [WidgetSnapshot.Row.State.ringing, .snoozed, .tasks, .wakeCheck, .stopped]).map {
                sample($0.hour, $0.minute, $0.repeatDays, $1)
            }
        case "list-tasks": rows = [sample(7, 30, [], .tasks), sample(8, 5, [.saturday, .sunday], .wakeCheck)]
        case "list-stopped": rows = [sample(10, 30, [.monday, .wednesday, .friday], .stopped)]
        case "list-mismatch": rows = [sample(6, 45, AlarmWeekday.allCases, .mismatch), rows[2]]
        default: break
        }
        return WidgetSnapshot(publishedAt: .now, rings: [], rows: rows)
    }

    private static func seed(_ state: String) -> WidgetSnapshot? {
        let now = Date.now
        let single = WidgetSnapshot.Ring(
            alarmID: UUID(), isNap: false, name: String(localized: "widget_sample_name"),
            schedule: .wallClock(hour: 7, minute: 0, repeatDays: AlarmWeekday.allCases)
        )
        let nap = WidgetSnapshot.Ring(
            alarmID: UUID(), isNap: true, name: String(localized: "nap_default_alarm_label"),
            schedule: .fixed(now.addingTimeInterval(1200))
        )
        let rings: [WidgetSnapshot.Ring]
        switch state {
        case "list", "list-soon", "list-slow", "list-overflow", "list-active", "list-tasks", "list-stopped",
             "list-mismatch", "list-one", "list-two", "list-strip", "list-empty":
            return listSeed(state)
        case "none": rings = []
        case "one": rings = [single]
        case "next-2h", "next-1h", "next-40m", "next-9h30", "next-539m", "next-many":
            let minutes: [Double] = [
                "next-1h": [62], "next-40m": [41], "next-9h30": [571], "next-539m": [539], "next-many": [136, 226, 736]
            ][state] ?? [136]
            let calendar = Calendar.current
            rings = minutes.map {
                let time = calendar.dateComponents([.hour, .minute], from: now.addingTimeInterval($0 * 60))
                return .init(alarmID: UUID(), isNap: false, name: single.name,
                             schedule: .wallClock(hour: time.hour ?? 0, minute: time.minute ?? 0,
                                                  repeatDays: AlarmWeekday.allCases))
            }
        case "nap": rings = [nap]
        case "many":
            rings = [single, nap, .init(alarmID: UUID(), isNap: false, name: "",
                                       schedule: .wallClock(hour: 22, minute: 30, repeatDays: AlarmWeekday.allCases))]
        default: return nil
        }
        return WidgetSnapshot(publishedAt: now, rings: rings)
    }
    #endif
}
