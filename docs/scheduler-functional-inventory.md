# Scheduler functional inventory

## Rule 1. Changes during a running alarm

Changes save immediately. They leave the current ring, snooze, tasks and check in place. A bridge is a fixed AlarmKit registration for one future occurrence.

| State | Change | Repeating alarm | One-time alarm |
|---|---|---|---|
| Ringing or snoozed | Defaults | Future bridges change now. Stop applies the settings to the weekly ring. | The change creates no new ring. |
| Ringing or snoozed | Edit | Stop applies the new weekly schedule. | Stop arms the edited time once. |
| Tasks pending or open | Defaults or edit | The next Stop or completion applies the change to the weekly registration. | A second edit replaces an already armed time. Otherwise the next Stop or completion applies the edit. |
| Check open | Defaults or edit | The backup stays. Future bridges change now. | The backup stays. Confirmation or Stop of the backup applies a new edit. |
| Any running state | Skip next or next time only | Five future bridges replace the next weekly registration. The current run and its required tasks stay in place. | These actions require repeat days. |
| Any running state | Switch off | The switch turns off now. With tasks or a check, the run continues without future rings. Otherwise ringing or snoozing ends now. | The same rule applies. An armed edit gives up its slot. A separate check backup stays. |
| Run still open | Switch on again | The next weekly ring takes a free parent slot now. Otherwise Stop or completion restores it. Rule 2 applies. | An edit still rings once. Without an edit there is no new ring. |
| Any running state | Delete | Deletion ends the run. It clears the parent request, challenge, check, backstop and registrations, including bridges from both the captured row and the current alarm. | The same rule applies. |
| App stays closed after Stop | Edit before Stop | Rule 2 applies, including after an early bridge. | The edited time rings once. A time already past at Stop means the next matching time. |
| App stays closed after Stop | Settings before Stop | The weekly ring and future bridges use the changed settings. | Settings alone create no ring. |
| App stays closed after Stop | Skip next | The first regular date is skipped. Only the later bridges ring. | Requires repeat days. |
| App stays closed after Stop | Next time only | The modified bridge rings first. No weekly registration competes with it. | Requires repeat days. |

An alarm is off when it is disabled and has no skip. A switched-off run continues through Snooze, Stop, tasks, the backstop and every check cycle. This also applies when a check is still to come or an existing check outlasts its setting. The app shows the running state in place of the next ring. Saving an unchanged draft leaves an off alarm and its running bridge alone. A changed draft enables the alarm.

The store saves the switch before cancelling later rings. A failed save restores the previous switch state. The store retries each cancellation once. It keeps unconfirmed IDs and armed edit dates. Opening the app or receiving an AlarmKit update retries those cancellations even while the run continues.

After the run, cleanup removes remaining scheduled registrations. It requires a successful read and waits for recently due references and the ring window in the widget rule. If an unanswered weekly registration remains, the app checks again when the intent grace period ends. Switching on during that window can restore the weekly ring while keeping a bridge ID for Snooze. A pending parent snooze reserves its slot even between cancellation and registration.

Known limit. A weekly registration can ring again if the app stops running while the alarm rings and nobody presses Stop or Snooze or opens the app before the next ring. This includes the first five seconds. Cancelling the shared registration would stop the current ring.

Pending tasks can still trigger the backstop. Changes made after Stop can leave the old weekly registration in place until another Stop or completion. A live snooze or check backup keeps its slot.

`AlarmStore.isRunning` checks the parent ID and its bridges. A future reference marked as a snooze or an alerting registration counts. A scheduled repeating parent or bridge also counts for five seconds from its registered fire time unless Stop is pending for that ID or the reference names the next local occurrence of its schedule. This guard alone does not record a ring. Stop, completion or a later open applies a deferred weekly change. The store retries a failed read once. If both reads fail, an uncleared reference due less than 15 minutes ago also counts. A failed phase rebuild clears the old alerting phase. Until the first successful read, a non-nap alarm with a positive snooze count and a reference up to one hour ahead retains its registration. A stored, pending or visible challenge or an open check counts independently. Only the matching bridge stays when an edit replaces the others. Recovery of an old check requires a successful read and ignores the session it evaluates.

