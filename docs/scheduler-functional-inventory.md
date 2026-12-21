# Scheduler functional inventory

**Purpose:** Complete catalog of scheduler behavior as implemented today (2026-07-08), compiled from a full read of `AlarmStore.swift`, `AlarmStateMachine.swift`, `BridgeDateCalculator.swift`, `AlarmConfigurationBuilder.swift`, `AlarmDefinition.swift`, `AlarmModels.swift`, all intents, `ForceCloseAlarmManager`, and `OpenAlarmNotificationDelegate`. This is the requirements baseline for the state-machine consolidation refactor: every item here must either be preserved or explicitly dropped with a decision.

Requirement IDs (`R-x.y`) are for referencing from the refactor plan.

---

## 1. Alarm model & invariants

- **R-1.1** Three alarm types: `regular`, `nap(NapConfig)`, `tryOut`. Naps and try-outs are always `deleteAfterUse = true` (enforced by `AlarmTypePolicy.normalizeOnWrite`).
- **R-1.2** Trigger is either `.time(hour, minute)` (wall-clock, optionally recurring) or `.fixed(Date)` (naps, try-outs, snoozed instances).
- **R-1.3** Recurrence is `.none` or `.weekly([AlarmWeekday])`; weekdays always stored sorted by raw value. Non-empty repeat days forces `deleteAfterUse = false` (draft logic); setting `deleteAfterUse` clears repeat days.
- **R-1.4** Persisted runtime state on each alarm: `isEnabled`, `snoozeCount`, `lifecycleState` (scheduled / alerting / awaitingDisarmChallenge / awaitingWakeCheck / completed), `nextTriggerOverrideDate`, `activeOverride`.
- **R-1.5** Alarm names are trimmed on init and decode; empty name resolves to a localized default title at scheduling time; naps always use the localized nap label.
- **R-1.6** Alarm list is always sorted by hour, then minute, then UUID string (stable display order).
- **R-1.7** At most one nap exists at a time (creating a new nap deletes the existing one). At most one try-out exists at a time (same pattern).
- **R-1.8** `AlarmDefinition.schedule` maps to AlarmKit: `.relative` with `.never` or `.weekly(localeWeekdays)`; `AlarmScheduleResolver` prefers `fixedTriggerDate` for nap/tryOut, wall-clock schedule otherwise.

## 2. CRUD lifecycle

- **R-2.1** Create (regular / nap / try-out) requires AlarmKit authorization; requests it if not determined; throws `permissionDenied` otherwise. Alarm is persisted first, then scheduled via `.enabled` event through the state machine.
- **R-2.2** Update replaces the alarm from a draft (preserving `id` and `createdAt`), **clears any active override**, cancels the old override's bridge alarms, persists, then routes `.updated`. During an active wake-check session it preserves `.awaitingWakeCheck` and only mutates the model (R-7.9).
- **R-2.3** Delete cleans up, in order: pending-disarm entry, presented disarm UI, wake-check session + its notification, presented wake-check UI, then cancels the alarm's canonical AlarmKit ID **plus** any override bridge IDs on the model **plus** all IDs known to the current phase, and removes the alarm. Canonical and bridge IDs are cancelled even when the phase holds no IDs: during `.awaitingWakeCheck` the backup alarm is registered under the alarm's own UUID (R-7.4) and an override's remaining bridges can still be registered (R-4.3 wake-check wins over the override branch), and a stale `.idle` after an AlarmKit read failure must still clear the canonical registration. Deleting a nap also stops the nap Live Activity.
- **R-2.4** Enable/disable toggle:
  - Enabling while a skip-next override is active means "un-skip": clear override, cancel bridges, restore canonical schedule — except during an active wake-check session, when the backup slot remains intact until cycle end (R-7.9).
  - Disabling with `skipNext == true` on a repeating alarm activates the skip-next override instead of a plain disable.
  - Plain disable clears any override and cancels the canonical ID plus any override bridge IDs from the model, in addition to phase IDs; plain enable resets `snoozeCount`, sets `lifecycleState = .scheduled`, schedules. During a wake-check session these operations persist the model only; disabling an override also cancels its bridge IDs without touching the backup slot (R-7.9).
- **R-2.5** Every mutation updates `updatedAt`, re-sorts, and persists the full alarm array.

## 3. Scheduling mechanics (AlarmKit interaction)

