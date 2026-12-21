import XCTest

@testable import OpenAlarmSchedulingCore

final class BridgeRebuildTests: XCTestCase {
    func testRebuildUsesStoredDates() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(secondsFromGMT: 0))
        // June 1, 2026 is Monday. The regular alarm is at 08:00.
        func date(_ day: Int, _ hour: Int = 8, _ minute: Int = 0, month: Int = 6) -> Date {
            calendar.date(from: DateComponents(year: 2026, month: month, day: day, hour: hour, minute: minute))!
        }
        func rebuild(
            now: Date, anchor: Date, modified: Date?, days: [AlarmWeekday] = [.monday]
        ) -> [Date] {
            BridgeDateCalculator.rebuiltBridgeDates(
                hour: 8, minute: 0, repeatDays: days,
                override: OverrideState(kind: modified == nil ? .skipNext : .modifyNext,
                                        bridgeAlarmIDs: [], restoreAnchorDate: anchor),
                nextTriggerOverrideDate: modified, referenceDate: now, calendar: calendar
            )
        }

        let nextMondays = [date(8), date(15), date(22), date(29), date(6, month: 7)]
        XCTAssertEqual(rebuild(now: date(1, 7, 5), anchor: date(1), modified: date(1, 7)), nextMondays)
        XCTAssertEqual(rebuild(now: date(1, 9, 5), anchor: date(1, 9), modified: date(1, 9)), nextMondays)
        XCTAssertEqual(rebuild(now: date(1, 8, 5), anchor: date(1, 9), modified: date(1, 9)),
                       [date(1, 9), date(8), date(15), date(22), date(29)])
        // At 07:30 on Monday a change to 07:00 moves the first occurrence to Tuesday.
        XCTAssertEqual(rebuild(now: date(1, 8, 5), anchor: date(2, 7), modified: date(2, 7)),
                       [date(2, 7), date(8), date(15), date(22), date(29)])
        XCTAssertEqual(rebuild(now: date(1, 8, 5), anchor: date(2, 7), modified: date(2, 7),
                               days: AlarmWeekday.allCases),
                       [date(2, 7), date(2), date(3), date(4), date(5)])
        XCTAssertEqual(rebuild(now: date(1, 7), anchor: date(1), modified: nil), nextMondays)
        XCTAssertEqual(rebuild(now: date(8).addingTimeInterval(-0.5), anchor: date(1), modified: nil), nextMondays)
        XCTAssertEqual(rebuild(now: date(8, 8, 5), anchor: date(1), modified: nil),
                       [date(15), date(22), date(29), date(6, month: 7), date(13, month: 7)])
    }
}

@MainActor
final class SettingsBridgeRebuildTests: ActiveOccurrenceTestCase {
    private func checkEarlierBridge(failed: Bool, duringCheck: Bool = false) async throws {
        let calendar = Calendar.autoupdatingCurrent
        let now = Date.now
        let modified = try XCTUnwrap(calendar.dateInterval(of: .minute, for: now.addingTimeInterval(-300))?.start)
        let anchor = modified.addingTimeInterval(3600)
        let weekday = try XCTUnwrap(AlarmWeekday(rawValue: calendar.component(.weekday, from: anchor)))
        let ids = (0..<SchedulingConstants.bridgeWindowSize).map { _ in UUID() }
        let alarm = UserAlarm(
            trigger: .time(hour: calendar.component(.hour, from: anchor), minute: calendar.component(.minute, from: anchor)),
            recurrence: .weekly([weekday]), deleteAfterUse: false, nextTriggerOverrideDate: modified,
            activeOverride: OverrideState(kind: .modifyNext, bridgeAlarmIDs: ids, restoreAnchorDate: anchor)
        )
        let regular = try (1...5).map { try XCTUnwrap(calendar.date(byAdding: .weekOfYear, value: $0, to: anchor)) }
        persistence.saveDefaultSharedSettings(initialSettings)
        persistence.saveUserAlarms([alarm])
        for (index, id) in ids.enumerated() {
            let date = index == 0 ? modified : regular[index - 1]
            if failed && index == 0 {
                manager.failScheduleID = id
                for _ in 0..<2 {
                    do {
                        try await register(alarm, id: id, date: date, schedule: .fixed(date), settings: initialSettings)
                        XCTFail("Expected bridge scheduling to fail")
                    } catch {
                        XCTAssertEqual((error as NSError).code, 43)
                    }
                }
                manager.failScheduleID = nil
            } else {
                try await register(alarm, id: id, date: date, schedule: .fixed(date), settings: initialSettings)
            }
        }
        let occurrence = Occurrence(kind: .modified, alarm: alarm, store: launchStore())
        let store = occurrence.store
        if !failed {
            try await ring(occurrence)
            try await stopForTasks(occurrence)
            await store.completeDisarmChallenge(for: alarm.id)
            XCTAssertNotNil(store.wakeCheckSessions[alarm.id])
            if !duringCheck { await store.confirmWakeUpCheck(for: alarm.id) }
        }
        if failed || duringCheck {
            XCTAssertEqual(Set(manager.requests.keys).subtracting([alarm.id]), Set(ids.dropFirst()))
        } else {
            let replaced = try XCTUnwrap(store.alarms.first?.activeOverride).bridgeAlarmIDs
            XCTAssertTrue(Set(ids).isDisjoint(with: replaced))
            XCTAssertEqual(Set(manager.requests.keys), Set(replaced))
            XCTAssertEqual(try bridgeDates(Set(replaced)), regular)
        }
        XCTAssertLessThan(Date.now, anchor)
        try await changeSettings(occurrence)
        let saved = try XCTUnwrap(persistence.loadUserAlarms().first)
        var rebuilt = try XCTUnwrap(saved.activeOverride)
        XCTAssertEqual(saved.nextTriggerOverrideDate, modified)
        XCTAssertEqual(rebuilt.restoreAnchorDate, anchor)
        if duringCheck {
            XCTAssertEqual(rebuilt.bridgeAlarmIDs, ids)
            XCTAssertEqual(Set(manager.requests.keys).subtracting([alarm.id]), Set(ids.dropFirst()))
            for (id, date) in zip(ids.dropFirst(), regular) {
                assertRegistration(occurrence, schedule: .fixed(date), settings: initialSettings, id: id)
            }
            guard case .wakeCheckBackup = manager.requests[alarm.id] else { return XCTFail("Missing backup") }
            await store.confirmWakeUpCheck(for: alarm.id)
            rebuilt = try XCTUnwrap(store.alarms.first?.activeOverride)
        }
        XCTAssertTrue(Set(ids).isDisjoint(with: rebuilt.bridgeAlarmIDs))
        XCTAssertEqual(rebuilt.bridgeAlarmIDs.count, regular.count)
        XCTAssertEqual(Set(manager.requests.keys).subtracting([alarm.id]), Set(rebuilt.bridgeAlarmIDs))
        for (id, date) in zip(rebuilt.bridgeAlarmIDs, regular) {
            assertRegistration(occurrence, schedule: .fixed(date), settings: effectiveDefaults(occurrence), id: id)
        }
    }

    func testEarlierBridgeAfterTasks() async throws {
        try await checkEarlierBridge(failed: false)
    }

    func testEarlierBridgeDuringWakeCheck() async throws {
        try await checkEarlierBridge(failed: false, duringCheck: true)
    }

    func testFailedFirstBridgeWithLiveSiblings() async throws {
        try await checkEarlierBridge(failed: true)
    }
}
