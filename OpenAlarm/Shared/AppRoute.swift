import Combine
import Foundation

enum AppRoute: Equatable, Sendable {
    case alarms, newAlarm, newNap, editAlarm(UUID)

    init?(url: URL) {
        switch url.absoluteString {
        case "openalarm://alarms": self = .alarms
        case "openalarm://alarm/new": self = .newAlarm
        case "openalarm://nap/new": self = .newNap
        default:
            let prefix = "openalarm://alarm/edit?id="
            guard url.absoluteString.hasPrefix(prefix),
                  let id = UUID(uuidString: String(url.absoluteString.dropFirst(prefix.count))) else { return nil }
            self = .editAlarm(id)
        }
    }

    var url: URL {
        switch self {
        case .alarms: URL(string: "openalarm://alarms")!
        case .newAlarm: URL(string: "openalarm://alarm/new")!
        case .newNap: URL(string: "openalarm://nap/new")!
        case .editAlarm(let id): URL(string: "openalarm://alarm/edit?id=\(id.uuidString)")!
        }
    }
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
