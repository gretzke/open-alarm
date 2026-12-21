import Foundation

struct WidgetSnapshot: Codable, Equatable, Sendable {
    static let nextAlarmKind = "com.gretzke.openalarm.widget.next-alarm"

    struct Ring: Codable, Equatable, Sendable {
        enum Schedule: Codable, Equatable, Sendable {
            case fixed(Date)
            case wallClock(hour: Int, minute: Int, repeatDays: [AlarmWeekday])
        }

        let alarmID: UUID
        let isNap: Bool
        let name: String
        let schedule: Schedule
        var startsAfter: Date? = nil
        var oneTimeReference: Date? = nil
    }

    private(set) var version = 1
    let publishedAt: Date
    var rings: [Ring]
    var timeZoneIdentifier = TimeZone.current.identifier
}

struct WidgetSnapshotStore: Sendable {
    static let key = "OPENALARM_WIDGET_SNAPSHOT"
    private nonisolated(unsafe) let defaults: UserDefaults

    init(defaults: UserDefaults = OpenAlarmSharedDefaults.userDefaults) {
        self.defaults = defaults
    }

    func read() -> WidgetSnapshot? {
        guard let data = defaults.data(forKey: Self.key),
              let snapshot = try? JSONDecoder().decode(WidgetSnapshot.self, from: data),
              snapshot.version == 1 else { return nil }
        return snapshot
    }

    func write(_ snapshot: WidgetSnapshot?) {
        defaults.set(snapshot.flatMap { try? JSONEncoder().encode($0) }, forKey: Self.key)
    }
}