## Rule 2. Time change of a repeating alarm

If today is a repeat day and the alarm has not rung, a new time still ahead rings today. If the alarm already rang today, it rings on the next repeat day. A time already past also waits for the next repeat day. During a run, Rule 1 protects the current ring, snooze, tasks or check. The new time applies to future rings.

Stop, Snooze and an observed ring record the latest real occurrence per repeating alarm. A weekly ring uses the registered local time and weekdays. A bridge uses its original reference. Snoozes, backups, skipped days, missing evidence and a phone that stayed off do not count as rings. A one-time alarm converted to repeating starts without a recorded ring. Deletion clears the date. It stays out of iCloud.

To leave out today, the alarm stays on with a skip override anchored at today's new time. Five bridges start on the next repeat day. Opening after the anchor or stopping the last bridge restores the weekly registration. As with skip next, five unanswered rings with the app closed exhaust the window.

## 1. Alarm model

- R-1.1. The types are regular, nap and try-out. Naps and try-outs always delete after use.
- R-1.2. A wall-clock trigger has an hour and minute. A fixed trigger has a date.
- R-1.3. A regular alarm runs once or on sorted weekdays. Selecting repeat days clears delete after use. Selecting delete after use clears repeat days.
- R-1.4. The model stores enabled state, snooze count, lifecycle state, the override, the next changed date, `changedWhileRunning` and the optional date of an edit already armed by Stop.
- R-1.5. Names lose surrounding whitespace. Empty names use a localized title. Naps use the nap label.
- R-1.6. The list sorts by hour, minute and UUID.
- R-1.7. A new nap replaces the previous nap. The same limit applies to try-outs.
- R-1.8. A regular schedule uses local time and optional weekly recurrence. Naps and try-outs use their fixed dates.

## 2. Creating, editing and deleting alarms

- R-2.1. Creation requires AlarmKit authorization. The store saves the alarm before it sends the enabled event.
- R-2.2. An edit keeps the ID and creation date. It replaces the draft fields and removes superseded bridges. Rule 1 determines when the new schedule starts.
- R-2.3. Deletion clears the parent’s pending request, presentations, check, notification, ringtone history and backstop. Cancellation covers the parent, model bridges and IDs in the current phase. Deleting a nap stops its Live Activity.
- R-2.4. Enabling a skipped alarm undoes the skip. Plain disable clears overrides. Rule 1 covers active occurrences. Switching on after a stopped ring or cancelled snooze can arm immediately.
- R-2.5. The store reloads saved alarms before edits and settings replacements. It merges changed fields into the stored alarms by ID under the same process-wide lock as intent writes. A later save leaves unrelated changes and deleted naps alone. Creation stops before registration if the save fails.

## 3. AlarmKit registrations

- R-3.1. The regular schedule and wake-check backup normally share the alarm UUID. R-7.4 covers a one-time edit already armed by Stop. Bridges and backstops have their own UUIDs.
- R-3.2. A normal schedule or bridge write retries once if the alarm still owns the registration. A settings replacement retries once while it owns the ID. A second failure clears its own reference. Opening repairs a missing weekly registration.
- R-3.3. Replacement stops and cancels the previous registration before scheduling. A late parent write checks the current model, settings and session. The store repairs the slot up to three times. It checks again after each write. A rejected duplicate must leave the winning registration intact.
- R-3.4. An active override blocks a new regular schedule. Activation retries cancellation of a leftover weekly parent once. Opening removes a scheduled weekly parent only when the override has a future bridge and the alarm is idle. A bridge write checks ownership after either attempt. If the bridge loses its owner, the store cancels it and ends the loop.
- R-3.5. Stop is always available. Snooze appears when the settings and remaining allowance permit it. The post-alert countdown uses the snooze interval. A bridge uses the parent’s settings and title and its own intent ID. Backup and force-close alarms only offer Stop. Metadata identifies the parent and try-outs.
- R-3.6. An alert reference records the expected date, ringtone and parent ID. Regular scheduling falls back to the current date if recurrence calculation fails. A backstop uses the parent key and preserves a newer pending snooze. Stop recovery keeps the occurrence tone if it remains selected.

