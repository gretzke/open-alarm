import Foundation

extension Notification.Name {
    static let alarmDataDidChange = Notification.Name("alarmDataDidChange")
}

/// Only the app installs a publisher. LiveActivityIntents can flush it after
/// their final AlarmKit operation, including on a background launch.
@MainActor
final class WidgetSnapshotPublisher {
    static var installed: WidgetSnapshotPublisher?

    static func flush() async {
        await installed?.refresh().value
    }

    private let store: WidgetSnapshotStore
    private let read: @Sendable () async throws -> WidgetSnapshot
    private let reload: @Sendable () -> Void
    private var observations: Observations?
    private var running: Task<Void, Never>?
    private var lastReadable: WidgetSnapshot?
    private var dirty = false
    private var forceReload = false

    init(
        store: WidgetSnapshotStore,
        read: @escaping @Sendable () async throws -> WidgetSnapshot,
        reload: @escaping @Sendable () -> Void
    ) {
        self.store = store
        self.read = read
        self.reload = reload
    }

    private final class Observations {
        let center: NotificationCenter
        var tokens: [NSObjectProtocol] = []

        init(center: NotificationCenter) { self.center = center }

        deinit {
            for token in tokens { center.removeObserver(token) }
        }
    }

    func observeChanges(in center: NotificationCenter, significantTimeChange: Notification.Name) {
        let observations = Observations(center: center)
        for name in [Notification.Name.alarmDataDidChange, significantTimeChange, .NSSystemTimeZoneDidChange] {
            let force = name != .alarmDataDidChange
            let token = center.addObserver(forName: name, object: nil, queue: nil) { [weak self] _ in
                Task { @MainActor in self?.refresh(force: force) }
            }
            observations.tokens.append(token)
        }
        self.observations = observations
    }

    @discardableResult
    func refresh(force: Bool = false) -> Task<Void, Never> {
        dirty = true
        forceReload = forceReload || force
        if let running { return running }
        let task = Task {
            while dirty {
                let forced = forceReload
                dirty = false
                forceReload = false
                // Keep all I/O and WidgetKit work off the scheduler's actor.
                lastReadable = await Task.detached(priority: .utility) { [store, read, reload, lastReadable] in
                    let previous = store.read()
                    let reference = previous ?? lastReadable
                    var next = try? await read()
                    next?.preserveReferences(from: reference)
                    if forced || previous?.rings != next?.rings || previous?.timeZoneIdentifier != next?.timeZoneIdentifier {
                        store.write(next)
                        reload()
                    }
                    // A read failure invalidates the displayed data, but it
                    // must not move an unchanged one-time alarm to tomorrow.
                    return next ?? reference
                }.value
            }
            running = nil
        }
        running = task
        return task
    }
}

private extension WidgetSnapshot {
    mutating func preserveReferences(from previous: WidgetSnapshot?) {
        var calendar = Calendar.current
        if let zone = TimeZone(identifier: timeZoneIdentifier) { calendar.timeZone = zone }
        for index in rings.indices {
            let ring = rings[index]
            guard case .wallClock(let hour, let minute, let days) = ring.schedule, days.isEmpty else { continue }
            if let previous, let old = previous.rings.first(where: {
                $0.alarmID == ring.alarmID && $0.schedule == ring.schedule
            }) {
                let reference = old.oneTimeReference ?? previous.publishedAt
                let fire = NextRingResolver.oneTimeDate(hour: hour, minute: minute, after: reference, calendar: calendar)
                // Only scheduled one-time registrations reach the publisher.
                // Keep the original anchor during the minute of the ring.
                if let fire, publishedAt.timeIntervalSince(fire) <= 60 {
                    rings[index].oneTimeReference = reference
                } else {
                    rings[index].oneTimeReference = publishedAt
                }
            } else {
                rings[index].oneTimeReference = publishedAt
            }
        }
    }
}