- **R-3.1** All scheduling goes through `AlarmManager.schedule(id:configuration:)` with the alarm's own UUID as the AlarmKit ID (bridges use their own UUIDs).
- **R-3.2** Schedule failures retry exactly once after a `stop` + `cancel` of the same ID; second failure is logged and swallowed.
- **R-3.3** Cancellation is always the `stop(id:)` then `cancel(id:)` pair.
- **R-3.4** Canonical scheduling is skipped (with a warning) if the alarm still has an active override — bridge alarms own the schedule during an override.
- **R-3.5** Alarm configurations (via `AlarmConfigurationBuilder`):
  - Stop button always present; snooze button only when resolved settings allow another snooze (`canSnoozeAgain(currentCount:)`); snooze uses `.custom` behavior wired to `SnoozeIntent`.
  - When snooze is enabled, `countdownDuration.postAlert` is set to the snooze interval — required for AlarmKit `.fixed` schedules to transition countdown → alerting after `stop()`.
  - Snooze duration 0 is a 5-second testing sentinel.
  - `forceDisableSnooze` parameter exists for callers to strip snooze.
  - Metadata carries `source` (parent alarm UUID) and `isShadowTrial` (= isTryOut); tint is the brand cyan.
  - Bridge configs use the **parent's** resolved settings and title but the **bridge's** UUID in Stop/Snooze intents; bridge snooze visibility is computed with the parent's `snoozeCount`, so a snoozed bridge that reached its limit re-alerts without the snooze button (D-15). A snooze press that cannot snooze (stale configuration) routes to the pending-disarm queue instead of silently stopping.
  - Wake-check backup and force-close configs: fixed date, stop-only, no snooze.
- **R-3.6** Every registration writes a per-AlarmKit-ID `AlertReference` before scheduling, including its immutable `alarmKitID → parentAlarmID` mapping. If canonical recurrence math cannot produce an expected fire date, it records `now` rather than leaving a registration unresolvable. Backstop registrations deliberately write under the parent key and preserve that same parent mapping while refreshing the fire date.

## 4. Firing pipeline (stop → disarm → outcome)

- **R-4.1** When the user taps Stop, `StopIntent` saves the intent ID in the pending disarm set first. It stops the alarm, resolves its parent and updates the backstop. It checks the next regular ring before it posts `disarmChallengeRequested` and requests the foreground. This works even if the device stays locked and the app stays hidden.
- **R-4.2** App (on notification or foreground) processes pending disarm IDs **one at a time**: resolves the parent alarm from the loaded model (canonical ID, then override bridge IDs), then falls back to the schedule-time registry's `parentAlarmID` only if that parent exists in the same loaded model snapshot. It marks `lifecycleState = .awaitingDisarmChallenge`, resets `snoozeCount`, and presents the disarm challenge UI with the alarm's resolved tasks. Pending disarm challenges are only presented while the app has a foreground-active scene and protected data is available; while locked or background-invisible the stop backstop loop keeps re-ringing. Unknown/stale entries encountered before a resolvable entry are drained in one invocation so they cannot starve a valid pending challenge. An already-presented challenge is never replaced (avoids sound-manager races).
- **R-4.3** Challenge completion (`.challengeCompleted` through the state machine) branches, in priority order:
  1. If the check is on, the alarm enters `.awaitingWakeCheck`. The store cancels the fired ID and starts a check. This also applies if the user switched off the alarm during the previous check.
  2. Fired ID was a bridge of an active override → return to `.overrideActive` with the remaining bridge IDs (and refresh live bridge IDs from AlarmKit runtime).
  3. A disabled alarm without an override enters `.idle`. The store cancels the fired ID, resets `snoozeCount` and sets `lifecycleState` to `.scheduled`. The alarm stays off with no registration. Skip-next keeps its bridges.
  4. A repeating alarm resumes its canonical schedule unless an override is active. The store resets `snoozeCount` and sets `lifecycleState` to `.scheduled`.
  5. The store cancels and deletes a `deleteAfterUse` alarm, including a nap or try-out.
  6. A kept one-time alarm enters `.completed`. The store disables it and sets `lifecycleState` to `.completed`.