## 4. Stop and task completion

- R-4.1. Stop saves the intent ID, reads the registrations and silences the alarm before loading the model. The registrations read before the silence decide whether this was a regular ring. It resolves the parent, updates the backstop and checks the next regular ring before notifying the app. A locked phone can prevent foreground presentation.
- R-4.2. The app resolves the parent by direct ID, bridge ID or a reference to an existing alarm. It drops unresolved requests and presents one challenge at a time. Presentation requires an active scene and available protected data. The store resets the snooze count and reads the current tasks.
- R-4.3. Completion starts a check if enabled. Otherwise it ends any previous check and applies Rule 1. An off alarm stays in the list, even with delete after use. An active override takes priority over an ordinary schedule for other alarms. A repeating alarm re-arms. A pending one-time edit follows Rule 1. A disposable alarm disappears. A kept one-time alarm switches off.
- R-4.4. Completion clears the parent, fired ID and current bridge IDs from the pending set. It dismisses the challenge, clears its reference and processes the next request.
- R-4.5. Another Stop can request tasks for a backup or backstop. These configurations pass the parent ID and mark Stop as auxiliary so it records no ring. Older configurations default to an ordinary Stop. During a check, completion only proceeds for a visible challenge of this alarm.
- R-4.6. Tasks or a wake check require a 30-second backstop. The intent retries once and preserves the previous slot until the replacement succeeds. Without protection it removes only this parent’s slot. An unresolved Stop cancels the ID only if the stored model contains alarms.

Stop checks repeating alarms, skips and edited one-time alarms while the intent or parent ID remains pending. It preserves a live check, a marked snooze and a future fixed registration. For an off alarm, Stop cancels the weekly registration even if the read fails. It never restores a future ring. For other alarms it replaces a changed weekly registration and leaves an unchanged one alone. It retries a failed write once. If both writes fail after cancelling a changed weekly registration, the change remains pending. Opening the app retries a missing weekly registration while the Stop is pending and no override or check owns the slot. Completion can also restore it.

After a successful one-time registration, Stop records the date. Earlier backstop Stops and completion keep that registration. Once the date passes, the edit is spent. The alarm then finishes as kept or disposable, including after a snooze.

If the model, settings or session change during a successful Stop write, the app repairs the current registration under R-3.3. Without a store, Stop cancels a late write only for an absent or disabled alarm.

## 5. Snooze

- R-5.1. Snooze resolves the alarm or bridge ID. It stops an unknown ID.
- R-5.2. Snooze requires an enabled setting and either no limit or a count below the limit. A press at the limit follows the disarm path in R-4.6.
- R-5.3. The intent increments the count and saves a marked reference before cancelling the fired registration. It uses the same ID for a fixed date and keeps the occurrence ringtone.
- R-5.4. A granted snooze removes older disarm requests for this parent. It cancels their backstop and clears any expired check and its grace and confirmation flags. A failed repeating snooze follows R-4.6. A repeating bridge restores the original fired reference for the challenge. Other failures clear the snooze reference.
- R-5.5. Stop resets the count for the next regular ring. A future snooze or live check keeps its count. Future bridges receive a fresh allowance. A snoozed bridge uses the count for its current occurrence.
- R-5.6. A zero snooze interval means five seconds.
- R-5.7. A scheduled or counting-down parent with a future marked snooze appears as snoozed. A paused registration also appears as snoozed. Rule 1 uses the current AlarmKit read and the stored evidence.

## 6. Skip next and next time only

