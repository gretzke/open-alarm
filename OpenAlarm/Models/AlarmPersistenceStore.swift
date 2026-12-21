import Foundation
import os

// Foundation-only persistence layer. Compiled in both the app target and the
// OpenAlarmSchedulingCore SPM package — must not import AlarmKit or UIKit.

final class AlarmPersistence: Sendable {
    private static let logger = Logger(subsystem: "com.openalarm", category: "AlarmPersistence")
    private static let appGroupMigrationKey = "OPENALARM_APP_GROUP_STORE_MIGRATED_V1"

    static let shared = AlarmPersistence(defaults: OpenAlarmSharedDefaults.userDefaults)

    private nonisolated(unsafe) let defaults: UserDefaults

    private let userAlarmsKey = "OPENALARM_USER_ALARMS_V1"
    private let defaultSharedSettingsKey = "OPENALARM_DEFAULT_SHARED_SETTINGS_V1"
    private let testingModeEnabledKey = "OPENALARM_TESTING_MODE_ENABLED_V1"
    private let testingSectionUnlockedKey = "OPENALARM_TESTING_SECTION_UNLOCKED_V1"
    private let pinAlarmVolumeEnabledKey = "OPENALARM_PIN_ALARM_VOLUME_ENABLED_V1"
    private let napDefaultSharedSettingsKey = "OPENALARM_NAP_DEFAULT_SHARED_SETTINGS_V1"
    private let defaultNapDurationMinutesKey = "OPENALARM_DEFAULT_NAP_DURATION_MINUTES_V1"
    private let liveActivitiesEnabledKey = "OPENALARM_LIVE_ACTIVITIES_ENABLED_V1"
    private let pendingWakeUpCheckShowConfirmUIIDsKey = "OPENALARM_PENDING_WAKE_CHECK_SHOW_CONFIRM_UI_IDS_V1"
    private let wakeCheckSessionsKey = "OPENALARM_WAKE_CHECK_SESSIONS_V1"
    private let pendingDisarmAlarmIDsKey = "OPENALARM_PENDING_DISARM_ALARM_IDS_V1"
    private let iCloudAlarmSettingsBackupSeededKey = "OPENALARM_ICLOUD_ALARM_SETTINGS_BACKUP_SEEDED_V1"
    private let notificationCenter: NotificationCenter

    init(defaults: UserDefaults = OpenAlarmSharedDefaults.userDefaults, notificationCenter: NotificationCenter = .default) {
        self.notificationCenter = notificationCenter
        self.defaults = defaults
    }

    static func migrateStandardStoreIfNeeded() {
        let sharedDefaults = OpenAlarmSharedDefaults.userDefaults
        let standardDefaults = UserDefaults.standard

        guard sharedDefaults !== standardDefaults else {
            return
        }

        guard !sharedDefaults.bool(forKey: appGroupMigrationKey) else {
            return
        }

        let keysToMigrate = [
            "OPENALARM_USER_ALARMS_V1",
            "OPENALARM_DEFAULT_SHARED_SETTINGS_V1",
            "OPENALARM_TESTING_MODE_ENABLED_V1",
            "OPENALARM_PIN_ALARM_VOLUME_ENABLED_V1",
            "OPENALARM_NAP_DEFAULT_SHARED_SETTINGS_V1",
            "OPENALARM_DEFAULT_NAP_DURATION_MINUTES_V1",
            "OPENALARM_LIVE_ACTIVITIES_ENABLED_V1",
            "OPENALARM_PENDING_WAKE_CHECK_SHOW_CONFIRM_UI_IDS_V1",
            "OPENALARM_WAKE_CHECK_SESSIONS_V1",
            "OPENALARM_PENDING_DISARM_ALARM_IDS_V1",
            "OPENALARM_ICLOUD_ALARM_SETTINGS_BACKUP_SEEDED_V1",
            OpenAlarmSharedDefaults.Key.legacyBackstopAlarmID,
            OpenAlarmSharedDefaults.Key.legacyBackstopParentAlarmID,
            OpenAlarmSharedDefaults.Key.backstopSlots,
            OpenAlarmSharedDefaults.Key.lastRingtoneIDs,
            OpenAlarmSharedDefaults.Key.diagnosticsLog,
            OpenAlarmSharedDefaults.Key.wakeCheckGraceAppliedIDs
        ]

        for key in keysToMigrate where sharedDefaults.object(forKey: key) == nil {
            if let value = standardDefaults.object(forKey: key) {
                sharedDefaults.set(value, forKey: key)
            }
        }

        sharedDefaults.set(true, forKey: appGroupMigrationKey)
    }

