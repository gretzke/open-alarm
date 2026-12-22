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
    private let actionWait: Duration
    private var observations: Observations?
    private var running: Task<Void, Never>?
    private var lastReadable: WidgetSnapshot?
    private var dirty = false
    private var forceReload = false
    private var actions = 0
    private var actionsStarted = 0
    private var actionDeadline = ContinuousClock.now
    private var actionsEnded: CheckedContinuation<Void, Never>?

    init(
        store: WidgetSnapshotStore,
        read: @escaping @Sendable () async throws -> WidgetSnapshot,
        reload: @escaping @Sendable () -> Void,
        actionWait: Duration = .seconds(10)
    ) {
        self.store = store
        self.read = read
        self.reload = reload
        self.actionWait = actionWait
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

    /// An action saves the model before AlarmKit has all registrations. Refreshes
    /// requested in between wait, so the widget only gets the final state. An
    /// action that hangs must not hold them for longer than the limit.
    func refresh(after action: () async -> Void) async {
        if actions == 0 { actionDeadline = .now + actionWait }
        actions += 1
        actionsStarted += 1
        await action()
        actions -= 1
        if actions == 0 { endActionWait() }
        await refresh(force: true).value
    }

    private func waitForActions() async {
        while actions > 0, ContinuousClock.now < actionDeadline {
            let limit = Task {
                try await Task.sleep(until: actionDeadline, clock: .continuous)
                endActionWait()
            }
            await withCheckedContinuation { actionsEnded = $0 }
            limit.cancel()
        }
    }

    private func endActionWait() {
        actionsEnded?.resume()
        actionsEnded = nil
    }

    @discardableResult
    func refresh(force: Bool = false) -> Task<Void, Never> {
        dirty = true
        forceReload = forceReload || force
        if let running { return running }
        let task = Task {
            while dirty {
                await waitForActions()
                let count = actionsStarted
                let forced = forceReload
                dirty = false
                forceReload = false
                // Keep all I/O and WidgetKit work off the scheduler's actor.
                lastReadable = await Task.detached(priority: .utility) { [store, read, reload, lastReadable, self] in
                    let previous = store.read()
                    let reference = previous ?? lastReadable
                    var next = try? await read()
                    // An action began during this read. Its own refresh reads again.
                    guard await actionsStarted == count else {
                        await refresh(force: forced)
                        return reference
                    }
                    next?.preserveReferences(from: reference)
                    if forced || previous?.rings != next?.rings || previous?.rows != next?.rows
                        || previous?.timeZoneIdentifier != next?.timeZoneIdentifier {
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
    static let ringGracePeriod: TimeInterval = 60

    mutating func preserveReferences(from previous: WidgetSnapshot?) {
        var calendar = Calendar.current
        if let zone = TimeZone(identifier: timeZoneIdentifier) { calendar.timeZone = zone }
        for index in rings.indices {
            let ring = rings[index]
            guard case .wallClock(let hour, let minute, let days) = ring.schedule, days.isEmpty else { continue }
            rings[index].oneTimeReference = publishedAt
            guard let previous, let old = previous.rings.first(where: {
                $0.alarmID == ring.alarmID && $0.schedule == ring.schedule
            }) else { continue }
            let reference = old.oneTimeReference ?? previous.publishedAt
            // A still-future original ring cannot be in its grace period after travel.
            if previous.timeZoneIdentifier != timeZoneIdentifier,
               let original = NextRingResolver.oneTimeDate(
                   hour: hour, minute: minute, after: reference, calendar: calendar,
                   timeZoneIdentifier: previous.timeZoneIdentifier
               ), original > publishedAt { continue }

            if let fire = NextRingResolver.oneTimeDate(hour: hour, minute: minute, after: reference, calendar: calendar),
               publishedAt.timeIntervalSince(fire) <= Self.ringGracePeriod {
                rings[index].oneTimeReference = reference
            }
        }
    }
}
