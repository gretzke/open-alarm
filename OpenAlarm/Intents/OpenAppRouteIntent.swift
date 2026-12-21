import AppIntents
import Foundation

// With two targets on one OpenIntent, iOS 26.5 asks Control Center to
// disambiguate the target and never calls perform().
struct OpenNewAlarmIntent: OpenIntent {
    enum NewAlarmTarget: String, AppEnum {
        case newAlarm

        static let typeDisplayRepresentation: TypeDisplayRepresentation = "alarm_editor_new_title"
        static let caseDisplayRepresentations: [Self: DisplayRepresentation] = [.newAlarm: "alarm_editor_new_title"]
    }

    static let title: LocalizedStringResource = "alarm_editor_new_title"
    static let isDiscoverable = false
    static var supportedModes: IntentModes { .foreground(.immediate) }

    @Parameter(title: "app_title", default: .newAlarm) var target: NewAlarmTarget

    @MainActor
    func perform() async throws -> some IntentResult {
        AppRouteInbox.shared.submit(.newAlarm)
        return .result()
    }
}

struct OpenNapIntent: OpenIntent {
    enum NapTarget: String, AppEnum {
        case newNap

        static let typeDisplayRepresentation: TypeDisplayRepresentation = "nap_default_alarm_label"
        static let caseDisplayRepresentations: [Self: DisplayRepresentation] = [.newNap: "nap_default_alarm_label"]
    }

    static let title: LocalizedStringResource = "nap_default_alarm_label"
    static let isDiscoverable = false
    static var supportedModes: IntentModes { .foreground(.immediate) }

    @Parameter(title: "app_title", default: .newNap) var target: NapTarget

    @MainActor
    func perform() async throws -> some IntentResult {
        AppRouteInbox.shared.submit(.newNap)
        return .result()
    }
}