- R-6.1. Both actions require repeat days. A former bridge can remain attached while a converted one-time alarm finishes. Replacement drops that mapping before calculating a schedule.
- R-6.2. Skip uses occurrences two through six. The alarm appears off until the skipped date, which is the restore anchor. A modified occurrence uses the requested time on the first regular day or a later day if that time has passed. The anchor is the later of the original and modified times. The next four regular dates complete the window.
- R-6.3. The calculator merges weekly dates in local time. At a clock change it uses the first repeated time or the transition instant for a missing time. The intended weekday determines the following week.
- R-6.4. Changing or removing an override follows Rules 1 and 2. While today is left out, skip next and next time only start after the anchor. Undo checks the last ring again. A scheduled weekly registration after Stop gives way to new bridges. The current backup stays.
- R-6.5. A settings change replaces future bridges one date at a time. It preserves the running ID and a future modified date. A date already covered by a retained bridge keeps its existing settings. The old bridge stays until the new registration succeeds. If both writes fail or the old bridge survives cancellation, the old bridge keeps its settings and the store tries to remove the replacement. If neither registration can be removed, the override keeps both IDs. A successful cancel counts if the verification read fails. Dates outside the new window are removed. Completion leaves good registrations in place and restores only an exhausted override.
- R-6.6. Stop retires a bridge kept only for an edit or undo, even before the anchor. An off alarm keeps the running bridge ID for Stop and Snooze. It never restores the weekly schedule at the anchor. Otherwise the override ends when the anchor passes and no future bridge remains. A live override removes a competing weekly registration. A future reference requires a listed ID if the read succeeds. Stop moves retired pending bridge IDs and the fired reference to the parent. It enables a skipped alarm and restores the weekly schedule.
- R-6.7. An ordinary AlarmKit update can restore the regular schedule after the anchor. It applies Rule 1 and waits for bridge references due in the last 15 minutes in case Stop still has to record a request. Restoration saves the model before scheduling and reloads after the write.
- R-6.8. Phase reconstruction recognizes alerting and paused bridges. Otherwise it collects the live bridge IDs.

## 7. Wake-up checks

- R-7.1. Completing the tasks starts a check only when the current settings request one. The store cancels the previous notification and clears grace and confirmation flags.
- R-7.2. A session stores the alarm ID, cycle, check time, deadline, notification ID, ringtone and an optional separate backup ID. Each further cycle increments the counter. Rule 1 applies across cycles.
- R-7.3. The delay ranges from 1 to 60 minutes. The response timeout has a one-minute minimum. R-15 covers zero values.
- R-7.4. With permission the app schedules a notification at the check time. It schedules a fixed backup at the deadline regardless of notification permission. The backup uses a separate ID while an edited one-time ring occupies the parent ID. If this ring arrives first, Stop or Snooze clears the preceding check. Other backups replace the parent registration. Stopping the backup can restore the weekly registration during tasks.
- R-7.5. A tap or confirmation action queues the alarm ID. The app suppresses foreground notification display. It shows one confirmation at a time once due. It drops requests without a session, after the deadline, or while tasks of the alarm are pending or open. Opening the app during the response window also shows the confirmation, unless tasks of the alarm are pending or open. The confirmation closes when the session disappears, when tasks of the alarm open, or when a new session starts. After the deadline the app removes the notification when an AlarmKit update reports a ring of the alarm, on Stop, and when the tasks open. Stop does this without the app in the foreground. While the app is suspended or closed, the notification stays until Stop or the next app open.
- R-7.6. A notification tap with less than 60 seconds remaining extends the deadline once to 60 seconds from now. The app reschedules the backup and persists the grace flag.
- R-7.7. Confirmation ends the session and removes the notification, backup and confirmation UI. A ringing or snoozed bridge stays in place. The store keeps a recently due bridge for a delayed intent. Stop still applies its pending edit. Pending tasks still require completion. The store preserves a restored weekly registration or armed one-time edit during those tasks. Otherwise it applies R-4.3 without starting a new check.
- R-7.8. The global switch disables checks in global, nap and custom settings. An open check continues until confirmation or completion of the next tasks with checks disabled.
- R-7.9. Edits and overrides follow Rule 1. Deletion ends the session. An initial or grace backup write that outlives its check follows R-3.3. A changed grace deadline also triggers that check. After an initial or grace write, the store cancels a separate backup if the saved session no longer owns it. The store retries cancellation of a separate backup once. If removal remains unconfirmed and the parent’s backstop slot is empty, the store saves the ID there for the next sweep or deletion. During a check the list shows an armed one-time edit as on at its new time, including for delete-after-use alarms. One-time rows stay locked during a check. Without an armed edit, a kept alarm appears off and a delete-after-use alarm stays hidden until the check ends. If an editor that was already open converts the armed time to weekly days, the check ends before the new weekly schedule takes effect.
- R-7.10. A launch prompt can request notification permission when an alarm requires it.
- R-7.11. Loading removes sessions for deleted alarms. After the 15 minute delivery window, opening ends a leftover session even if checks remain enabled. The store requires a successful read and preserves running alarms and pending tasks. An old tap cannot show the expired check.