    // MARK: - User Alarms

    static let corruptUserAlarmsKey = "OPENALARM_USER_ALARMS_CORRUPT_V1"

    func loadUserAlarms() -> [UserAlarm] {
        loadUserAlarmsIfReadable() ?? []
    }

    func loadUserAlarmsIfReadable() -> [UserAlarm]? {
        guard let stored = defaults.object(forKey: userAlarmsKey) else { return [] }
        guard let data = stored as? Data else { return nil }

        do {
            return try JSONDecoder().decode([UserAlarm].self, from: data)
        } catch {
            // Never silently destroy the user's alarms: quarantine the corrupt
            // blob for recovery (a follow-up save would otherwise persist [] and
            // make the loss permanent). Keep the first quarantined blob — it is
            // the closest to the last known-good state.
            Self.logger.error("Alarm store decode failed, quarantining blob: \(error.localizedDescription)")
            quarantine(data)
            return nil
        }
    }

    private func quarantine(_ data: Data) {
        if defaults.data(forKey: Self.corruptUserAlarmsKey) == nil {
            defaults.set(data, forKey: Self.corruptUserAlarmsKey)
        }
    }

    // Intents can post alarmDataDidChange for sessions while they hold this lock.
    // An observer must not write alarms synchronously.
    private static let alarmLock = NSLock()

    enum CorruptAlarmPolicy {
        case refuse
        case replaceWith([UserAlarm])
    }

    /// Intents and the store run in the app process, sometimes on different actors.
    @discardableResult
    func updateUserAlarms(
        onCorruption policy: CorruptAlarmPolicy = .refuse,
        _ change: (inout [UserAlarm]) -> Void
    ) -> Bool {
        var changed = false
        let success = Self.alarmLock.withLock {
            var alarms: [UserAlarm] = []
            if let stored = defaults.object(forKey: userAlarmsKey) {
                guard let data = stored as? Data,
                      let decoded = try? JSONDecoder().decode([UserAlarm].self, from: data) else {
                    guard case .replaceWith(let replacement) = policy else { return false }
                    if let data = stored as? Data { quarantine(data) }
                    changed = true
                    return writeAlarms(replacement)
                }
                alarms = decoded
            } else if case .replaceWith = policy {
                // An explicit app save establishes local data even for an empty list.
                changed = true
            }
            let original = alarms
            change(&alarms)
            changed = changed || original != alarms
            return !changed || writeAlarms(alarms)
        }
        if success && changed { notificationCenter.post(name: .alarmDataDidChange, object: nil) }
        return success
    }

    private func writeAlarms(_ alarms: [UserAlarm]) -> Bool {
        do {
            defaults.set(try JSONEncoder().encode(alarms), forKey: userAlarmsKey)
            return true
        } catch {
            Self.logger.error("Alarm store encode failed, keeping previous data: \(error.localizedDescription)")
            return false
        }
    }

    // MARK: - Alarm Settings Backup

    func hasEstablishedLocalAlarmData() -> Bool {
        [
            userAlarmsKey,
            defaultSharedSettingsKey,
            pinAlarmVolumeEnabledKey,
            napDefaultSharedSettingsKey,
            defaultNapDurationMinutesKey,
            iCloudAlarmSettingsBackupSeededKey
        ].contains { defaults.object(forKey: $0) != nil }
    }

    func makeAlarmSettingsBackup(updatedAt: Date = .now) -> AlarmSettingsBackup {
        AlarmSettingsBackup(
            defaultSharedSettings: loadDefaultSharedSettings(),
            napDefaultSharedSettings: loadNapDefaultSharedSettings(),
            defaultNapDurationMinutes: loadDefaultNapDurationMinutes(),
            pinAlarmVolumeEnabled: loadPinAlarmVolumeEnabled(),
            updatedAt: updatedAt
        )
    }

    func restoreAlarmSettings(from backup: AlarmSettingsBackup) {
        saveDefaultSharedSettings(backup.defaultSharedSettings)
        saveNapDefaultSharedSettings(backup.napDefaultSharedSettings)
        saveDefaultNapDurationMinutes(backup.defaultNapDurationMinutes)
        savePinAlarmVolumeEnabled(backup.pinAlarmVolumeEnabled)
    }

    func hasSeededICloudAlarmSettingsBackup() -> Bool {
        defaults.bool(forKey: iCloudAlarmSettingsBackupSeededKey)
    }

    func markICloudAlarmSettingsBackupSeeded() {
        defaults.set(true, forKey: iCloudAlarmSettingsBackupSeededKey)
    }

    // MARK: - Default Shared Settings

