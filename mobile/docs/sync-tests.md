# Sync tests: the five Phase 0 tests, with evidence (Task 10)

Status: in progress. The procedures are fixed; results are filled in as each test is run.

This is the G1 evidence (Plan 4: "all five sync tests pass on Android"). The G1 decision note (keep or replace Supabase and PowerSync) is written by the planner with the user from this record. A FAIL is a valid result and is recorded in full, never patched quietly.

How the phone side works: [first-sync.md](first-sync.md). The table: [backend/docs/sync-probe.md](../../backend/docs/sync-probe.md). Fake data only.

## 1. Set-up

| Item | Value |
|---|---|
| Phone | Samsung SM-G960U1 (Galaxy S9), Android 10 |
| App | Kharis Care 1.0.0, development build (`npx expo start --dev-client --localhost --clear`) |
| Packages | React Native 0.88.1, Expo ~58.1.1, `@powersync/react-native` ^2.4.1, `@op-engineering/op-sqlite` ^18.2.5, `@supabase/supabase-js` ^2.120.0 |
| Backend | Hosted `kharis-care-dev` (London), migrations 1 to 19; PowerSync Development instance (EU), Sync Streams, WebSocket connection |
| Login | Carer A (`carer.a@test.local`) of Test Agency A |
| Access token lifetime | 3600 seconds (1 hour), read from the dashboard, not changed |
| Refresh tokens | Reuse detection on; reuse interval 10 seconds |
| Database tests | Not touched by this task. Baseline before starting: 715 passing in 20 files |

**The phone is also the laptop's internet (hotspot).** Airplane mode on the phone takes the laptop offline too, and would cut Metro, which served the app over the hotspot. So:

- Metro runs over the USB cable (`--localhost`; Expo sets up `adb reverse`). After a phone reboot, `adb reverse tcp:8081 tcp:8081` is run once. Airplane mode does not affect USB.
- Tests whose SQL can wait until the phone is back online (T1, T2, T4a, T5) were run with the hotspot as the only connection.
- Tests that need a hosted SQL step while the phone is offline (T3, T4b) wait for a separate Wi-Fi connection for the laptop. See section 9.

## 2. The dev-only helper

Two actions, in development builds only, for running T2 and T3 on one phone.

| Action | What it does |
|---|---|
| **Upload the next note twice** (dev panel at the bottom of My notes) | Turns on a one-shot switch in the connector. The next batch is uploaded and stored, then the connector acts as if the server's answer was lost, so the batch stays in PowerSync's real upload queue. PowerSync sends it again; the repeat must come back as `23505` (duplicate id), count as done, and the queue must empty. This is the real-life case: the signal drops just after a note is sent. |
| **Correct this note** (under each note) | Saves the text in the note box as a new note whose `corrects` is that note's id, through the normal `saveNote()` and its save gate. |

In development builds each note also shows the first 8 characters of its id and "Correction of …" where it applies, to match notes with the SQL output. The connector logs `DEV sync_probe: …` lines in the Metro terminal when the switch fires and when a `23505` counts as done (codes only).

**Tightened after the CodeRabbit review (2026-12-12).**

- The switch is used up by the **first batch uploaded after arming**, whatever happens, so it can never carry over to a later note. It simulates the lost answer only if that batch's notes were **all stored** by the server ("Used"). Otherwise (a note already on the server, or a dropped note) nothing is simulated ("Skipped"). Skipped makes no claim about whether the note is stored; Metro's own lines show which case it was.
- It can be armed only while **nothing is waiting to upload**, so it applies to the next note the tester adds.
- The panel shows the switch's real state:
  - "On", with a Cancel button;
  - then "Used: the note was stored, then kept in the queue to be sent again" (the Metro `23505 … counted as done` line shows the repeat);
  - or "Skipped".
- Only the latest tap may arm the switch. Cancel and closing the panel (sign-out) both cancel any earlier tap still counting the queue, so the switch cannot come back after a Cancel or carry into another session.
- "Correct this note" works only on a **Saved** note, so a correction never depends on a note that could still be refused.

