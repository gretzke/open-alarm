@testable import OpenAlarmSchedulingCore

@MainActor
final class TestAlarmPermissions: AlarmPermissionServicing {
    var status = AlarmPermissionStatus.authorized
    func currentStatus() -> AlarmPermissionStatus { status }
    func requestAuthorization() async -> AlarmPermissionStatus { .authorized }
}

@MainActor
final class TestNotificationPermissions: NotificationPermissionServicing {
    func currentStatus() async -> NotificationPermissionStatus { .authorized }
    func requestAuthorization() async -> NotificationPermissionStatus { .authorized }
}
