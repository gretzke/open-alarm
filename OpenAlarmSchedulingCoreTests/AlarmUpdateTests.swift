import Foundation
import Testing
import XCTest
@testable import OpenAlarmSchedulingCore

@Test func concurrentAlarmUpdatesAndCorruptStorage() async {
    let name = "alarm-update-\(UUID())"
    let defaults = UserDefaults(suiteName: name)!
    defer { defaults.removePersistentDomain(forName: name) }
    let persistence = AlarmPersistence(defaults: defaults)
    await withTaskGroup(of: Void.self) { group in
        for _ in 0..<32 {
            group.addTask {
                let writer = AlarmPersistence(defaults: UserDefaults(suiteName: name)!)
                writer.updateUserAlarms { $0.append(UserAlarm()) }
            }
        }
    }
    #expect(persistence.loadUserAlarms().count == 32)
    let key = "OPENALARM_USER_ALARMS_V1"
    defaults.set(Data([0]), forKey: key)
    #expect(!persistence.updateUserAlarms { $0.append(UserAlarm()) })
    #expect(defaults.data(forKey: key) == Data([0]))
}

@MainActor
final class AlarmUpdateTests: WakeCheckFinishTestCase {
    func testStoreCreateAndDeletePreserveIntentChanges() async throws {
        let a = makeAlarm(.repeating)
        let nap = makeAlarm(.nap)
        let store = try await makeStore([a, nap])
        persistence.updateUserAlarms { alarms in
            alarms.removeAll { $0.id == nap.id }
            alarms[0].snoozeCount += 1
        }
        try await store.createAlarm(from: AlarmDraft(alarm: UserAlarm()))
        let b = try XCTUnwrap(store.alarms.first { $0.id != a.id && $0.id != nap.id })
        XCTAssertEqual(persistence.loadUserAlarms().count, 2)
        persistence.updateUserAlarms { alarms in
            alarms[alarms.firstIndex { $0.id == a.id }!].snoozeCount += 1
        }
        store.deleteAlarm(b)
        XCTAssertEqual(persistence.loadUserAlarms().map(\.id), [a.id])
        XCTAssertEqual(persistence.loadUserAlarms().first?.snoozeCount, 2)
    }
}

extension AlarmUpdateTests {
    func testStoreChangesPreserveFieldsWrittenByAnIntent() {
        let original = makeAlarm(.kept)
        var stored = original
        stored.armedEditDate = .now.addingTimeInterval(3600)
        var edited = original
        edited.lifecycleState = .awaitingDisarmChallenge
        let date = stored.armedEditDate
        stored.applyChanges(from: original, to: edited)
        XCTAssertEqual(stored.lifecycleState, .awaitingDisarmChallenge)
        XCTAssertEqual(stored.armedEditDate, date)
    }

    func testStopAndWidgetKeepBothChangesAcrossEitherSuspendedWrite() async throws {
        for widgetFirst in [false, true] {
            manager.resetRegistrations()
            var a = makeAlarm(.kept)
            a.changedWhileRunning = true
            a.snoozeCount = 1
            var b = makeAlarm(.repeating)
            b.isEnabled = false
            let store = try await makeStore([a, b])
            persistence.savePendingDisarmAlarmIDs([a.id])
            let held = expectation(description: "Registration suspended")
            manager.holdID = widgetFirst ? b.id : a.id
            manager.onHold = { held.fulfill() }
            func write(widget: Bool) async {
                if widget {
                    await store.performWidgetAction(id: b.id, target: .on, revision: WidgetSnapshot.Row.revision(for: b))
                } else {
                    await AlarmIntentLifecycle.restoreRegularRing(
                        parentID: a.id, intentID: a.id, persistence: persistence, alarmManager: manager, defaults: defaults
                    )
                }
            }
            let first = Task { await write(widget: widgetFirst) }
            let result = await XCTWaiter.fulfillment(of: [held], timeout: 3)
            XCTAssertEqual(result, .completed)
            await write(widget: !widgetFirst)
            manager.releaseSchedule()
            await first.value
            let alarms = persistence.loadUserAlarms()
            let restored = try XCTUnwrap(alarms.first { $0.id == a.id })
            XCTAssertTrue(restored.hasArmedEdit)
            XCTAssertEqual(restored.snoozeCount, 0)
            XCTAssertEqual(alarms.first { $0.id == b.id }?.isEnabled, true)
            XCTAssertEqual(persistence.loadPendingDisarmAlarmIDs(), [a.id])
            for alarm in [a, b] {
                XCTAssertEqual(try manager.alarms.first { $0.id == alarm.id }?.schedule, .runtimeSchedule(for: alarm))
            }
        }
    }
}
