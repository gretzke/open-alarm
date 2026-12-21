import XCTest
@testable import OpenAlarmSchedulingCore

extension StopWithoutAppTests {
    func testRound4LaterWeeklyRingSingleReadFailure() async throws {
        // This daily registration has carried over from yesterday without a new reference.
        let o = try await prepare(.repeating, age: 24 * 3600 + 60)
        try await ring(o)
        XCTAssertEqual(o.store.runtimePhases[o.id], .alerting(alarmKitID: o.id))
        let start = manager.calls.count
        manager.failRead = true
        manager.beforeWrite = { [unowned self] _ in
            manager.failRead = false
            manager.beforeWrite = nil
        }
        try await changeSettings(o)
        manager.failRead = false
        manager.beforeWrite = nil
        XCTAssertTrue(manager.alerting.contains(o.id), "Alarm silenced by defaults: \(manager.calls.dropFirst(start))")
    }

    func testRound4LegacyUpgradeDuringReadOutage() async throws {
        let o = try await prepare(.repeating)
        try await ring(o, observed: false)
        let date = try await snooze(o, observed: false)
        // The build 114-116 reference did not include isSnooze.
        let ref = try XCTUnwrap(references.reference(alarmKitID: o.id))
        references.record(AlertReference(expectedFireDate: date, ringtoneID: ref.ringtoneID, parentAlarmID: o.id), alarmKitID: o.id)
        manager.failRead = true
        let store = launchStore()
        await store.handleAppOpened()
        try await changeSettings(Occurrence(kind: .repeating, alarm: o.alarm, store: store))
        manager.failRead = false
        XCTAssertEqual(try manager.alarms.first { $0.id == o.id }?.schedule, .fixed(date))
    }
}