- **R-4.4** Completion also removes every plausible pending-disarm key: the alarm ID, the resolved AlarmKit ID, and all bridge IDs of the alarm's override. Then the next pending disarm (if any) is processed.
- **R-4.5** Stop events while already awaiting a disarm challenge or wake check are absorbed without state change (force-close alarm re-fires, backup alarm fires).
- **R-4.6** Normal alarms, bridges, backups and backstops use the resolution order in R-4.2. The snooze limit fallback follows the same steps. Tasks or a wake-up check require a new 30-second backstop. The intent retries once after stopping and canceling the new ID. It saves the new slot before it cancels the previous backstop. Two failures leave the previous slot intact. Without protection it clears only that parent's slot. If neither the model nor the registry identifies the alarm, Stop drops the pending ID and attempts cancellation only when the model contains alarms (D-3).
  - While the intent or parent ID is pending, Stop checks enabled repeating alarms and skip-next alarms. A check with a future deadline, a future fixed registration or an existing weekly registration keeps its slot. R-6.6 covers bridges. If the read fails, Stop requires a positive snooze count, a check session or an exhausted override before it replaces the parent registration.
  - To restore the regular ring, Stop stops and cancels the parent ID and schedules the regular time and weekdays under that ID. It reuses the current ringtone and leaves the last ringtone selection alone. It checks eligibility again before one retry. After a successful write it checks for a concurrent change and corrects the slot once to the current regular schedule, the live backup or no registration. An ended disarm alone does not cancel a registration.

## 5. Snooze

- **R-5.1** Snooze runs entirely in `SnoozeIntent` (a `LiveActivityIntent`, app process): resolve parent by direct ID or bridge ID; unknown ID → just stop the AlarmKit alarm.
- **R-5.2** The Snooze button requires `snoozeEnabled` and either an unlimited allowance or a count below the limit. A press on an outdated button at the limit follows R-4.6.
- **R-5.3** A granted snooze increments `snoozeCount`, persists, and reschedules the **same AlarmKit ID** at `now + snoozeDuration` as a `.fixed` schedule (stop → cancel → schedule). For naps it also updates `fixedTriggerDate` and clears any pause state, then syncs the Live Activity.
- **R-5.4** A granted snooze removes older pending requests for the same parent, including bridge and registry IDs. It resets an outstanding challenge state to scheduled. The fixed snooze replaces the weekly registration until Stop restores it under R-4.6. A later Stop requests its own challenge.
- **R-5.5** Stop resets the snooze count for the next regular ring, including when later bridges remain. A live check or a future fixed parent registration keeps its count. The count also resets on enable, challenge start, challenge completion, check confirmation and override activation or restore.
- **R-5.6** Snooze duration 0 = 5-second testing sentinel (applies in intent and config builder).
- **R-5.7** On cold start, an AlarmKit alarm in `.countdown`/`.paused` state (or `.scheduled` with `snoozeCount > 0`) is reconstructed as phase `.snoozed`.

## 6. Override system (skip next / modify next)