Re-checked on the phone the same day:

- "Correct this note" was greyed out on a waiting note.
- Arming while a note waited showed "Wait until all notes have uploaded".
- Cancel removed "On".
- Arming then adding a note showed "Used…", and Metro logged `batch stored by the server; pretending the answer was lost, so it stays queued`, then `23505, already on the server, counted as done`.

T2 was run before these changes. Its PASS rests on the server checks (one row; the manual duplicate refused), which do not depend on the log wording.

Files: `src/components/dev-tools.tsx` (new), `src/lib/powersync/connector.ts`, `src/lib/powersync/database.ts` (`saveNote` takes an optional `corrects`), `src/app/index.tsx`.

**How a production build leaves it out.** Every helper line is inside `if (__DEV__)`, which is false in a production build, and the bundler deletes that code. The panel file is outside `app/` (every file there becomes a screen, even in production) and is loaded with `require()` inside the `__DEV__` check, so it is never bundled.

**Proof (2026-12-12).** A production bundle was built with `npx expo export --platform android --no-bytecode` and searched, then deleted:

| Text searched | Found in production bundle |
|---|---|
| `Developer tools` | 0 files |
| `DEV sync_probe` | 0 files |
| `Upload the next note twice` | 0 files |
| `Correct this note` | 0 files |
| `devLoseNextAnswer` | 0 files |
| `Waiting to upload` (control, normal screen) | 1 file |
| `sync_probe upload dropped` (control, connector) | 1 file |

Repeated after each round of CodeRabbit changes (same day). The new dev-only texts were also absent, 0 files each:

- `Wait until all notes have uploaded`
- `lost-answer switch`
- `kept in the queue to be sent again`
- `Skipped: that note` (earlier wording), then `Skipped: nothing was simulated`
- `not a new store`
- `simulated lost answer`
- `devLostAnswer`

The two control texts were found again each time.

## 3. How evidence was taken

- Every note is a test label typed on the phone (`T1-1`, `T4a-middle`, …), so the SQL can pick out exactly one test's rows.
- Checks are run in the hosted SQL editor. The queries are kept in a gitignored file; in words they are: the rows for a label with both times; the count with first and last arrival; **duplicates**, meaning the same note text and phone time stored more than once (a duplicate upload would carry a new id, so this is the real check, not the primary key); and **leaks**, meaning any test row that is not Carer A's.
- Timings: a stopwatch started when airplane mode is turned off, stopped when the last note shows "Saved"; plus the server times of the first and last row.
- Metro terminal lines for the helper.
- Phone clock: about 2 seconds ahead of the server (seen in Task 9). Order is judged by the server's `created_at`.

## 4. T1. Offline write, then upload

**Procedure.** Online, signed in, queue empty. Airplane mode on. Add `T1-1`, `T1-2`, `T1-3`, `T1-4`, `T1-5` in that order. Airplane mode off and start the stopwatch; stop it when all five show "Saved". Run the checks for `T1-%`.

**Pass criteria.** Exactly five new rows reach the hosted `sync_probe`, none lost, none duplicated, each with the phone's `device_created_at` and a server `created_at`; the status line shows when it finished. The time from reconnect to the last row arriving is recorded.

**What happened (2026-12-12).** Five notes were added offline. By accident they were typed in the order `T1-2`, `T1-3`, `T1-4`, `T1-5`, `T1-1`. All showed "Waiting to upload". After airplane mode was turned off, all five turned "Saved". The status box then read "Online", "All notes uploaded", "Last synced at 02:29 PM" (Harare time, UTC+2). Nothing odd was seen on the phone.

**Evidence.**

| Note | Phone time (`device_created_at`, UTC) | Server time (`created_at`, UTC) |
|---|---|---|
| T1-2 | 12:27:31.052 | 12:29:36.727 |
| T1-3 | 12:27:49.631 | 12:29:37.696 |
| T1-4 | 12:28:00.028 | 12:29:38.879 |
| T1-5 | 12:28:33.328 | 12:29:39.728 |
| T1-1 | 12:28:48.507 | 12:29:40.580 |

