import AppIntents
import Foundation

struct AlarmWidgetActionIntent: LiveActivityIntent {
    static let title: LocalizedStringResource = "widget_alarm_list"
    static let authenticationPolicy: IntentAuthenticationPolicy = .requiresLocalDeviceAuthentication
    static let isDiscoverable = false
    static let openAppWhenRun = false

    @Parameter(title: "alarmID") var alarmID: String
    @Parameter(title: "widget_action") var target: String
    @Parameter(title: "widget_revision") var revision: String
    @Parameter(title: "widget_occurrence") var occurrence: Date?

    init() {}

    init(row: WidgetSnapshot.Row, target: AlarmWidgetTarget) {
        alarmID = row.id.uuidString
        self.target = target.rawValue
        revision = row.revision
        occurrence = target == .skipNext ? row.nextOccurrence : nil
    }

    func perform() async -> some IntentResult {
        await AlarmWidgetAction.perform(id: alarmID, target: target, revision: revision, occurrence: occurrence)
        return .result()
    }
}