- **R-6.1** Overrides exist only for repeating alarms. Two kinds: `.skipNext`, `.modifyNext`.
- **R-6.2** Activating an override cancels the canonical AlarmKit schedule and materializes **5 one-shot bridge alarms** with fresh UUIDs (rolling window per EC-002, so one failed restore doesn't lose future occurrences). During an active wake-check session the canonical backup slot is not canceled (R-7.9):
  - Skip-next: compute 6 upcoming occurrences; bridges are occurrences 2–6; `restoreAnchorDate` = the skipped first occurrence; alarm shows as disabled (`isEnabled = false`) — the `isSkippingNext` state.
  - Modify-next: compute 5 occurrences; bridges are [modified first occurrence] + occurrences 2–5. The modified first occurrence is the earliest modified wall-clock hour/minute on or after the first canonical occurrence's calendar day and strictly after the reference date; `restoreAnchorDate = max(canonical first, modified date)` (prevents restoring before the same-day canonical slot); `nextTriggerOverrideDate` = the modified date (drives display).
- **R-6.3** Occurrence math (`BridgeDateCalculator`): wall-clock weekday/hour/minute via `calendar.nextDate(matching:.nextTime)` (DST-safe), searching strictly after `referenceDate + 1s` on creation, merging per-weekday streams in fire-date order. Bridge dates are strictly ascending; for `.modifyNext`, the first bridge is always strictly after `referenceDate`.
- **R-6.4** Activating a new override first cancels any existing override's bridges. Editing the alarm clears the override entirely. Disabling clears it. Re-enabling during skip-next un-skips (R-2.4). While a wake-check session is active, restore cancels bridges only and leaves the backup slot intact (R-7.9).
- **R-6.5** A bridge follows the normal firing flow. While the override remains active, completion returns to the remaining live bridges after any wake-up check.
- **R-6.6** Stop keeps the override until the restore anchor passes and no live bridge remains. A bridge needs a future alert reference and, when the AlarmKit read succeeds, a listed registration. A consumed bridge can still appear in the list. Stop clears the exhausted override and changed time, enables a skipped alarm and restores the weekly registration. It moves pending bridge requests and the fired reference to the parent so they survive reference expiry.
  - On AlarmKit updates, `reconcileOverrides` restores an override past its anchor unless the alarm is ringing, snoozed, awaiting tasks or in a check. A pending or presented disarm also blocks this path. The store waits for bridge references due in the last 15 minutes or, with a positive snooze count, in the next 65 minutes. It clears the override, enables a skipped alarm, resets the count and saves the scheduled state. It cancels the bridges and registers the regular schedule. It reloads after scheduling so a suspended restore cannot overwrite a later Stop.
- **R-6.7** If a bridge rings or is snoozed under R-11.2, a defaults change leaves all its alarm’s bridges in place. The remaining bridges keep their settings until restore. Otherwise the store cancels the old bridges and schedules new ones with fresh UUIDs. It keeps `nextTriggerOverrideDate` and `restoreAnchorDate` unchanged. For modify-next, a future modified date comes first. For both kinds of override, regular occurrences strictly after both the current time and the restore anchor fill the remaining slots. During a wake-check session it rebuilds the bridges without changing the phase or backup (R-7.9).
- **R-6.8** On launch, an alerting or paused bridge sets the alerting or snoozed phase. Otherwise the override tracks the remaining registered bridges. Once Stop retires the override, the store reads the parent registration again.

## 7. Wake-up check

- **R-7.1** Completing the tasks starts a check if the resolved settings enable it. This also applies after a bridge or backup rings. Each new cycle increments the session counter. If the check is off, completion ends any previous session before it applies R-4.3. It cancels the notification and backup before removing the session, even when a bridge rings first. It clears pending confirmation and grace tracking and closes the confirmation screen for that alarm.
- **R-7.2** Session (`WakeCheckSession`, persisted): `checkAt = now + checkDelay`, `deadlineAt = checkAt + responseTimeout`, cycle counter, notification ID `wakecheck.<alarmID>.<cycle>`. Starting a new session cancels the previous cycle's notification, clears grace tracking and pending-confirm-UI state for the alarm.
- **R-7.3** Timing policy: check delay clamped to 1–60 min; response timeout min 1 min; `0` is a 5-second testing sentinel for both. Values are clamped at construction, decode, and use.
- **R-7.4** With notification permission the store schedules a local notification for `checkAt` with an "I'm awake" action. It stops and cancels the parent registration before scheduling a backup under that ID for `deadlineAt`. If the user does not confirm, the backup rings. Stop on the backup can restore the weekly registration while the session and tasks remain pending.
- **R-7.5** Confirmation surfaces:
  - Notification tap or "I'm awake" action → delegate persists the alarm ID into a pending-confirm-UI set and posts an in-process notification.
  - Foreground presentation of the wake-check notification is suppressed (app shows its own UI instead).
  - In-app: pending IDs are shown one at a time, but only once `checkAt` has passed — if early, a `Task.sleep` reschedules the presentation at `checkAt`. Presentation requires a foreground-active scene and protected data, including the delayed `Task.sleep` path.
  - On app open, any session past `checkAt` but before `deadlineAt` presents the confirmation UI even without a notification tap, subject to the same foreground-active scene plus protected-data gate.
  - Stale pending-confirm IDs (no session) are dropped.
- **R-7.6** Grace period: if the app is opened from a notification tap with less than 60s remaining (but more than 0), the deadline extends once to `now + 60s`, the backup alarm is rescheduled, and the alarm ID is marked in a persisted grace set so force-quit cannot re-extend. Grace tracking clears on confirm and on new session.
- **R-7.7** Confirm (`.wakeCheckConfirmed(modifiedDuringSession:)`): cancel notification + backup alarm, remove session and pending-confirm ID, dismiss UI, then branch: active override → `.overrideActive` (bridges untouched); disabled → `.idle` with no re-registration; repeating → re-arm canonical; an enabled edited one-shot (`modifiedDuringSession == true`) → re-arm canonical; deleteAfterUse/nap/tryOut → delete; kept one-shot → `.completed` + disabled. Snooze reset and `lifecycleState` updated in all kept branches.
- **R-7.8** The global switch disables wake-up checks in global, nap and custom settings. It cancels sessions, notifications and backups and clears pending confirmations. An enabled one-time alarm without an override or an edit finishes under R-7.7. If a disarm is pending or open, the challenge finishes the alarm instead. The switch finishes eligible alarms before it re-arms repeating alarms and edited one-time alarms. It checks that each alarm is still enabled and has no override or session before it schedules it.
- **R-7.9** During a check, edits, enable or disable actions and override changes set `modifiedDuringSession`. They leave the backup under the alarm UUID. A defaults change leaves the flag and backup intact, even when the backup rings. The global switch ends the session under R-7.8. Outside a session, R-11.2 protects the current occurrence. Confirmation uses the current settings and applies R-7.7. A new cycle starts with a clear flag. Deletion tears down the session. The store cancels stale notification writes. After a late backup write, it restores the current cycle’s backup or the schedule that confirmation selected. It cancels the registration if the alarm is gone or no schedule remains.
- **R-7.10** Wake-check requires notification permission: `featureRequirements` marks it; a launch-time prompt is shown if permission is denied while any alarm has wake-check enabled.
- **R-7.11** On load, the store removes sessions for deleted alarms and cancels their notifications. On app open, it processes pending disarms first. It applies R-7.7 to a leftover session if the alarm's resolved settings turn the check off and the deadline passed more than 15 minutes ago. This requires a successful AlarmKit read. The store keeps the session if the alarm or a bridge is ringing, snoozed, or waiting for tasks to finish.

## 8. Disarm challenges & force-close protection

- **R-8.1** The challenge uses the effective tasks from the resolved settings. Stop leaves the challenge pending even when it restores the regular ring. The app presents pending challenges under R-4.2. A later snooze can retire an older request under R-5.4.
- **R-8.2** While a challenge is active, `ForceCloseAlarmManager` maintains a rolling one-shot AlarmKit alarm ~20s out, rescheduled every 10s (new UUID each time, previous canceled only after the new one is registered — no gap). Force-closing the app therefore causes the alarm to re-fire. The current force-close ID is persisted in a shared per-parent backstop-slot dictionary. `StopIntent`, the app-side stale-slot sweep, and challenge cleanup only operate on the parent alarm's own slot. Completion retries a failed stop/cancel pair once; if it still fails, its slot is retained for the app-open sweep instead of being falsely cleared. A stale rolling registration restores the parent alert reference to the surviving registration's fire date after cancellation.
- **R-8.2a** Challenge-view disappearance is not evidence of completion and must never terminally cancel the backstop: on iOS 26.5 a force-quit tears down the scene (running `onDisappear`) before killing the process, and a terminal cancel there erased the protection (field bug 2026-07-22). `onDisappear` therefore only **suspends** the manager (stops the timer, blocks queued ticks via a suspended flag, bumps the generation so an in-flight schedule self-cancels through the stale-generation guard) while the current registration and its slot stay live. Terminal cancellation happens only in `complete()` → `stop()` before dismissal. Registrations surviving a suspend are reaped by R-8.3 orphan clear or the app-open sweep; if the process dies instead, the surviving registration re-fires (desired). Because `onDisappear` no longer double-checks the slot, the late-backstop-write race (a `StopIntent` slot write landing after a fast completion — the write has no cycle guard) is closed by a two-sided handshake instead: `StopIntent` re-reads pending-disarm after its slot write and revokes its own backstop when the cycle already ended, and `completeDisarmChallenge` revokes any slot survivor after final state is written (the manager's own registration was already stopped by `complete()`, so slot content there is by definition a late write). One side always observes the other's completed write; D-3 torn reads remain the accepted residual.
- **R-8.3** On challenge UI appear, an orphaned persisted force-close alarm for that parent from a previous crash/force-quit is adopted as the current registration until its replacement is successfully registered. Only then is the orphan canceled and the slot overwritten; if the first replacement schedule fails, the orphan and slot survive. Other parents' slots are left untouched.
- **R-8.4** During a challenge, `TaskSoundManager` plays a looping alarm sound (bundled `alarm_sound.caf`/`.mp3`, falling back to the system alarm sound) through an active `.playback` audio session, so the alarm keeps sounding **even when the app is minimized or the screen is locked**.
- **R-8.5** System volume is forced to the alarm level for the duration of the challenge: a hidden off-screen `MPVolumeView` slider sets the volume, a KVO observer on `outputVolume` reverts user changes, and a 0.2s polling timer catches held-down hardware volume buttons that KVO misses. The user cannot silence the challenge by turning the volume down. The level is configurable per settings cascade via `AlarmVolumeSettings.targetPercent` (default 20%, clamped 0–100; added upstream 2026-05). (Intentional anti-circumvention behavior — accepted App Store review risk; uses `MPVolumeView`'s internal slider.)
- **R-8.6** Playback self-heals: it resumes on `didBecomeActive` (return from background), after audio interruptions end, after route changes (0.1s delay), and after media-services resets; `play()` success is verified 0.5s later with up to 3 retries because playback can silently fail before the session is routed.
- **R-8.7** Stopping the challenge sound tears everything down (player, KVO, polling timer, notification observers, hidden volume view) and deactivates the audio session notifying other apps. The system volume is intentionally **not** restored to its pre-challenge value (it stays at the alarm level).

## 9. Naps

- **R-9.1** Create: duration in minutes → `.fixed(now + duration)`; duration 0 = 5-second testing sentinel; replaces any existing nap; settings resolve against nap defaults (see R-11).
- **R-9.2** Pause: capture `remainingSeconds` into `pausedRemainingSeconds`, cancel the AlarmKit alarm (`.disabled` event). Resume: new target `now + remaining`, clear pause, reschedule (`.enabled` event).
- **R-9.3** Extend (+minutes): adds to `durationMinutes`; if paused, extends `pausedRemainingSeconds` only (no reschedule); if running, pushes `fixedTriggerDate` and reschedules (`.updated`).
- **R-9.4** All nap mutations sync the nap countdown Live Activity; delete stops it.
- **R-9.5** Same operations are available from the Live Activity via `LiveActivityIntent`s (app process): `NapExtendIntent`, `NapPauseIntent`, `NapResumeIntent`, `NapDeleteIntent` — each loads persistence, mutates, saves, stops/cancels/schedules AlarmKit directly, and syncs/stops the Live Activity. `NapDeleteIntent` also removes its pending-disarm entry and clears/stops/cancels that nap's per-parent backstop slot. Missing nap → the Live Activity is stopped.
- **R-9.6** Deep link: `openalarm://nap/extend?minutes=N[&id=UUID]` extends the active nap (ID match optional but enforced when present).
- **R-9.7** Nap snooze (via SnoozeIntent) moves `fixedTriggerDate` and clears pause state (R-5.3).
- **R-9.8** `openalarm://alarm/new` and `openalarm://nap/new` open the corresponding editor. The Control Center buttons request the same screens. Neither route saves or schedules anything. A running or paused nap or a nap with a wake check keeps the Nap control on the Alarm tab. The app drops requests during onboarding, ringing, pending or open tasks, a due wake check, a permission prompt or another presentation. The app also drops routes if it cannot read AlarmKit. Requests expire after 60 seconds.

## 10. Try-out alarms

- **R-10.1** `scheduleTryOut(sharedSettings:after:)`: one-shot `.fixed(now + seconds)` alarm with a snapshot of the provided settings as custom settings, `deleteAfterUse`, replacing any existing try-out. Metadata flags it `isShadowTrial`. Runs the full firing pipeline (including tasks/wake-check per its settings) and deletes itself at the end.

## 11. Settings cascade

- **R-11.1** Resolution order per alarm: `.custom(settings)` wins; `.useDefault` resolves to nap defaults for naps (if set) else global defaults; nap defaults `nil` means "use global".
- **R-11.2** A defaults change reschedules enabled, unpaused `.useDefault` alarms. Global changes skip naps with separate defaults. Nap changes apply only to naps. The store reloads saved alarms before it looks up each alarm. The global wake-up check switch also reloads them before it changes any alarm.
  - Outside a wake-check session, a ringing alarm or a snoozed regular alarm keeps its registration. This also applies when the global switch changes the defaults. The store checks the alarm or each bridge (R-6.7). An alerting phase counts as a ring. For a fire time less than 15 minutes ago, the store checks that AlarmKit still lists that ID. If the read fails, it assumes the alarm is ringing.
  - For a regular alarm with a positive snooze count, the store recognizes a fire time less than 65 minutes ahead as a snooze. The snooze intent records that time before it stops the ring and clears the reference if scheduling fails. A failed settings change or final bridge attempt clears its reference only if it still matches the attempt. A snoozed nap stores its snooze time as its trigger. The store registers it again at that time with the new settings.
  - A preserved registration keeps its appearance and sound. Further snoozes and the wake-check backup reuse the recorded ringtone. Tasks, wake-up checks and snooze limits use current settings. A repeating alarm takes the new settings when it re-arms.
  - During a pending or open disarm, the store skips one-time alarms and reschedules the next occurrence of repeating alarms. The tasks and backstop stay in place. An explicit edit or an off and on cycle still re-arms the alarm.
- **R-11.3** `SharedAlarmSettings` fields: snoozeEnabled, snoozeDurationMinutes, maxSnoozes (nil = unlimited), wakeUpCheckEnabled, wakeUpCheckDelayMinutes, wakeUpCheckResponseTimeoutMinutes, tasks, volume (`AlarmVolumeSettings`, added upstream 2026-05 — drives the challenge volume pin and the AlarmKit sound selection in `AlarmConfigurationBuilder.alarmKitSound(for:)`). Wake-check minutes and volume percent are clamped on every construction/decode path.
- **R-11.4** Default nap duration (default 35 min, 0 allowed as testing sentinel) and testing-mode flag and Live-Activity toggle are separate persisted settings.

## 12. Cross-process architecture

- **R-12.1** All state lives in the app-group `UserDefaults` suite (`group.com.gretzke.openalarm`, `.standard` fallback); one-time migration copies known keys from standard defaults (only where absent in the suite).
- **R-12.2** Contract: **intents write the truth; the app reloads.** `applyRemoteAlarms` (fired by the `alarmUpdates` stream) reloads alarms + wake-check sessions from persistence, rebuilds phases, sweeps stale per-parent backstop slots whose parent no longer needs protection, reconciles overrides, and processes pending queues.
- **R-12.3** Pending work queues in shared defaults bridge extension → app: pending-disarm IDs, pending wake-check-confirm-UI IDs, grace-applied IDs, and a per-parent backstop-slot dictionary. In-process `NotificationCenter` posts (`disarmChallengeRequested`, `wakeUpCheckConfirmationRequested`) wake the store when it's alive.
- **R-12.4** `remoteStates` (AlarmKit `Alarm.State` per ID) is maintained for UI display from the update stream / on foreground.
- **R-12.5** `AlertReferenceStore` is a per-key cross-process registry, not mutable model state: active AlarmKit IDs always retain their references. On the existing app-side sweep, a non-active decoded reference remains only when its `parentAlarmID` is still a live model alarm and its expected fire date is in `(now − 24h, now]`; future non-active references, expired references, and legacy parentless references are removed. This keeps recent fired registrations resolvable while bounding history; no new cleanup job is introduced.

## 13. Cold start & reconciliation

- **R-13.1** On init: migrate store if needed, load settings + alarms + wake-check sessions, rebuild runtime phases, subscribe to `alarmUpdates`, register notification category, disable the Live-Activity toggle if system-level authorization is off.
- **R-13.2** `handleAppOpened` (foreground): refresh permissions and Live-Activity authorization, reload alarms, refresh remote state, reload sessions, rebuild phases, sweep stale per-parent backstop slots, process pending wake-check confirmations, show due wake-check UI, process pending disarm challenges, sync nap Live Activity. Disarm and wake-check presentations still require a foreground-active scene plus protected data, so unlocks into another app leave pending state untouched until the app is visible.
- **R-13.3** `rebuildRuntimePhases` reconstructs in-memory phases with this precedence: persisted `.awaitingDisarmChallenge`; persisted `.awaitingWakeCheck` only when a matching session exists (otherwise heal it to `.scheduled`); override bridge runtime states; canonical AlarmKit runtime state (alerting / scheduled / countdown / paused, with `snoozeCount > 0` mapping scheduled → snoozed); then `.idle`. AlarmKit read failure clears all phases except `.awaitingWakeCheck` phases reconstructed from persisted sessions.
- **R-13.4** Permission gates: creating/updating/enabling requires AlarmKit authorization (request-if-needed); wake-check needs notification permission (R-7.10).
- **R-13.5** The diagnostics export lists every stored alarm, including hidden rows. It includes the ID, creation time, enabled state, recurrence, repeat days, trigger time and delete-after-use setting. It excludes names, tasks and ringtones.
- **R-13.6** The log records parent alarm schedules, cancellations and deletions with their reasons and results. Schedule entries include the trigger time. A settings change includes the cancel result on the schedule line. For each alarm, the store logs a settings change when either result differs from the last entry or at least 60 seconds have passed since that entry. This applies to successes and failures. Errors include only the domain and code. Logging leaves the order and outcome of AlarmKit calls unchanged.
- **R-13.7** The log keeps the last 300 entries. While the app is invisible, each presentation path logs a block once if a disarm or confirmation waits or a check is due and still open. Each path resets its flag when it next passes the visibility check.

## 14. Persistence & migration compatibility

- **R-14.1** Alarms persist as one JSON blob under `OPENALARM_USER_ALARMS_V1`; all other keys are `_V1`-suffixed singletons.
- **R-14.2** Decode is fully backward-compatible: flat `hour`/`minute`/`repeatDays`/`fixedTriggerDate` reconstruct trigger/recurrence; flat `alarmType` string + `durationMinutes`/`pausedRemainingSeconds` reconstruct `NapConfig`; legacy `wakeUpCheck*` fields fold into custom settings; legacy `skipNextUntilDate` clears to enabled; every field has a default via `decodeIfPresent`.
- **R-14.3** Encode writes the same flat schema (forward compatibility with older builds).

## 15. Testing-mode sentinels (all must survive refactor)

- **R-15.1** Nap duration 0 → 5 seconds.
- **R-15.2** Snooze duration 0 → 5 seconds.
- **R-15.3** Wake-check delay 0 and response timeout 0 → 5 seconds each.
- **R-15.4** Try-out alarms fire `after: seconds` (arbitrary short intervals).

---

## Known defects & dead paths (status as of 2026-07-09)

- **D-1** — **Fixed (2026-07-09).** Force-unwrap replaced with a `.nextTime`-policy fallback; DST gap/fall-back tests added.
- **D-2** — **Fixed (2026-07-09).** Corrupt alarm blobs are quarantined under `OPENALARM_USER_ALARMS_CORRUPT_V1`; encode failures no longer delete the previous good data.
- **D-3** — **Deferred.** Cross-process read-modify-write races on the single alarms blob need a versioning/merge design (per-alarm keys or a write counter); a half-measure risks worse bugs. "Intents write truth, app reloads" mitigates the app→intent direction only.
- **D-4** — **Fixed (2026-07-09).** Override activate/restore and disarm presentation now route through the machine (`.overrideActivated`, `.overrideRestored(bridgeAlarmIDs:)`, `.disarmRequested`); dead events (`.stopped`, `.snoozed`, `.alarmKitStateChanged`, `.wakeCheckStarted`) deleted. Alerting/snoozed remain reconstruction-only phases (stop/snooze fire via `LiveActivityIntent`s outside the UI flow) — documented in the machine header.
- **D-5** — **Fixed (2026-07-09).** Machine emits `.persist` effects for post-lifecycle bookkeeping (persist ordered before schedule so re-arm configs see the reset snooze count); `.scheduleAlarmKit` payload slimmed to `alarmID`.
- **D-6** — **Accepted + documented (2026-07-09).** UUID reuse is deliberate; comment added at the schedule site.
- **D-7** — **Fixed (2026-07-09).** `SchedulingConstants` centralizes bridge window size, testing sentinel, grace minimum.
- **D-8** — **Fixed (2026-07-09).** `OpenAlarmSharedDefaults.Key` holds the cross-process keys.
- **D-9** — **Deferred.** EC-001 fallback recovery notification is a new feature; design open questions remain (delay, copy, opt-out).
- **D-10** — **Fixed (2026-07-09).** SPM target compiles the real model files; the stub is deleted.
- **D-11** — **Accepted + documented (2026-07-09).** Setter no-op documented; characterization test pins it.
- **D-12** — **Fixed (2026-07-09).** Pending wake-check-UI task is cancelled and replaced instead of stacking sleeps.
- **D-13** — **Fixed (2026-07-09).** `(.completed, .enabled)` transition added; re-enabling a completed kept one-shot schedules again.
- **D-15** — **Fixed (2026-07-21).** Bridge configurations hard-coded `currentCount: 0` for snooze visibility since the original override system, so a bridge re-alert after the final allowed snooze still offered the button, and SnoozeIntent's limit fallback silently stopped the ring (no pending disarm, alarm consumed). Visibility now uses the parent's count; the fallback queues a disarm.
- **D-14** — **Deferred.** Override activation and force-reschedule persist bridge IDs, then await each bridge schedule. `reconcileOverrides` likewise clears an override and then awaits canonical re-registration. A disable or delete that lands during either in-flight write can cancel every relevant ID, then lose to the landing bridge or canonical registration. Fixing this needs a bridge/canonical write-generation guard analogous to wake-check backup reconciliation.