## 8. Challenge protection

- R-8.1. The visible challenge uses the alarm’s resolved tasks. A pending request survives restoration of the weekly registration.
- R-8.2. During a challenge the force-close manager schedules a one-shot alarm about 20 seconds ahead. It replaces it every 10 seconds. Each parent has its own slot. A replacement must succeed before the previous alarm is cancelled.
- R-8.2a. A disappearing view suspends refreshes and leaves the backstop in place. Completion stops it. Stop checks the pending IDs again after scheduling. Completion revokes a late backstop and retries cancellation once. A failed cancellation leaves the slot for the next sweep.
- R-8.3. A new challenge adopts an existing orphan for that parent until a replacement succeeds.
- R-8.4. The challenge loops the alarm sound in a playback audio session, including while locked or minimized.
- R-8.5. The challenge pins system volume to the configured target through a volume view, observation and a timer. The default target is 20 percent.
- R-8.6. Playback resumes on activation, after interruptions, after route changes and after media service resets. The manager checks playback after half a second and retries up to three times.
- R-8.7. Stopping removes the player, observers, timer and volume view. The session deactivates and leaves the system volume at the alarm level.

## 9. Naps and controls

- R-9.1. A nap uses a fixed date based on its duration. It replaces the previous nap.
- R-9.2. Pause saves the remaining seconds and cancels the registration. Resume schedules from the saved duration.
- R-9.3. Extension adds minutes to the duration. It updates the remaining seconds while paused or moves the fixed date and reschedules while active.
- R-9.4. Nap changes sync the countdown Live Activity. Deletion stops it.
- R-9.5. Live Activity intents load, change and save nap state. They schedule or cancel the alarm and update the activity. Deletion clears the pending request and backstop.
- R-9.6. The link `openalarm://nap/extend?minutes=N[&id=UUID]` extends the active nap. A supplied ID must match.
- R-9.7. Snooze moves the nap’s fixed date and clears its pause state.
- R-9.8. The links `openalarm://alarm/new` and `openalarm://nap/new` and the Control Center buttons request an editor. They create no registration. A running or paused nap or a nap with an open check blocks the nap editor. The app drops routes during onboarding, ringing, pending or visible tasks, a due check, a permission prompt or another presentation. An AlarmKit read failure also blocks routing. Requests expire after 60 seconds.

## 10. Try-outs

- R-10.1. A try-out uses a fixed date and custom settings. It replaces the previous try-out, follows the normal firing flow and deletes after use.

## 11. Settings

- R-11.1. Custom settings take priority. A nap uses nap defaults if present. Other alarms that use defaults inherit the global settings.
- R-11.2. Settings changes apply Rule 1. The store replaces eligible registrations for unpaused, enabled or skipped alarms using those defaults. This includes future alarms during a failed read. If the last observed phase is ringing and no read confirms the end of that ring, the settings change leaves the registration alone. Replacing the bridges of one alarm during a read failure keeps the observed phases of the others. A replacement clears stale snooze counts except on naps.
- R-11.3. Shared settings cover snooze, checks, tasks, volume and ringtones. The volume target ranges from 0 to 100 percent.
- R-11.4. Nap duration, testing mode and Live Activity preferences persist separately. The default nap lasts 35 minutes.

