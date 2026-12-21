import Combine
import Foundation

enum AppRoute: String, Sendable {
    case alarms = "openalarm://alarms"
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