    func loadDefaultSharedSettings() -> SharedAlarmSettings {
        guard let data = defaults.data(forKey: defaultSharedSettingsKey) else {
            return .featureDefaults
        }

        do {
            return try JSONDecoder().decode(SharedAlarmSettings.self, from: data)
        } catch {
            return .featureDefaults
        }
    }

    func saveDefaultSharedSettings(_ settings: SharedAlarmSettings) {
        do {
            let data = try JSONEncoder().encode(settings)
            defaults.set(data, forKey: defaultSharedSettingsKey)
        } catch {
            defaults.removeObject(forKey: defaultSharedSettingsKey)
        }
    }

    // MARK: - Testing Mode

    func loadTestingModeEnabled() -> Bool {
        defaults.bool(forKey: testingModeEnabledKey)
    }

    func saveTestingModeEnabled(_ enabled: Bool) {
        defaults.set(enabled, forKey: testingModeEnabledKey)
    }

    func loadTestingSectionUnlocked() -> Bool {
        defaults.bool(forKey: testingSectionUnlockedKey)
    }

    func saveTestingSectionUnlocked(_ unlocked: Bool) {
        defaults.set(unlocked, forKey: testingSectionUnlockedKey)
    }

    // MARK: - Pin Alarm Volume

    func loadPinAlarmVolumeEnabled() -> Bool {
        if defaults.object(forKey: pinAlarmVolumeEnabledKey) == nil {
            return true
        }
        return defaults.bool(forKey: pinAlarmVolumeEnabledKey)
    }

    func savePinAlarmVolumeEnabled(_ enabled: Bool) {
        defaults.set(enabled, forKey: pinAlarmVolumeEnabledKey)
    }

    // MARK: - Nap Default Shared Settings

    func loadNapDefaultSharedSettings() -> SharedAlarmSettings? {
        guard let data = defaults.data(forKey: napDefaultSharedSettingsKey) else { return nil }
        do {
            return try JSONDecoder().decode(SharedAlarmSettings.self, from: data)
        } catch {
            Self.logger.error("Failed to decode nap default settings: \(error.localizedDescription)")
            return nil
        }
    }

    func saveNapDefaultSharedSettings(_ settings: SharedAlarmSettings?) {
        if let settings {
            do {
                let data = try JSONEncoder().encode(settings)
                defaults.set(data, forKey: napDefaultSharedSettingsKey)
            } catch {
                Self.logger.error("Failed to encode nap default settings: \(error.localizedDescription)")
            }
        } else {
            defaults.removeObject(forKey: napDefaultSharedSettingsKey)
        }
    }

    // MARK: - Default Nap Duration

    func loadDefaultNapDurationMinutes() -> Int {
        // 0 is a valid sentinel for 5-second testing mode naps
        if defaults.object(forKey: defaultNapDurationMinutesKey) == nil {
            return 35
        }
        return defaults.integer(forKey: defaultNapDurationMinutesKey)
    }

    func saveDefaultNapDurationMinutes(_ minutes: Int) {
        defaults.set(max(0, minutes), forKey: defaultNapDurationMinutesKey)
    }

    // MARK: - Live Activity Settings

    func loadLiveActivitiesEnabled() -> Bool {
        if defaults.object(forKey: liveActivitiesEnabledKey) == nil {
            return true
        }
        return defaults.bool(forKey: liveActivitiesEnabledKey)
    }

    func saveLiveActivitiesEnabled(_ enabled: Bool) {
        defaults.set(enabled, forKey: liveActivitiesEnabledKey)
    }

    /// Single authority for "which tasks actually run". Consumed by StopIntent,
    /// AlarmStore, and the wake flow — never read settings.tasks directly for
    /// runtime decisions (spec section 1).
    func effectiveTasks(from settings: SharedAlarmSettings) -> [AlarmTask] {
        settings.tasksEnabled ? settings.tasks : []
    }

    // MARK: - Pending Wake-Up Check Show Confirm UI IDs

    func loadPendingWakeUpCheckShowConfirmUIIDs() -> Set<UUID> {
        loadUUIDSet(forKey: pendingWakeUpCheckShowConfirmUIIDsKey)
    }

    func savePendingWakeUpCheckShowConfirmUIIDs(_ ids: Set<UUID>) {
        saveUUIDSet(ids, forKey: pendingWakeUpCheckShowConfirmUIIDsKey)
    }

    // MARK: - Wake Check Sessions

    func loadWakeCheckSessions() -> [UUID: WakeCheckSession] {
        guard let data = defaults.data(forKey: wakeCheckSessionsKey) else { return [:] }
        do {
            let sessions = try JSONDecoder().decode([WakeCheckSession].self, from: data)
            return Dictionary(uniqueKeysWithValues: sessions.map { ($0.alarmID, $0) })
        } catch {
            Self.logger.error("Failed to decode wake check sessions: \(error.localizedDescription)")
            return [:]
        }
    }