## 12. Shared state

- R-12.1. The app and intents use the shared defaults suite `group.com.gretzke.openalarm` with standard defaults as fallback. Migration copies missing keys.
- R-12.2. Intents save the model. The app reloads alarms and sessions on AlarmKit updates, reconstructs phases, sweeps backstops, reconciles overrides and processes pending requests.
- R-12.3. Shared keys hold pending disarms, pending confirmations, grace flags and per-parent backstop slots.
- R-12.4. The app caches remote states for display and routing.
- R-12.5. Each reference has a separate key. The sweep keeps active IDs, pending disarms and backstops. Other references survive only for an existing parent and a firing within the past 24 hours.

### Next Alarm widget

The app publishes a versioned snapshot in one App Group defaults key. The widget only reads that snapshot. A missing, corrupt or unsupported snapshot and a failed AlarmKit read show an unavailable symbol. If the saved alarm key is missing, any AlarmKit registration makes the snapshot unavailable. With no registrations the schedule is empty. Only a verified empty schedule opens the new alarm editor on tap. Other states open the Alarm tab through `openalarm://alarms`, closing the nap bedside view. The same presentation and wake-flow guards apply as for the controls.

For each saved alarm the widget takes the earliest future registration under its own ID or a current bridge ID. A surviving bridge also counts when its alert reference matches the parent and fixed date. It ignores try-outs, orphan registrations and disarm backstops. Fixed registrations such as snoozes, naps and bridges keep their instant. A one-time wall-clock schedule keeps its first publication as the reference. If that occurrence passed more than a minute ago and AlarmKit still reports it as scheduled, the publisher resets the reference. After a time zone change the widget shows unavailable from the earlier occurrence in the original or current zone until a new snapshot arrives. If the original occurrence is still ahead at publication in the new zone, the publisher resets the reference even within the local ring minute. The widget omits the weekly registration of an off alarm, including during the five-second guard, while ringing and after Stop. Other weekly schedules use the bridge occurrence search in the local calendar, including while alerting. While tasks are open the widget shows a weekly ring only if AlarmKit holds the registration, including after Stop restores it following a snooze or an expired wake-up check. During tasks and checks the widget omits one-time wall-clock registrations unless Stop armed an edit whose date is still ahead. Only an enabled repeating alarm without an override projects a weekly occurrence after the deadline. The projection expires at the deadline. The timeline then shows unavailable until the app publishes again. An expired session produces no new projection. Overrides use the remaining bridges. A weekly parent that is still scheduled alongside them also appears in the snapshot. A parent still ringing until Stop is omitted when the bridges own future rings.

Persistence writes and AlarmKit updates request a refresh. The scheduler also requests one after each schedule or cancel attempt. A failed refresh leaves the scheduling result unchanged. The publisher serializes reads and repeats after a change during a run. It reloads WidgetKit when the rings or alarm list rows change and always on scene activation, backgrounding and significant time or time zone changes. Intents flush after scheduling or cancellation. Stop, a snooze at the limit and a failed repeating snooze start the refresh after the regular ring restoration attempt. They request the foreground before waiting for the refresh. The timeline advances at local midnight and each first ring, with an unavailable entry at the first unrepresented transition or 48 hours, within a 12-entry limit. When the five-minute reload lead time has already passed, the timeline requests a reload at the cutoff. WidgetKit controls actual delivery.

### Alarm list widget

The medium and large widgets show regular alarms in list order, including disabled alarms. A row links to `openalarm://alarm/edit?id=<UUID>`. The presentation guards in R-9.8 apply. Missing alarms fall back to the Alarm tab. Active rows and overflow link to `openalarm://alarms`. An unavailable snapshot has no controls.

The widget uses the running reasons from Rule 1. Ringing, snoozes, pending or open tasks and checks lock the row. The same labels and locks apply while the app switch is off. No action is available on a running row. A one-time edit armed by Stop shows its new time and remains locked through tasks and the check. The first projected ring also locks the row until a new snapshot arrives. An unconfirmed registration shows “Check in app”. For an override, the earliest future bridge must match the expected date within one second.

