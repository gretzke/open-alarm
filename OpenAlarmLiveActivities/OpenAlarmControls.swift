import SwiftUI
import WidgetKit

struct NewAlarmControl: ControlWidget {
    var body: some ControlWidgetConfiguration {
        StaticControlConfiguration(kind: "com.gretzke.openalarm.control.new-alarm") {
            ControlWidgetButton(action: OpenAppRouteIntent(target: .newAlarm)) {
                Label("alarm_editor_new_title", systemImage: "alarm")
            }
            .tint(OAColor.actionCyan)
        }
        .displayName("alarm_editor_new_title")
    }
}

struct NapControl: ControlWidget {
    var body: some ControlWidgetConfiguration {
        StaticControlConfiguration(kind: "com.gretzke.openalarm.control.nap") {
            ControlWidgetButton(action: OpenAppRouteIntent(target: .newNap)) {
                Label("nap_default_alarm_label", systemImage: "zzz")
            }
            .tint(OAColor.actionCyan)
        }
        .displayName("nap_default_alarm_label")
    }
}