    func saveWakeCheckSessions(_ sessions: [UUID: WakeCheckSession]) {
        do {
            let array = Array(sessions.values)
            let data = try JSONEncoder().encode(array)
            defaults.set(data, forKey: wakeCheckSessionsKey)
            notificationCenter.post(name: .alarmDataDidChange, object: nil)
        } catch {
            Self.logger.error("Failed to encode wake check sessions: \(error.localizedDescription)")
        }
    }

    // MARK: - Pending Disarm Alarm IDs

    func loadPendingDisarmAlarmIDs() -> Set<UUID> {
        loadUUIDSet(forKey: pendingDisarmAlarmIDsKey)
    }

    func savePendingDisarmAlarmIDs(_ ids: Set<UUID>) {
        saveUUIDSet(ids, forKey: pendingDisarmAlarmIDsKey)
        notificationCenter.post(name: .alarmDataDidChange, object: nil)
    }

    // MARK: - Private helpers

    private func loadUUIDSet(forKey key: String) -> Set<UUID> {
        guard let raw = defaults.array(forKey: key) as? [String] else {
            return []
        }
        return Set(raw.compactMap(UUID.init(uuidString:)))
    }

    private func saveUUIDSet(_ ids: Set<UUID>, forKey key: String) {
        let raw = ids.map(\.uuidString)
        defaults.set(raw, forKey: key)
    }
}

extension AlarmPersistence {
    // Widget reads must distinguish corrupt data from an empty collection.
    // Avoid the recovery writes of loadUserAlarms on this path.
    func widgetSnapshot(
        registrations: [ScheduledAlarm], now: Date, storedAlarms: [UserAlarm]? = nil
    ) throws -> WidgetSnapshot {
        func decode<T: Decodable>(_ key: String, fallback: T?) throws -> T {
            guard let object = defaults.object(forKey: key) else {
                guard let fallback else { throw CocoaError(.fileReadNoPermission) }
                return fallback
            }
            guard let data = object as? Data else { throw CocoaError(.fileReadCorruptFile) }
            return try JSONDecoder().decode(T.self, from: data)
        }
        // Before first unlock even a migrated suite can look empty despite live registrations.
        let alarms = try storedAlarms ?? decode(userAlarmsKey, fallback: registrations.isEmpty ? [UserAlarm]() : nil)
        let sessions = try decode(wakeCheckSessionsKey, fallback: [WakeCheckSession]())
        let byID = Dictionary(sessions.map { ($0.alarmID, $0) }, uniquingKeysWith: { first, _ in first })
        guard byID.count == sessions.count else { throw CocoaError(.fileReadCorruptFile) }
        let stored = defaults.object(forKey: pendingDisarmAlarmIDsKey) ?? [String]()
        guard let raw = stored as? [String] else { throw CocoaError(.fileReadCorruptFile) }
        let pending = Set(raw.compactMap(UUID.init(uuidString:)))
        guard pending.count == raw.count else { throw CocoaError(.fileReadCorruptFile) }
        guard Set(alarms.map(\.id)).count == alarms.count else { throw CocoaError(.fileReadCorruptFile) }
        let evidence = widgetEvidence(alarms: alarms, registrations: registrations, pending: pending)
        let owners = Set(alarms.flatMap { evidence.ownedIDs(for: $0, registrations: registrations) })
        guard !registrations.contains(where: {
            owners.contains($0.id) && $0.state == .scheduled && $0.schedule == nil
        }) else { throw CocoaError(.fileReadCorruptFile) }
        return WidgetSnapshotBuilder.make(
            registrations: registrations, alarms: alarms, sessions: byID,
            pendingDisarmIDs: pending, now: now, evidence: evidence
        )
    }

    func widgetEvidence(
        alarms: [UserAlarm], registrations: [ScheduledAlarm], pending: Set<UUID>
    ) -> AlarmWidgetEvidence {
        let store = AlertReferenceStore(defaults: defaults)
        let ids = pending.union(registrations.map(\.id))
            .union(alarms.flatMap { [$0.id] + ($0.activeOverride?.bridgeAlarmIDs ?? []) })
        var evidence = AlarmWidgetEvidence(backstops: BackstopSlotStore.allSlots(defaults: defaults),
                                           settings: loadDefaultSharedSettings())
        for id in ids { evidence.references[id] = store.reference(alarmKitID: id) }
        return evidence
    }
}
