import XCTest

@testable import OpenAlarmSchedulingCore

@MainActor
final class SettingsChangeDuringRingTests: ActiveOccurrenceTestCase {
    private func checkRing(_ occurrence: Occurrence, change: Change = .defaults) async throws {
        try await checkPreserved(occurrence, schedule: .runtimeSchedule(for: occurrence.alarm),
                                 change: change, alerting: true)
        try await finish(occurrence)
    }

    func testOneTimeRingContinues() async throws {
        for kind in [AlarmKind.disposable, .kept] {
            for change in Change.allCases {
                let occurrence = try await prepare(kind)
                try await ring(occurrence)
                try await checkRing(occurrence, change: change)
            }
        }
    }

    func testNapRingWithGlobalAndNapDefaults() async throws {
        for napDefaults in [false, true] {
            for change in Change.allCases {
                let occurrence = try await prepare(.nap, napDefaults: napDefaults)
                try await ring(occurrence)
                try await checkRing(occurrence, change: change)
            }
        }
    }

    func testJustDueBeforeStoreLearnsAboutRing() async throws {
        for kind in [AlarmKind.disposable, .kept, .nap] {
            let occurrence = try await prepare(kind)
            try await ring(occurrence, observed: false)
            XCTAssertEqual(occurrence.store.runtimePhases[occurrence.id], .scheduled(alarmKitIDs: [occurrence.id]))
            try await checkRing(occurrence)
        }
    }

    func testJustDueAfterReadFailure() async throws {
        for kind in [AlarmKind.disposable, .kept, .nap] {
            let occurrence = try await prepare(kind)
            try await ring(occurrence, observed: false)
            manager.failRead = true
            await occurrence.store.handleAppOpened()
            XCTAssertNil(occurrence.store.runtimePhases[occurrence.id])
            try await checkRing(occurrence)
        }
    }

    func testAlertingBeyondReferenceWindow() async throws {
        let occurrence = try await prepare(.kept, age: 20 * 60)
        try await ring(occurrence)
        try await checkRing(occurrence)
    }

    func testRingReportedByUpdates() async throws {
        let (stream, continuation) = AsyncStream.makeStream(of: [ScheduledAlarm].self)
        manager.updates = stream
        defer { continuation.finish() }
        let occurrence = try await prepare(.disposable, age: 20 * 60)
        let id = occurrence.id
        try await ring(occurrence, observed: false)
        continuation.yield(try manager.alarms)
        await waitForUpdate { occurrence.store.runtimePhases[id] == .alerting(alarmKitID: id) }
        try await checkRing(occurrence)
    }

    func testRingDoesNotBlockEditOrReenableOrLaterSettings() async throws {
        for kind in [AlarmKind.disposable, .kept] {
            for toggle in [false, true] {
                let occurrence = try await prepare(kind)
                try await ring(occurrence)
                try await checkSettingsAfterRearm(occurrence, toggle: toggle)
            }
        }
    }
}