- Rows for `T1-%`: **5**. Duplicates (same note and phone time stored twice): **0**. Leaks (test rows that are not Carer A's): **0**.
- Reconnect to the last note showing "Saved" (stopwatch): **13.6 seconds**.
- First to last row arriving on the server: **3.9 seconds**, about one note per second.
- The server received the notes in exactly the order the phone saved them.

**Result. PASS.**

Notes: the first row arrived roughly 10 seconds after reconnecting (PowerSync's reconnect delay, as in Task 9). After that, each note is one request, sent one after another, at about one per second over the phone's mobile connection to London. See section 10.

## 5. T2. Repeated upload does nothing

**Procedure.**
- (a) Online. Tap "Upload the next note twice", then add `T2-1`. Watch the Metro terminal for the "pretending the answer was lost" line, then the "23505 … counted as done" line. Wait until the note shows "Saved" and the status says all notes uploaded. Run the checks for `T2-%`.
- (b) In the SQL editor, insert a row that reuses `T2-1`'s id. Then count the rows with that id.

**Pass criteria.** Still exactly one row for that id; the app treats the repeat as done (error code 23505 only, logged by code) and the queue empties; no second row.

**What happened (2026-12-12).**

(a) Online, "Upload the next note twice" was tapped, then `T2-1` was added. The Metro terminal showed, in order:

```
LOG  DEV sync_probe: pretending the answer was lost; the batch stays queued
INFO [PowerSync]: Could not apply checkpoint due to local data. Will retry at completed upload or next checkpoint.
LOG  DEV sync_probe: 23505, already on the server, counted as done
INFO [PowerSync]: Could not apply checkpoint due to local data. Will retry at completed upload or next checkpoint.
```

The first upload stored the note. The connector then acted as if the answer was lost, so the batch stayed in PowerSync's queue. PowerSync sent the same batch again; the server answered `23505`; the connector counted it as done, and there were no further retries, so the queue emptied. While the note was queued, PowerSync held back the server's copy ("Could not apply checkpoint due to local data"), which is the intended behaviour: the phone's queued write is not overwritten. The label changes on the phone were not watched closely (attention was on the terminal). Afterwards `T2-1` showed "Saved" and the status box "All notes uploaded".

(b) In the SQL editor, an insert reusing `T2-1`'s id was refused:

```
ERROR: 23505: duplicate key value violates unique constraint "sync_probe_pkey"
DETAIL: Key (id)=(d4aa5835-2bd9-4fcb-8398-115a19bbe0b8) already exists.
```

**Evidence.**

- One row: `T2-1`, id `d4aa5835-…`, phone time 12:40:09.094, server time 12:40:09.174 (UTC).
- Rows for `T2-%` after both repeats: **1**. Duplicates: **0**. Leaks: **0**.

**Result. PASS.**

Also seen: a development-only warning, `VirtualizedList: You have a large list that is slow to update`. It is about the list's rendering speed in a development build, not sync. Worth keeping in mind for the real app's list screens.

## 6. T3. Edit conflict is handled by append

**Procedure.** Online, add `T3-original` and let it show "Saved". Airplane mode on. Type `T3-phone correction` and tap "Correct this note" on `T3-original`. Meanwhile, in the hosted SQL editor, insert `T3-server correction` with `corrects` set to the original's id, as Carer A (privileged path). Airplane mode off. Check the phone and run the T3 checks.

**Pass criteria.** Both correction rows exist, the original is unchanged, nothing overwritten or deleted, and both show on the phone after sync.

**What happened.** _To be filled in._

**Evidence.** _To be filled in._

**Result.** _To be filled in._

## 7. T4. Reconnect after a long offline period

The real three-day offline weekend is a separate confirmation after G1 (from Friday 18 December 2026).

### T4a. At least two hours offline

**Procedure.** Online, signed in, queue empty. Airplane mode on. Add `T4a-start`. Stay offline at least 2 hours (the access token lasts 1 hour); the app may go to the background and the screen may sleep. Add `T4a-middle` about halfway and `T4a-end` just before reconnecting. Open the app, airplane mode off. Run the checks for `T4a-%`, and the session checks (same session refreshed after the reconnect, no new sign-in).

**Pass criteria.** The session refreshes without a sign-in, all notes upload, no loss, no duplicates, the app is not stuck.

**What happened (2026-12-12).** The phone was on the charger. Airplane mode went on just before `T4a-start` was added (16:53 Harare time, 14:53 UTC); the status had last synced at 4:51 PM. Between notes the app was left in the background with the screen off; it was not force-stopped. `T4a-middle` was added about an hour later and `T4a-end` about two hours after the start. Before reconnecting the status read "Offline (retrying)", "3 notes waiting to upload", "Last synced at 4:51 PM". Airplane mode off at about 19:00 Harare time. **No sign-in was asked for.** The upload took longer to start than in the other tests; all three turned "Saved" **44.7 seconds** after reconnecting (stopwatch).

While reconnecting, the development build showed these errors (red overlays):

1. `[PowerSync]: Sync error Error: Closed. Original cause [Error: [PSYNC_S2103] JWT has expired].` (also as an `RSocket error`): the PowerSync service refused the expired access token the phone still held. Correct behaviour.
2. `[PowerSync]: Sync error Error: Could not read the session: unknown`: the connector asked Supabase for the session and the token refresh failed, most likely because the network was not fully back yet. "unknown" is the connector's own wording: it logs only an error code, and this error had none, so the log does not say what went wrong (see section 10).

PowerSync retried; the refresh then succeeded and the notes uploaded 7 seconds later.

**Evidence.**

| Note | Phone time (UTC) | Server time (UTC) |
|---|---|---|
| T4a-start | 14:53:09.046 | 17:00:38.418 |
| T4a-middle | 15:55:51.323 | 17:00:40.420 |
| T4a-end | 16:56:31.821 | 17:00:42.656 |

Rows for `T4a-%`: **3**. Duplicates: **0**. Leaks: **0**.

Carer A's Supabase session (times only; no token values were read):

| | Session id | Created | `refreshed_at` | Refresh tokens | Newest token |
|---|---|---|---|---|---|
| Before going offline | `420af1b4…` | 11:47:19 | 14:14:09 | 3 | 14:14:09 |
| After reconnecting | `420af1b4…` (same) | 11:47:19 | **17:00:31** | **4** | **17:00:31** |

The same session was refreshed on reconnect, and no new session was created: the phone renewed its expired token without a sign-in. `not_after` is empty (no session time limit is set).

- Offline period: about **2 hours 7 minutes** (14:53 to about 17:00 UTC), longer than the 1-hour access token.
- Reconnect to all "Saved": **44.7 seconds** (T1: 13.6 seconds). Token refresh to the first row: 7 seconds.

**Result. PASS.** The extra delay is a finding, not a failure: see section 10.

### T4b. Deactivated while offline (observation, not pass or fail)

Run last, because the other tests need Carer A active.

**Procedure.** Airplane mode on. Add `T4b-1` and `T4b-2`. The user deactivates Carer A on hosted (`public.deactivate_member`, privileged path). Airplane mode off. Record what happens to the notes, on the phone and on hosted, and what the phone shows.

This is the evidence for the "deactivated user with unsent notes" open item and the rejected-queue design. It is not fixed in this task.

**What happened.** _To be filled in._

**Evidence.** _To be filled in._

## 8. T5. Restart or crash in the middle

**Procedure.**
- (a) Airplane mode on, add `T5a-1` and `T5a-2`. `adb shell am force-stop tech.ibantu.khariscare`, reopen. Check that they are still there; airplane mode off.
- (b) Airplane mode on, add `T5b-1` and `T5b-2`. `adb reboot`. After the reboot, `adb reverse tcp:8081 tcp:8081`, reopen the app, check; airplane mode off.
- (c) Airplane mode on, add `T5c-1` to `T5c-3`. Airplane mode off, and force-stop the app a second or two after reconnecting, while the upload may be in progress (tried at different delays). Reopen.
- Half-typed note: type `T5-unsaved` without tapping "Add note", force-stop, reopen.

Run the checks for `T5a-%`, `T5b-%`, `T5c-%` after each.

**Pass criteria.** After each, the signed-in session is restored, every queued note is still there, every note reaches hosted exactly once, none lost, none duplicated. The half-typed note is recorded (expected: lost; Phase 1 must save a started visit as it is entered).

### T5a. Force-stop with queued notes (2026-12-12)

**What happened.** Offline, `T5a-1` and `T5a-2` were added (both "Waiting to upload"), and `T5-unsaved` was typed in the box without saving. The app was force-stopped with `adb shell am force-stop tech.ibantu.khariscare` and reopened. It opened straight on My notes, with no sign-in. The status read "Offline (retrying)", "2 notes waiting to upload", "Last synced at 3:02 pm". Both notes were there. After airplane mode was turned off, both turned "Saved".

**Half-typed note.** `T5-unsaved` was gone after the restart: the box was empty and it was not in the list. Tried twice, same result. It never reached the server. As expected; Phase 1 must save a started visit as it is entered, not only when a button is tapped.

**Evidence.**

| Note | Phone time (UTC) | Server time (UTC) |
|---|---|---|
| T5a-1 | 13:04:15.634 | 13:12:05.405 |
| T5a-2 | 13:04:40.888 | 13:12:10.389 |

Rows for `T5a-%`: **2**. Rows for `T5-unsaved`: **0**. Duplicates: **0**. Leaks: **0**.

The two rows arrived 5 seconds apart (about 1 second apart in T1). Most likely the second upload met a temporary network failure just after reconnecting and was retried on PowerSync's retry timer. Still exactly once.

**Result (T5a). PASS.**

### T5b. Phone reboot with queued notes (2026-12-12)

**What happened.** Offline, `T5b-1` and `T5b-2` were added (both "Waiting to upload"). The phone was restarted with `adb reboot`; airplane mode stayed on. After unlocking, `adb reverse tcp:8081 tcp:8081` reconnected Metro over USB, and the app was reopened. It opened straight on My notes, with no sign-in. The status read "Offline (retrying)", "2 notes waiting to upload", "Last synced at 3:23 pm". Both notes were there. After airplane mode was turned off, both turned "Saved".

**Evidence.**

| Note | Phone time (UTC) | Server time (UTC) |
|---|---|---|
| T5b-1 | 13:24:22.136 | 13:29:21.501 |
| T5b-2 | 13:24:39.271 | 13:29:26.031 |

Rows for `T5b-%`: **2**. Duplicates: **0**. Leaks: **0**. As in T5a, the second row arrived about 4.5 seconds after the first (a retry just after reconnecting); still exactly once.

**Result (T5b). PASS.**

### T5c. App killed while uploading (2026-12-12)

**What happened.**

- **Round 1 (kill at about 2 seconds, as the brief says).** Offline, `T5c-1` to `T5c-3` were added. Airplane mode off, and about 2 seconds later the app was force-stopped. Reopened straight on My notes, with no sign-in. The labels changed too fast to read; "…uploaded…" was glimpsed before "Saved". Ended "Online", "All notes uploaded", "Last synced at 4:19 PM".
- **Round 2 (kill during the upload).** Offline, `T5c-4` to `T5c-8` were added. Airplane mode off; the app was force-stopped the moment the first note left "Waiting to upload". To read the state reliably, airplane mode was turned on again before reopening. Reopened with no sign-in: `T5c-4` showed "Uploaded, waiting for confirmation", the rest "Waiting to upload". This was repeated once: after the second kill, `T5c-4` to `T5c-6` showed "Uploaded, waiting for confirmation", the rest "Waiting to upload". "Last synced" stayed at 4:19 PM while offline. Finally all eight turned "Saved".

**Evidence.**

| Note | Phone time (UTC) | Server time (UTC) | Phone after the kill (round 2) |
|---|---|---|---|
| T5c-1 | 14:18:20.655 | 14:19:44.044 | |
| T5c-2 | 14:18:29.996 | 14:19:44.648 | |
| T5c-3 | 14:18:41.559 | 14:19:45.172 | |
| T5c-4 | 14:24:01.237 | 14:25:21.469 | 1st kill: uploaded, waiting for confirmation |
| T5c-5 | 14:24:08.903 | **14:25:22.692** | 1st kill: **waiting to upload** |
| T5c-6 | 14:24:16.554 | 14:28:58.780 | 2nd kill: uploaded, waiting for confirmation |
| T5c-7 | 14:24:26.306 | **14:29:00.028** | 2nd kill: **waiting to upload** |
| T5c-8 | 14:24:37.238 | 14:31:19.945 | |

Rows for `T5c-%`: **8**. Duplicates: **0**. Leaks: **0**.

**A real lost answer, twice.** `T5c-5` was stored on the server 1.2 seconds after `T5c-4`, yet after the first kill the phone still had it in its upload queue: the app died after the server stored it and before the answer arrived. The same happened to `T5c-7` at the second kill. On the next connection the phone sent each again; the server refused the repeat as a duplicate id (`23505`), the connector counted it as done, and each note is still exactly one row. This is the case T2 simulated, happening for real.

The Metro terminal showed one `DEV sync_probe: 23505, already on the server, counted as done` line from this round. The terminal was full of long stack traces from the offline retries, so the second line could not be found; it most likely scrolled away. Both re-sends are certain from the data: the server already held both ids, so a re-send can only have been refused as a duplicate, and each note is one row. `WARN Trying to close for the second time` appeared again after a restart (known item from Task 9).

**Result (T5c). PASS.**

**Result (T5 overall). PASS.** After a force-stop, a reboot and kills during upload, the session was always restored without a sign-in, every queued note was still there, and every note reached hosted exactly once. The half-typed note was lost, as expected.

## 9. Summary

| Test | Result | Key evidence | Date |
|---|---|---|---|
| T1 Offline write, then upload | PASS | 5 of 5 rows, 0 duplicates, 0 leaks; 13.6 s from reconnect to all "Saved"; 3.9 s first to last row | 2026-12-12 |
| T2 Repeated upload does nothing | PASS | Same batch sent twice: second answer 23505, counted as done, queue emptied; manual duplicate refused (23505); 1 row, 0 duplicates, 0 leaks | 2026-12-12 |
| T3 Edit conflict by append | _pending_ | | |
| T4a Long offline period | PASS | About 2 h 7 min offline (token lasts 1 h); same session refreshed on reconnect, no sign-in; 3 of 3 rows, 0 duplicates, 0 leaks; 44.7 s to all "Saved" after expired-token errors | 2026-12-12 |
| T4b Deactivated while offline | observation | | |
| T5 Restart or crash | PASS | Force-stop, reboot and kill during upload: always signed in again without a sign-in, every queued note kept and stored exactly once (2 + 2 + 8 rows, 0 duplicates, 0 leaks); two real lost answers resolved by 23505; half-typed note lost (expected) | 2026-12-12 |

**Deviations from the brief (agreed with the user, 2026-12-12):**

- T2a uses "Upload the next note twice" (a simulated lost answer through the real queue) instead of re-sending the last uploaded note from memory, so that "the queue empties" is really tested.
- T4b runs last, after T5, because T5 needs Carer A active. Reactivating Carer A afterwards is a separate decision for the user.
- T3 and T4b need the laptop online while the phone is offline. They wait for a separate Wi-Fi connection; if it is not available before G1, the planner reschedules them.
- Metro runs over USB, because the phone is also the laptop's hotspot.

## 10. Backend fixes list, and what looks harder than planned

_To be filled in after the tests._
