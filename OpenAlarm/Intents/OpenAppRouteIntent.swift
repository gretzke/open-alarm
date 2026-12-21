import AppIntents
import Foundation

enum AppRouteTarget: String, AppEnum {
    case newAlarm
    case newNap

    static let typeDisplayRepresentation: TypeDisplayRepresentation = "app_title"
    static let caseDisplayRepresentations: [Self: DisplayRepresentation] = [
        .newAlarm: "alarm_editor_new_title",
        .newNap: "nap_default_alarm_label"
    ]
}

struct OpenAppRouteIntent: OpenIntent {
    static let title: LocalizedStringResource = "app_title"
    static let isDiscoverable = false
    static var supportedModes: IntentModes { .foreground(.immediate) }

    @Parameter(title: "app_title") var target: AppRouteTarget

    init() {}

    init(target: AppRouteTarget) {
        self.target = target
    }

    @MainActor
    func perform() async throws -> some IntentResult {
        AppRouteInbox.shared.submit(target == .newAlarm ? .newAlarm : .newNap)
        return .result()
    }
}
