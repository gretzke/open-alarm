import Foundation

enum AppRoutePolicy {
    enum Destination {
        case alarmEditor, napEditor, alarmTab
    }

    struct Context {
        var onboardingActive: Bool
        var wakeFlowActive: Bool
        var permissionPromptActive: Bool
        var alreadyPresented: Bool
        var napInUse: Bool
    }

    @MainActor
    static func refreshedContext(
        store: AlarmStore, onboarding: OnboardingEngine, permissionPromptActive: Bool, alreadyPresented: Bool
    ) -> Context {
        // The permission status can change before SwiftUI delivers its onChange.
        onboarding.recheckReusableScreens()
        let now = Date.now
        return Context(
            onboardingActive: onboarding.isPresentingOnboarding,
            wakeFlowActive: store.isWakeFlowActive(now: now),
            permissionPromptActive: permissionPromptActive,
            alreadyPresented: alreadyPresented,
            napInUse: store.isNapInUse(now: now)
        )
    }

    static func destination(for route: AppRoute, context: Context) -> Destination? {
        guard !context.onboardingActive, !context.wakeFlowActive,
              !context.permissionPromptActive, !context.alreadyPresented else { return nil }
        switch route {
        case .alarms: return .alarmTab
        case .newAlarm: return .alarmEditor
        case .newNap: return context.napInUse ? .alarmTab : .napEditor
        }
    }
}
