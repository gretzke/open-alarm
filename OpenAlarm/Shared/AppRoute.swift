import Combine
import Foundation

enum AppRoute: String, Sendable {
    case newAlarm = "openalarm://alarm/new"
    case newNap = "openalarm://nap/new"

    init?(url: URL) {
        self.init(rawValue: url.absoluteString)
    }

    var url: URL { URL(string: rawValue)! }
}

@MainActor
final class AppRouteInbox: ObservableObject {
    static let shared = AppRouteInbox()

    @Published private(set) var submittedAt: Date?
    private var pending: AppRoute?

    func submit(_ route: AppRoute, now: Date = .now) {
        pending = route
        submittedAt = now
    }

    func take(now: Date = .now) -> AppRoute? {
        defer { pending = nil }
        guard let submittedAt, isCurrent(submittedAt, now: now) else { return nil }
        return pending
    }

    func isCurrent(_ submission: Date, now: Date = .now) -> Bool {
        submittedAt == submission && now.timeIntervalSince(submission) <= 60
    }
}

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

    static func destination(for route: AppRoute, context: Context) -> Destination? {
        guard !context.onboardingActive, !context.wakeFlowActive,
              !context.permissionPromptActive, !context.alreadyPresented else { return nil }
        switch route {
        case .newAlarm: return .alarmEditor
        case .newNap: return context.napInUse ? .alarmTab : .napEditor
        }
    }
}