The device authenticates on, off, skip next and undo skip locally. The app serializes these requests, checks permission and the saved revision, and uses one successful AlarmKit read for both row state and running reasons. An unreadable store or AlarmKit read blocks the request. The app also checks the schedules of owned registrations. A fixed or local occurrence from ten seconds before the tap through two seconds after it blocks every action, even while AlarmKit reports it as scheduled. These restrictions apply only to widget actions.

Accepted requests use the store’s enable path. Skip requires repeat days and no live time modification. The displayed occurrence must match the scheduler’s choice within one second and both dates must be more than two seconds away. A skipped series keeps its switch on. Turning it off disables the series. Undo follows Rule 2. When today is left out, the row is on, has no skipped date and offers skip for the next registered ring. A replacement bridge can take the place of the weekly registration during undo. A surviving obsolete registration gets one cancellation retry only after a fresh read confirms a mismatch and the registration is unchanged, scheduled and outside the protected window. The widget requests a fresh snapshot after every action, including refusals.

## 13. Startup and diagnostics

- R-13.1. Startup loads settings, alarms and sessions. For builds 114 through 116 it marks a matching future fixed reference as a snooze if the count is positive. If the launch read fails, migration waits for the first successful read. It excludes naps, check backups, planned bridge dates and bridges more than an hour ahead. It clears an orphaned challenge state if no pending ID resolves to that parent. An existing session then takes precedence over the scheduled state.
- R-13.2. Opening refreshes permissions and remote state. On launch and open, a successful read lets the store keep the newest scheduled bridge for each date within an override and remove older duplicates. Ringing, snoozed and pending bridges are excluded. The store drops a duplicate ID only after confirming removal. The store recovers expired checks before showing confirmations. With permission and a successful read it repairs missing enabled weekly alarms and applies deferred changes. It leaves existing registrations alone unless a change is pending. A pending Stop restores a missing weekly registration. Opening during a suspended Stop write can submit the same weekly ID twice. Overrides, checks, snoozes, pauses, one-time alarms, naps and try-outs are excluded. The store syncs the nap activity.
- R-13.3. Pending or stored challenges take priority over checks, even on a failed read. With a successful read, the store repairs an orphaned check state and inspects bridges or the parent registration. Without a registration the phase is idle.
- R-13.4. Creating, updating and enabling require AlarmKit authorization. Notification permission controls local check notifications.
- R-13.5. The diagnostics export includes hidden alarms, IDs, dates, triggers, recurrence and delete-after-use flags. It excludes names, tasks and ringtones.
- R-13.6. Parent schedules, cancellations and deletions log reasons and results. The first settings write includes the cancellation result. A retry logs its own result. Repeated results for the same alarm log at most once per minute. A changed result logs immediately. Errors include domain and code.
- R-13.7. The log retains 300 entries. Each presentation path logs a visibility block once until it passes the visibility check.

## 14. Persistence and upgrades

- R-14.1. The alarm array uses `OPENALARM_USER_ALARMS_V1`. The store quarantines corrupt data.
- R-14.2. Decoding reconstructs triggers, repeat days and nap configuration from flat fields. Legacy wake-check fields feed custom settings. An old skip date without an override restores the enabled state.
- R-14.3. New alarms default to `changedWhileRunning = false`. Loading a legacy session moves `modifiedDuringSession` to the alarm only when no override exists. This preserves a skip or modified time. R-13.1 covers legacy references without `isSnooze`.

## 15. Testing intervals

- R-15.1. A zero-minute nap lasts five seconds.
- R-15.2. A zero-minute snooze lasts five seconds.
- R-15.3. A zero check delay or response timeout lasts five seconds each.
- R-15.4. A try-out uses the supplied interval in seconds.

## Known limitations

- Item 24. If an edit precedes the first evidence of a ring, Stop can still arm a later time today. A scheduled registration alone does not establish that the alarm rang.
- D-3. The alarm write lock covers the app process. It cannot coordinate separate processes.
- D-9. There is no fallback recovery notification.
