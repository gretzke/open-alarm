import AlarmKit
import UIKit
import WidgetKit

@MainActor
enum WidgetSnapshotRefresh {
    static func install() {
        let store = WidgetSnapshotStore()
        let reload: @Sendable () -> Void = {
            WidgetCenter.shared.reloadTimelines(ofKind: WidgetSnapshot.nextAlarmKind)
        }
        #if DEBUG && targetEnvironment(simulator)
        let arguments = ProcessInfo.processInfo.arguments
        if let index = arguments.firstIndex(of: "uitestSeedWidget"), index + 1 < arguments.count {
            store.write(seed(arguments[index + 1]))
            reload()
            return
        }
        #endif

        let publisher = WidgetSnapshotPublisher(store: store, read: {
            let registrations = try AlarmManager.shared.alarms.map(AlarmKitScheduler.snapshot)
            return try AlarmPersistence.shared.widgetSnapshot(registrations: registrations, now: .now)
        }, reload: reload)
        WidgetSnapshotPublisher.installed = publisher
        for name in [Notification.Name.alarmDataDidChange, UIApplication.significantTimeChangeNotification,
                     .NSSystemTimeZoneDidChange] {
            let force = name != .alarmDataDidChange
            // Observers have the same lifetime as the application.
            _ = NotificationCenter.default.addObserver(forName: name, object: nil, queue: nil) { _ in
                Task { @MainActor in publisher.refresh(force: force) }
            }
        }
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
        case "none": rings = []
        case "one": rings = [single]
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
