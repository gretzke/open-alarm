import XCTest

@testable import OpenAlarmSchedulingCore

@MainActor
final class SettingsChangeDuringSnoozeTests: ActiveOccurrenceTestCase {
    func testDisposableSnoozeBeforeReload() async throws {
        try await checkSnoozeBeforeReload(.disposable)
    }

    func testKeptSnoozeBeforeReload() async throws {
        try await checkSnoozeBeforeReload(.kept)
    }

    func testNapSnoozeBeforeReload() async throws {
        try await checkSnoozeBeforeReload(.nap)
    }

    func testNapSnoozeBeforeReloadWithNapDefaults() async throws {
        try await checkSnoozeBeforeReload(.nap, napDefaults: true)
    }

    func testOneTimeSnoozeKeepsFixedDate() async throws {
        for kind in [AlarmKind.disposable, .kept] {
            for change in Change.allCases {
                let occurrence = try await prepare(kind)
                try await ring(occurrence)
                let date = try await snooze(occurrence)
                try await checkPreserved(occurrence, schedule: .fixed(date), change: change, alerting: false)
                try await finish(occurrence)
            }
        }
    }

    func testMultipleChangesAndSecondSnooze() async throws {
        let occurrence = try await prepare(.kept)
        try await ring(occurrence)
        let first = try await snooze(occurrence)
        for _ in 0..<3 {
            try await checkPreserved(occurrence, schedule: .fixed(first), alerting: false)
        }
        let current = effectiveDefaults(occurrence)
        try await ring(occurrence)
        let second = try await snooze(occurrence)
        XCTAssertEqual(persistence.loadUserAlarms().first?.snoozeCount, 2)
        try await checkPreserved(occurrence, schedule: .fixed(second), alerting: false, registeredWith: current)
        try await finish(occurrence)
    }

    func testSnoozeAfterReadFailure() async throws {
        let occurrence = try await prepare(.disposable)
        try await ring(occurrence)
        let date = try await snooze(occurrence)
        manager.failRead = true
        await occurrence.store.handleAppOpened()
        XCTAssertNil(occurrence.store.runtimePhases[occurrence.id])
        try await checkPreserved(occurrence, schedule: .fixed(date), alerting: false)
        try await finish(occurrence)
    }

    func testUpdateBetweenCancelAndSchedule() async throws {
        try await checkUpdateDuringSnooze(count: 1)
    }

    func testUpdateDuringSecondSnooze() async throws {
        try await checkUpdateDuringSnooze(count: 2)
    }

    private func checkUpdateDuringSnooze(count: Int) async throws {
        let (stream, continuation) = AsyncStream.makeStream(of: [ScheduledAlarm].self)
        manager.updates = stream
        defer { continuation.finish() }
        let occurrence = try await prepare(.kept)
        let store = occurrence.store
        let id = occurrence.id
        try await ring(occurrence)
        if count == 2 {
            try await snooze(occurrence)
            try makeDue(id)
            try await ring(occurrence)
        }
        let date = try await snooze(occurrence) {
            let current = try XCTUnwrap(self.references.reference(alarmKitID: id))
            XCTAssertGreaterThan(current.expectedFireDate, .now)
            XCTAssertNil(self.manager.requests[id])
            continuation.yield(try self.manager.alarms)
            await self.waitForUpdate { store.runtimePhases[id] == .idle && store.alarms.first?.snoozeCount == count }
            let start = self.manager.calls.count
            try await self.changeSettings(occurrence)
            XCTAssertEqual(self.manager.calls.count, start)
            XCTAssertNil(self.manager.requests[id])
        }
        try await checkPreserved(occurrence, schedule: .fixed(date), alerting: false)
        try await finish(occurrence)
    }

    func testSnoozeDoesNotBlockEditOrReenableOrLaterSettings() async throws {
        for kind in [AlarmKind.disposable, .kept] {
            for toggle in [false, true] {
                let occurrence = try await prepare(kind)
                try await ring(occurrence)
                try await snooze(occurrence)
                try await checkSettingsAfterRearm(occurrence, toggle: toggle)
            }
        }
    }
}
