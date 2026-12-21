import Foundation

enum IntentDiagnostics {
    private static let maxEntries = 300
    private static let key = OpenAlarmSharedDefaults.Key.diagnosticsLog
    private static let lock = NSLock()
    private static let formatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "MM-dd HH:mm:ss.SSS"
        return formatter
    }()

    enum AlarmAction: String { case schedule, cancel, delete }

    static func alarm(
        _ action: AlarmAction,
        id: UUID,
        reason: String,
        at: String? = nil,
        error: Error? = nil,
        replaced: Result<Void, Error>? = nil,
        defaults: UserDefaults = OpenAlarmSharedDefaults.userDefaults
    ) {
        func result(_ error: Error?) -> String {
            guard let error = error as NSError? else { return "ok" }
            return "error(\(error.domain):\(error.code))"
        }

        var line = "Alarm \(action.rawValue) id=\(id.uuidString) reason=\(reason)"
        if let at { line += " at=\(at)" }
        line += " result=\(result(error))"
        if let replaced {
            switch replaced {
            case .success: line += " replaced=ok"
            case .failure(let error): line += " replaced=\(result(error))"
            }
        }
        log(line, defaults: defaults)
    }

    static func log(_ message: String, defaults: UserDefaults = OpenAlarmSharedDefaults.userDefaults) {
        lock.lock()
        defer { lock.unlock() }
        let entry = "\(formatter.string(from: Date())) \(message)"
        var current = defaults.array(forKey: key) as? [String] ?? []
        current.append(entry)
        if current.count > maxEntries {
            current = Array(current.suffix(maxEntries))
        }
        defaults.set(current, forKey: key)
    }

    static func entries(defaults: UserDefaults = OpenAlarmSharedDefaults.userDefaults) -> [String] {
        lock.lock()
        defer { lock.unlock() }
        return defaults.array(forKey: key) as? [String] ?? []
    }

    static func clear(defaults: UserDefaults = OpenAlarmSharedDefaults.userDefaults) {
        lock.lock()
        defer { lock.unlock() }
        defaults.removeObject(forKey: key)
    }
}
