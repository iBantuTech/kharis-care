# Sync tests: the five Phase 0 tests, with evidence (Task 10)

Status: complete. T1, T2, T4a and T5 were run in Task 10 (2026-12-12); T3 and T4b in Task 10b (2026-12-14). T4b was run again after Task 13b (2026-12-16): PASS, see section 7. The three-day offline test (Task 14) was run on a second phone from 19 to 22 Dec 2026: data PASS, session recovery FAIL, see section 11. The repair (Task 14b) and its phone tests are in section 12.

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
| Database tests | Not touched by this task. Baseline before starting: 715 passing in 20 files (Task 10); 772 passing in 22 files (Task 10b) |
| Task 10b (T3, T4b) | 2026-12-14, the laptop on its own Wi-Fi, so the hosted SQL editor stayed reachable while the phone was in airplane mode. Metro still over USB. Phone, app and versions unchanged |

**The phone is also the laptop's internet (hotspot).** Airplane mode on the phone takes the laptop offline too, and would cut Metro, which served the app over the hotspot. So:

- Metro runs over the USB cable (`--localhost`; Expo sets up `adb reverse`). After a phone reboot, `adb reverse tcp:8081 tcp:8081` is run once. Airplane mode does not affect USB.
- Tests whose SQL can wait until the phone is back online (T1, T2, T4a, T5) were run with the hotspot as the only connection.
- Tests that need a hosted SQL step while the phone is offline (T3, T4b) waited for a separate Wi-Fi connection for the laptop and were run in Task 10b on 2026-12-14. See section 9.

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

**Since Task 13b (2026-12-16)** notes go through the server function `submit_probe_note`. A repeated upload now comes back as "duplicate" instead of `23505`, and the Metro line says `duplicate, already on the server, counted as done`. A dropped note no longer exists: it is a rejected note. Two new buttons add notes the server holds or refuses; see [held-notes.md](held-notes.md), section 7.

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

**What happened (2026-12-14).** Online, `T3-original` was added and showed "Saved". The SQL check took a "before" picture of it (id, text, both times). Airplane mode on. `T3-phone correction` was typed and saved with "Correct this note" on `T3-original`; it showed "Waiting to upload" and "Correction of 9887b621". A read-only check confirmed the server had no correction yet. Then, with the phone still offline, `T3-server correction` was inserted in the hosted SQL editor as Carer A with `corrects` set to the original's id (privileged path, fake data), and a check showed the original plus that one correction. Airplane mode off. All three notes then showed "Saved" on the phone, the server's correction with "Correction of 9887b621".

The Metro terminal showed, three times, `[PowerSync]: Could not apply checkpoint due to local data. Will retry at completed upload or next checkpoint.` While the phone's own correction was still queued, PowerSync held back the server's data; the server's correction appeared on the phone only after the phone's upload finished. This is PowerSync's designed behaviour (local writes are never overwritten by a download), and partly why this reconnect was slower than T1. `WARN Trying to close for the second time` appeared again (known dev warning).

**Evidence.**

| Note | id | Phone time (UTC) | Server time (UTC) |
|---|---|---|---|
| T3-original | `9887b621…` | 17:02:05.014 | 17:02:07.088 (same before and after) |
| T3-phone correction | `79ebfc31…` | 17:17:06.726 | 17:26:14.730 |
| T3-server correction | `cbef0674…` | 17:23:23.235 | 17:23:23.235 |

- Rows for the original and its corrections: **3**. Both corrections point at the original; the original's text and both times are exactly as in the "before" picture. Nothing was overwritten or deleted.
- Duplicates: **0**. Leaks: **0**.
- On the phone after sync: all three, each "Saved".
- Offline period: about 9 minutes. Reconnect to everything shown (stopwatch): **23.25 seconds**.

**Result. PASS.** Two people "editing" the same note offline produce two corrections side by side; neither wins and nothing is lost. Deciding which correction is right stays a human job, which the real screens must show.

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

**Procedure.** Airplane mode on. Add `T4b-1` and `T4b-2`. The user deactivates Carer A on hosted with `public.deactivate_member`. Airplane mode off. Record what happens to the notes, on the phone and on hosted, and what the phone shows. Then force-stop and reopen the app, try to sign in as Carer A, and leave reactivation to the user.

This is the evidence for the "deactivated user with unsent notes" open item and the rejected-queue design. It is not fixed in this task.

**Correction to the procedure (found 2026-12-14).** `deactivate_member` and `reactivate_member` have **no privileged path**. Called straight from the SQL editor, the deactivation failed with `P0001: You must be signed in to change a member` and changed nothing. With the user's agreement, both were run in the SQL editor **as Owner A**: inside one transaction the editor took Owner A's signed-in identity (`request.jwt.claims` with Owner A's user id, then `set local role authenticated`) and called the same function. This is exactly what happens when an owner deactivates a carer in the app, so the audit events show source `app` with Owner A as the actor. No other hosted change was made.

**What happened (2026-12-14).**

1. Airplane mode on. `T4b-1` (id `15d71df0…`) and `T4b-2` (id `b7c1fb9e…`) were added at 21:58 Harare time (19:58 UTC); both showed "Waiting to upload".
2. Carer A was deactivated as Owner A. The function returned `0` (nobody and no clients to move). Status `deactivated`; audit event `member.deactivated`, source `app`, at 20:05:01 UTC.
3. Airplane mode off, with the phone's screen recorder running. The timeline below is read from frames of that recording (about every 1.3 seconds, timed by the recorder's own clock), so each time is accurate to about 2 seconds.

| After airplane mode off | Phone |
|---|---|
| 0 s | Both notes "Waiting to upload" |
| about 13 s | Wi-Fi connected; both still "Waiting to upload" |
| between about 13 and 24 s | **Both turn "Uploaded, waiting for confirmation"** |
| about 28 s | **The whole list empties: "No notes yet."** Every note on the phone is gone, the T1 to T5 and T3 notes too, not only `T4b-1` and `T4b-2`. "Sign out" looks enabled |
| to about 44 s (end of recording) | Still "No notes yet" |

   The Metro terminal showed:

   ```
   WARN  sync_probe upload dropped: P0001
   WARN  sync_probe upload dropped: P0001
   ```

   between two `Could not apply checkpoint due to local data` lines, then `Trying to close for the second time`.

4. The app was force-stopped (`adb shell am force-stop tech.ibantu.khariscare`) and reopened. It opened on the **sign-in screen** with "This account is not active in an agency. Please speak to your manager." At start-up the app looked up Carer A's membership, found it not active, and signed out on this phone only.
5. Signing in as Carer A was refused with the same message, **6.25 seconds** from tapping "Sign in" (stopwatch).
6. **The user decided to reactivate Carer A** (as Owner A). Status `active`; audit event `member.reactivated`, source `app`, at 20:43:12 UTC. Carer A then signed in, and every earlier note came back from the server, **except `T4b-1` and `T4b-2`**.

**Evidence.**

- Rows for `T4b-%` on the server: **0**. Neither note was stored, and neither is on the phone any more. **Both notes are lost.**
- Error code for each: `P0001`, the code Postgres gives an error raised by a function. The insert met the `sync_probe` writer fence (migration 19), which refuses a writer whose membership is no longer active ("Your access changed while this request was running"). The connector treats any refusal that is not temporary as final under the probe's policy, so it dropped both notes and logged only the code.
- Queue: it **emptied** (it did not block); the notes were dropped, not kept.
- Sync: it **did connect** after the reconnect. The stream sends a deactivated member nothing, so PowerSync removed every synced note from the phone. After the restart nothing synced, because the app had signed out.
- Audit trail for Carer A: `member.added` (2026-12-11), `member.deactivated` (20:05:01 UTC), `member.reactivated` (20:43:12 UTC), all source `app`.
- **Not captured:** the status box during the reconnect (the recording showed the top of the list only). Sign-out was not tested separately, because the app signed out by itself at the restart.

**What it shows.** A carer deactivated while offline loses every note written offline, silently. The server refuses the notes, the app drops them with only a code in a developer log, and for a few seconds the phone shows them as "Uploaded, waiting for confirmation". Then all synced data disappears from the phone with no message. The deactivation itself worked as designed: the writer fence refused the writes, and sync and sign-in were closed to the deactivated member. The loss comes from the probe's drop policy, which real care tables must never copy (see section 10).

### T4b re-run after Task 13b (2026-12-16): PASS

The same test, after the server got its held shelf (Task 13) and the phone stopped dropping refused notes (Task 13b). The record above is kept as it was. How it works now: [held-notes.md](held-notes.md).

**Offline, app open.** `P4-1` and `P4-2` were written in airplane mode, Carer A was deactivated (12:15:23 UTC), and airplane mode was turned off. Phone times were read from the screen recording and are approximate.

| | 14 December | 16 December |
|---|---|---|
| The two notes | Dropped, **lost** | Both **held** on the server, `author_not_active`, received 12:19:24 and 12:19:27 UTC |
| What the notes showed | "Uploaded, waiting for confirmation" | Straight from "Waiting to upload" to **"Rejected"** with the reason, about 20 to 23 s after reconnecting |
| The other notes | All disappeared, no message | The Saved notes disappeared by about 26 s; the rejected notes stayed, with their text |
| After closing and opening the app | "This account is not active in an agency. Please speak to your manager." | The same |

Afterwards one note was accepted and one dismissed, as Owner A. After Carer A was reactivated and signed in, the accepted note was Saved, once, and the dismissed one still showed as Rejected.

**Offline, app closed (new test, P4b).** `P4b-1` and `P4b-2` were written offline and the app was closed. Carer A was deactivated (14:20:03 UTC). When the app was opened online, it sent both notes first (held at 14:24:05 and 14:24:07 UTC), then showed the sign-in screen with the same message.

**Still open:** while the app is running, nothing tells the carer that they were deactivated (item 10 in section 10).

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
| T3 Edit conflict by append | PASS | Phone and server corrected the same note while the phone was offline: 3 rows (original unchanged plus both corrections), both corrections on the phone, 0 duplicates, 0 leaks; 23.25 s from reconnect to everything shown | 2026-12-14 |
| T4a Long offline period | PASS | About 2 h 7 min offline (token lasts 1 h); same session refreshed on reconnect, no sign-in; 3 of 3 rows, 0 duplicates, 0 leaks; 44.7 s to all "Saved" after expired-token errors | 2026-12-12 |
| T4b Deactivated while offline | OBSERVATION | Both queued notes refused (`P0001`, writer fence) and dropped by the probe policy: 0 rows, lost. Shown "Uploaded, waiting for confirmation" about 13 to 24 s after reconnect, then the whole list wiped at about 28 s with no message; at restart signed out with "not active in an agency"; sign-in refused (6.25 s). Carer A reactivated by the user; earlier notes came back, the two T4b notes did not | 2026-12-14 |
| T4b re-run after Task 13b | PASS | Both queued notes held on the server (`author_not_active`), 0 lost; Rejected on the phone about 20 to 23 s after reconnecting, never shown as uploaded; also with the app closed (P4b). Details in section 7 | 2026-12-16 |
| T5 Restart or crash | PASS | Force-stop, reboot and kill during upload: always signed in again without a sign-in, every queued note kept and stored exactly once (2 + 2 + 8 rows, 0 duplicates, 0 leaks); two real lost answers resolved by 23505; half-typed note lost (expected) | 2026-12-12 |
| Task 14 Three-day offline (second phone, release build) | Data PASS, session FAIL | Offline between about 73 h and 73 h 20 min (the moment Wi-Fi came back was not recorded); 8 of 8 notes stored once, 0 duplicates, 0 held, 0 leaks; the 8 rows arrived on the server 4.6 s apart, first to last (the time of the restart online was not recorded); same session renewed, no new sign-in; BUT after a force-stop offline the app showed sign-in and could not be used, and online it stayed there until reopened. Details in section 11 | 2026-12-22 |

**Deviations from the brief (agreed with the user, 2026-12-12):**

- T2a uses "Upload the next note twice" (a simulated lost answer through the real queue) instead of re-sending the last uploaded note from memory, so that "the queue empties" is really tested.
- T4b runs last, after T5, because T5 needs Carer A active. Reactivating Carer A afterwards is a separate decision for the user.
- T3 and T4b need the laptop online while the phone is offline. They waited for a separate Wi-Fi connection and were run in Task 10b on 2026-12-14.
- Metro runs over USB, because the phone is also the laptop's hotspot.

**Deviations in Task 10b (agreed with the user, 2026-12-14):**

- T4b: `deactivate_member` has no privileged path, so the deactivation (and later the reactivation) was run in the SQL editor as Owner A's signed-in identity, not as an operator. Audit source `app`, not `operator`.
- T4b: the timeline was read from frames of the phone's screen recording (about every 1.3 s), not from a stopwatch, so the times are approximate (about 2 s).
- T4b: the status box during the reconnect was not captured, and sign-out was not tried separately (the app signed out by itself at the restart).

**Device and versions:** as in section 1, unchanged for Task 10b: Samsung SM-G960U1 (Galaxy S9), Android 10; Kharis Care 1.0.0 development build; React Native 0.88.1, Expo ~58.1.1, `@powersync/react-native` ^2.4.1, `@op-engineering/op-sqlite` ^18.2.5, `@supabase/supabase-js` ^2.120.0; hosted `kharis-care-dev` migrations 1 to 19; PowerSync Development instance (EU), WebSocket.

## 10. Backend fixes list, and what looks harder than planned

Nothing here was fixed in Task 10 or 10b. The phases are proposals for the planner and the owner; each fix is its own task with its own brief. "Phase 1" means the first real care tables (visits).

**Status after Task 14b (Dec 2026).** The second table is the original list. Items not named here have not changed.

| # | Status |
|---|---|
| 2 | **Built in Task 14b.** The sign-in is renewed as soon as Supabase answers, before sync connects. Phone proof: O2 (section 12) |
| 3 | **Done.** The connector logs the error code, HTTP status and error type |
| 7 | **Done for the probe.** A rejected note leaves the upload queue, so it no longer holds back downloads. Exception: with 100 held notes for one author, the next one waits in the queue |
| 8 | **Done for the probe.** Refused notes are held on the server or kept on the phone, never dropped. Real care tables still need their own version, and managers need screens |
| 9 | **Done.** A refused note is never shown as uploaded |
| 10 | **Mostly done (Task 14b).** A deactivated carer's unsent records are sent and held. After an outage or a start the carer is told and signed out. A phone that stays online is not told at once. Phone proof: O8 (section 12) |
| 11 | **Still open.** The refusals still share `P0001`; the phone compares the message text, in one file |
| 13 | **Built in Task 14b.** See [first-sync.md](first-sync.md), section 9. Phone proof: O1 to O4 (section 12) |
| 14 | **Waiting:** a release build without `--skip-server` (section 12, Part 3) |

| # | Finding (seen in) | Why it matters | Proposed fix | Proposed phase |
|---|---|---|---|---|
| 1 | About 1 second per note on upload: one request per note, one after another (T1, T5c) | A carer coming back from a long offline shift with many records waits minutes, and every extra request is another chance of a lost answer | Batch uploads for the real tables (several rows per request), keeping "duplicate id counts as done" | Phase 1 |
| 2 | Slow first sync after a long offline period: 44.7 s after about 2 hours offline. The expired token was refused (`PSYNC_S2103`), then the first token refresh failed and was retried (T4a) | Carers will often be offline for longer than the 1-hour token | Refresh the Supabase token as soon as the network returns, before PowerSync reconnects | Phase 1 |
| 3 | The connector logs "unknown" for errors that have no code (T4a) | A real failure cannot be diagnosed from the log | Also log the error type and HTTP status. Never the token or a session | Phase 1, with the real connector |
| 4 | After reconnecting, the second note often arrives about 5 s after the first (T5a, T5b) | Retries after a reconnect are normal; if the app shows them as errors, carers will worry or retry by hand | Treat retries as normal in the status display; show an error only when a record is really stuck | Phase 1 |
| 5 | A crash or force-stop loses half-typed text (T5a) | A carer can lose a visit record typed before the app died | Save a started visit as it is typed, not only when a button is tapped | Phase 1 |
| 6 | Development-only noise: `Trying to close for the second time` (T5, T3, T4b) and `VirtualizedList: You have a large list that is slow to update` (T2) | Hides real problems in the log; the list warning hints at slow list screens | Look again in the package-update task; build the real list screens for long lists | Package-update task; Phase 1 screens |
| 7 | While the phone has writes waiting, PowerSync does not apply the server's data (`Could not apply checkpoint due to local data`). In T3 the server's correction reached the phone only after the phone's own upload finished (T2, T3) | Correct by design (local writes are never overwritten), but a record that keeps failing to upload could hold back everything coming down to the phone, including office changes | The rejected-records design (item 8) must move a refused record out of the upload queue into a visible "rejected" place, so it never blocks downloads | Phase 1, with item 8 |
| 8 | **Refused records are dropped silently.** Both T4b notes were refused (`P0001`) and thrown away by the probe policy; only the code reached a developer log (T4b) | A carer's care record can vanish without anyone knowing. Never acceptable for real care records | A visible rejected-records queue: keep the refused record on the phone, show it to the carer, and make it reachable by a manager. Never drop. The probe's policy must not be copied | **Phase 1, blocker: before any real care table and before the pilot** |
| 9 | A refused record is shown as "Uploaded, waiting for confirmation" for several seconds (T4b) | The carer believes the record is safe when it is not | Separate states: waiting, uploaded and not yet confirmed, confirmed, refused | Phase 1, with item 8 |
| 10 | Deactivation wipes the phone with no message: about 28 s after reconnecting, every synced record disappeared from the list. Only at the next start-up did the app say "not active in an agency" (T4b) | Ties to the open item "deactivated user with unsent notes". A deactivated carer may still hold records nobody else has | Owner and planner decision first: what happens to a deactivated member's unsent records (kept, sent to a manager, or exported), and what the phone shows. Then the app detects "not active" while running and explains it | Phase 1 decision, before the pilot |
| 11 | The writer fence's refusals use the general code `P0001` (T4b) | The app cannot tell "your access changed" from any other refusal, so it cannot react to it properly | Give the fence and similar refusals their own error codes (a migration; the owner decides the codes) | Phase 1 backend |
| 12 | `deactivate_member` and `reactivate_member` have no operator (privileged) path; an operator must act as a manager of the agency (T4b procedure) | Platform staff cannot deactivate someone without taking a manager's identity, and the audit then names that manager as the actor | Decide whether the platform needs an operator-only tool, like `private.discharge_client`, with source `operator` in the audit | Later backend task (owner decision) |
| 13 | **Offline cold start shows sign-in** (Task 14). After about 3 days offline, a force-stop and reopen showed the sign-in screen and the app could not be used offline. Back online it stayed on sign-in until closed and reopened; then it signed in by itself and uploaded everything. Cause: when the access token has expired and the renewal cannot reach the server, Supabase keeps the saved session but reports "no session" at start-up; `_layout.tsx` treats that as signed out. Notes were kept (the sign-out path refuses to clear unsent notes) | Breaks "never block care": a carer whose phone kills the app after about an hour offline cannot see or record anything until they are online again | At start-up, keep the user in when a saved session exists and only the renewal failed for lack of network. React to a later renewal (or a returning network) without a restart. Prove it with this test (force-stop offline after more than 1 hour) | Before the pilot; soon, as Phase 1 screens depend on it |
| 14 | **Release builds failed** (Task 14 build): `app.json` had `web.output: "server"`, so the release build also made a server bundle that needs `better-sqlite3`. Worked around with one line in the gitignored `android/app/build.gradle` (`extraPackagerArgs = ["--skip-server", "--max-workers", "2"]`) | Without the workaround no release build can be made | Fixed in Task 17 (`web.output` is now `"single"`); still to do: a release build without the workaround, on a phone other than the one under test | With item 15 |
| 15 | **R8 never tested** (Task 14): release builds have the Android code shrinker on by default; the Task 14 build turned it off (owner's decision), and op-sqlite ships no R8 rules | A shrinker fault can appear only in a real release, possibly only on a rare path such as a reconnect | One small task: release build with R8 on, then the quick sync check and an offline force-stop | After Task 17 and before the pilot |
| 16 | **The empty space of a closed keyboard can stay** (Task 14b, S9, 27 Dec 2026). Once, on the sign-in screen, the Sign in button was out of view until the app was restarted. Ten more tries on 28 Dec did not show it again. Cause not known; probably a missed "keyboard closed" message. Not new: the older sign-in screen used the same `KeyboardAvoidingView`. The visit screen uses it too | A carer can think that Sign in or Check out is gone | Make both screens, sign-in **and** visit, take the space back every time. If it happens again in a test: swipe up, then open and close the keyboard. If neither reaches the button, stop: decide before the merge | Its own small task, before the pilot |

**What looks harder than planned.**

- **Refused records and deactivation together.** The writer fence works, but on the phone a refusal currently means silent loss and then a wiped screen. Getting this right needs decisions (who sees a rejected record, what a deactivated carer's phone keeps) as well as code. It is the biggest piece of work found by these tests.
- **Offline-safe identity.** The phone needs its own membership and agency ids, but `memberships` is not synced; today they are read at an online sign-in and cached. T4b shows the cache can outlive the membership: until the next start-up, the app kept running as a member who was no longer active.
- **Phone variety.** One phone (the S9) needed WebSocket instead of the HTTP stream. Newer phones and other Android versions need a check before the pilot.

(Written 2026-12-14. Since Task 13b a refused record is no longer lost; see the status table above.)

Offline correctness itself held: across T1 to T5 no record was duplicated or leaked, and every record from an active member reached the server exactly once. The only saved record lost was in T4b, by the probe's designed drop. Separately, T5a lost half-typed text that had never been saved, after a force-stop (expected; item 5).

## 11. Three-day offline test (Task 14)

**Why.** Spec 8 and Spec 11: the app must work offline for at least three days, then sync with nothing lost or duplicated (G1 condition C2). The longest test before this was T4a, about 2 hours. This one ran about three days, on a phone away from the laptop, with ordinary use and no developer tools.

**Result.** Data: **PASS**. Session recovery: **FAIL** (fixes list item 13). Every note reached the server exactly once. But the app could not recover the sign-in by itself after an offline cold start.

### Set-up

| Item | Value |
|---|---|
| Phone | HUAWEI nova 9 (NAM-LX9), EMUI 13.0.0 (reports Android 12), arm64-v8a, 8 GB. Covers G1 condition C4 only in part: a second brand and a newer Android, but this phone type normally has no Google services (assumed, not checked) |
| Build | Standalone release build (`app-release.apk`), JavaScript bundled inside, debug keystore, not published. Commit `6e5659f` (last mobile change `f74795a`, Task 15). R8 off (owner's decision; item 15) |
| Build command | From `mobile\android`: `.\gradlew.bat app:assembleRelease -x lint -x lintVitalRelease -x test "-PreactNativeArchitectures=arm64-v8a" "-Pandroid.enableMinifyInReleaseBuilds=false"` (13 min 18 s). Needed one line in the gitignored `build.gradle` (item 14) |
| Packages | As in [packages.md](packages.md) at Task 15: Expo ~58.1.4, React Native 0.88.2, `@powersync/react-native` 2.4.1, `@op-engineering/op-sqlite` 18.2.5, `@supabase/supabase-js` 2.120.0 |
| Backend | Hosted `kharis-care-dev`, migrations 1 to 29, Sync Streams version 6, WebSocket |
| Login | Carer A (`carer.a@test.local`) |
| What a release build changes | No developer buttons, no red error boxes, no logs on screen. The `.env.local` values are fixed inside the app at build time |

**Production-bundle check (19 Dec, on the installed APK's own bundle).** 0 hits for the 20 developer-only texts and the old drop policy `sync_probe upload dropped`. Found: `Waiting to upload`, `Rejected means a note was not`, `ingest.de.sentry.io`, `submit_probe_note`. No secret key: the only `sb_secret_` text is the Supabase library checking key types.

**Without the laptop.** With Metro closed and the cable unplugged, the app opened on the sign-in screen and signed in online. Every earlier note showed Saved.

**Quick sync check on this phone (online, 19 Dec): PASS.** `H-1` was Saved online. `H-2` and `H-3`, added offline, survived a force-stop and were Saved 7.19 s after reconnecting (S9: 24 to 42 s). The checks that need developer buttons were not possible.

### Timeline (server times in UTC; Harare is UTC+2)

| When | What |
|---|---|
| Sat 19 Dec 12:52:47 | Server before: Carer A active, 53 notes (`H-1` to `H-3` included), 0 `W-` notes, 11 held rows. Session `9bd6cda9…` created at 12:24:58, not yet renewed |
| Sat 19 Dec 13:00 | Airplane mode on, Wi-Fi off; `W-Sat-1` written. Battery 55% |
| 19 to 22 Dec | One note each morning and evening, each shown as Waiting to upload. The app was opened from the background each time and never asked for a sign-in |
| Tue 22 Dec 13:57:55 | Still offline. Server unchanged: 53 notes, 0 `W-`, 11 held |
| Tue 22 Dec 14:01:08 | `OWNER-W-1` added as Owner A through `submit_probe_note` (outcome stored): another member's note while the phone was offline |
| Tue 22 Dec, before reconnecting | Force-stop and reopen while offline: **the sign-in screen appeared**, and signing in offline was impossible (item 13). The phone restart was then skipped |
| Stage A (time not recorded) | With the app open on the sign-in screen, Wi-Fi on: the app did **not** leave the sign-in screen |
| Tue 22 Dec 14:21:09 | The same session `9bd6cda9…` was renewed. Probably the app's background renewal during Stage A, which the screen ignored (inferred from the times; no recording) |
| Stage B | Force-stop, then reopen online: signed in at once with no typing, all 8 notes uploaded |
| Tue 22 Dec 14:23:50.97 to 14:23:55.60 | All 8 `W-` notes arrived, in the order written, 4.6 s first to last (about 0.66 s per note) |
| Tue 22 Dec 14:28:00 | Server after: 61 notes (+8), 8 `W-`, 11 held |

Offline time: at least 73 h 0 min (`W-Sat-1` at 13:00:52 UTC to 14:01:08 UTC, when the phone was still offline during W1) and at most 73 h 20 min (to the session renewal at 14:21:09 UTC). Wi-Fi came back during Stage A at a time that was not recorded.

### The notes

| Note | Phone time (UTC) | Server time (UTC) | State shown before reconnect | After |
|---|---|---|---|---|
| W-Sat-1 | 19 Dec 13:00:52 | 22 Dec 14:23:50.97 | Waiting to upload | Saved |
| W-Sat-2 | 19 Dec 20:00:57 | 22 Dec 14:23:52.11 | Waiting to upload | Saved |
| W-Sun-1 | 20 Dec 08:02:27 | 22 Dec 14:23:52.65 | Waiting to upload | Saved |
| W-Sun-2 | 20 Dec 20:00:15 | 22 Dec 14:23:53.35 | Waiting to upload | Saved |
| W-Mon-1 | 21 Dec 08:00:35 | 22 Dec 14:23:53.94 | Waiting to upload | Saved |
| W-Mon-2 | 21 Dec 20:00:27 | 22 Dec 14:23:54.48 | Waiting to upload | Saved |
| W-Tue-1 | 22 Dec 08:01:13 | 22 Dec 14:23:55.04 | Waiting to upload | Saved |
| W-Tue-2 | 22 Dec 13:00:55 | 22 Dec 14:23:55.60 | Waiting to upload | Saved |

### Server checks (read-only, after reconnect)

| Check | Result |
|---|---|
| Count | 53 before, 61 after: +8, one per note |
| Every `W-` note present once | Yes, 8 rows |
| Duplicates (same note and phone time) | None |
| Held rows | None for `H-` or `W-`; held total unchanged at 11 |
| Leaks | 0 `W-` notes from anyone else; `OWNER-W-1` is on the server but did **not** reach Carer A's phone |
| Session | The same session renewed, no new session. The S9's old Carer A session (17 Dec) was gone, which fits the S9 signing Carer A out for Task 17 |

### Why the sign-in screen appeared (item 13)

1. The access token lasts 1 hour. After three days it had long expired.
2. At a cold start Supabase tries to renew it. Offline, the renewal cannot reach the server.
3. Supabase (`auth-js` 2.120.0) keeps the saved session for a network failure, but reports "no session" for this start.
4. `_layout.tsx` takes "no session" as signed out and shows the sign-in screen. The sign-out path refuses to clear unsent notes, so all 8 stayed on the phone, with the record of whose they were.
5. Online, Supabase renewed the session in the background, but the screen reacts only to sign-in events, so it stayed on sign-in. A fresh start found a valid session and went straight in.

During the three days the phone kept the app running in the background, so there was no cold start. T5a passed on the S9 because its token was still fresh.

### Sentry

No Sentry event arrived from the Huawei after the reconnect. The release build has no safe test trigger. The planned alert-email test on the plain free plan (Mon 21 Dec, from the S9's debug build) was not run; it is still open.

### Deviations from the brief

- The force-stop was done only on Tuesday, before reconnecting. The restart and the note below 15% battery were not done (missed in the instructions). After the force-stop showed sign-in, the restart was skipped because it would show the same.
- No screen recording; times come from the server.
- The reconnect came between about 1 h and 1 h 20 min after the 72 hours; its exact time was not recorded.
- Hosted was changed during the test, never for Carer A or Agency A: Task 17 erased and rebuilt Agency B test data and tested as Carer B on the S9; Carer A was signed out on the S9.
- The build needed the one-line workaround (item 14) and R8 was off (item 15).
- The quick sync check could not include the checks that need developer buttons.

## 12. Opening without signal (Task 14b)

**Why.** Task 14 found that a carer with an expired sign-in and no signal landed on the sign-in screen (fixes list item 13). How it works now: [first-sync.md](first-sync.md), section 9.

### When each test runs

| When | Phone and build | Tests |
|---|---|---|
| **Done, 26 Dec 2026** | S9, development build, on the cable | O6, O9, O10, O13 |
| **Done before the merge, 29 and 30 Dec 2026**, on the final code (`d1f79ed`) | S9, development build, on the cable | O1, O7a, O2 and O3 as one run, then O5, then O7b |
| **After merge, before G2 (Fri 15 Jan 2027)** | S9 | O8, O11 (development build) |
| **Date open: when the owner has the phone. Needed before G2 (Fri 15 Jan 2027).** It takes one day and one night. Fallback, if the owner decides so: the same tests in a release build on the S9 | Huawei, release build | O1, O2, O3, O4, as separate steps |
| **By Fri 8 Jan 2027** | S9, development build | O12, O14 |

If a test before the merge fails: no merge. Fix it on this branch and run that test again. If a later fix changes the sign-in or sync code, decide which tests to repeat before the merge.

If the SIM cannot give mobile data without internet (see the rules), O7a and O7b may follow the merge, marked WAITING.

**G1 condition C2 stays open** until O1 to O4 have passed in a release build, on the Huawei or, if the owner decides so, on the S9. Task 14 already gave the three-day result for the data (section 11); these tests give the missing part, the session recovery.

### Rules

- **S9:** Carer B. **Huawei:** Carer A.
- Fake words only. Mock location app on. On the Huawei, check first that the mock position is used.
- Mobile data **off** on the phone under test, except where a step says otherwise. The laptop needs its own internet.
- **"Mobile data without internet"** means mobile data on, Wi-Fi off, and a SIM with no data bundle and no airtime. It takes the place of Wi-Fi without internet: the app does not look at the kind of connection, only at whether Supabase answers.
- **Prove it first.** A mobile data sign shows (4G, LTE, H+ or similar), **and** a website not opened before hangs, fails or shows the operator's "buy data" page in Chrome. If Chrome says "offline" at once, it does not count. Write the result as "PASS on mobile data without internet".
- "Wait 65 minutes" means: airplane mode on, nothing connects. Do not change the token lifetime.
- **Development build:** keep the cable in and Metro running, also in airplane mode, except during a 65-minute wait. Red boxes in airplane mode are normal: tap Dismiss.
- **Heat.** Start a test only when the battery is below 38 °C. Stop at 45 °C. During a 65-minute wait the phone is off the cable, with the screen off. Connect it again before you open the app, then run `adb reverse tcp:8081 tcp:8081`. If the S9 passes 45 °C again in normal use, or its battery is swollen: stop testing on it, and the owner and the planning chat choose another phone.
- **Every sign-out in O5 and O7b** is timed, with the battery temperature. More than 2 seconds: say so in the results.
- Run **CHECK 1** before and after every test, and write down the numbers.
- If something differs: stop, take a picture, report it.

**CHECK 1: the counts** (SQL editor, only reads)

```sql
select u.email, m.status,
  (select count(*) from auth.sessions s where s.user_id = u.id) as sessions,
  (select count(*) from public.visit_events e where e.membership_id = m.id) as events,
  (select count(*) from public.visit_task_results r where r.membership_id = m.id) as answers,
  (select count(*) from public.visit_notes n where n.membership_id = m.id) as notes,
  (select count(*) from public.held_records h where h.membership_id = m.id) as held
from auth.users u join public.memberships m on m.user_id = u.id
where u.email in ('carer.a@test.local', 'carer.b@test.local')
order by u.email;
```

**CHECK 2: what arrived** (only reads; for the Huawei write `carer.a`). Nothing may be there twice.

```sql
with me as (
  select m.id from public.memberships m join auth.users u on u.id = m.user_id
   where u.email = 'carer.b@test.local')
select 'event' as kind, e.kind as what, e.occurred_at, e.received_at
  from public.visit_events e where e.membership_id = (select id from me)
union all
select 'answer', r.outcome || coalesce(' ' || r.reason, ''), r.occurred_at, r.received_at
  from public.visit_task_results r where r.membership_id = (select id from me)
union all
select 'note', left(n.body, 40), n.occurred_at, n.received_at
  from public.visit_notes n where n.membership_id = (select id from me)
union all
select 'HELD', h.target_table || ' ' || h.reason_code || ' ' || coalesce(h.payload->>'visit_task_id', '-'), null, h.received_at
  from public.held_records h where h.membership_id = (select id from me)
order by received_at desc
limit 40;
```

**ADD VISITS: once at the start of each test day.** Six visits for Carer B; use a new one for each test. For Carer A change three words: `carer.b` to `carer.a`, `owner.b` to `owner.a` (it appears **twice**), `B3` to `A3`.

```sql
begin;
select
  set_config('test.carer', (select m.id::text from public.memberships m
    join auth.users u on u.id = m.user_id where u.email = 'carer.b@test.local'), true),
  set_config('test.client', (select c.id::text from public.clients c
    join public.memberships m on m.agency_id = c.agency_id
    join auth.users u on u.id = m.user_id
   where u.email = 'owner.b@test.local' and c.display_name = 'Test Client B3'), true),
  set_config('request.jwt.claims', json_build_object(
    'sub', (select id from auth.users where email = 'owner.b@test.local'),
    'role', 'authenticated')::text, true);
set local role authenticated;
select n as visit, public.add_visit(
    current_setting('test.client')::uuid,
    current_setting('test.carer')::uuid,
    date_trunc('minute', now()) + n * interval '5 min',
    date_trunc('minute', now()) + interval '10 hours') as visit_id
from generate_series(1, 6) as n
order by n;
commit;
```

**Start Metro** (development build), from `C:\dev\kharis-care\mobile`:

```powershell
npx expo start --dev-client --localhost --max-workers 2 --clear
```

### Part 1: before merge (S9, development build)

**O6. Nobody signed in, offline**
1. Wait for "Nothing waiting to upload". Tap **Sign out**.
2. Airplane mode **on**.
3. Type any email and password. Tap **Sign in**.
4. *See:* "No connection. You need the internet to sign in. After that, the app also works without it." The button works again.
5. Airplane mode **off**.

*Server:* no change.

**O9. Ordinary sign-out and sign-in, with the time**
1. Sign in as Carer B. *See:* the visits.
2. Start the screen recorder.
3. Tap **Sign out**.
4. *See:* the sign-in screen. **Write down the seconds from the tap to that screen.** More than 2 seconds: tell the planner before the PR.
5. Sign in as Carer B again. *See:* the same visits.

*Server:* the record counts do not change.

**O13. A different carer on the same phone**
1. Open a visit as Carer B. Type half a note. Do not save it.
2. Go back. Tap **Sign out**.
3. *See:* the question about the unsaved note. Tap **Delete and sign out**.
4. Sign in as **Carer A**.
5. *See:* only Carer A's visits, nothing of Test Client B3, and "Online".
6. Sign out. Sign in as Carer B.
7. *See:* Carer B's visits. The half note is gone.

*Server:* the record counts do not change.

**O10. Sign out offline, with the time**
1. Wait for "Nothing waiting to upload". Airplane mode **on**.
2. Wait for "No connection. Your work is saved on this phone."
3. Start the screen recorder. Tap **Sign out**.
4. *See:* "You need the internet to sign in again. Sign out anyway?" Tap **Go back**. *See:* still signed in.
5. Tap **Sign out** again, then **Sign out** in the question. **Write down the seconds.** More than 2 seconds: tell the planner before the PR.
6. Phone Settings, Apps, Kharis Care, **Force stop**. Open the app.
7. *See:* the sign-in screen and no visits.
8. Airplane mode **off**. Sign in again.

*Server:* the old session stays, so `sessions` goes up by 1 after step 8. That is expected.

**O1, O7a, O2 and O3: one run**
1. Prove "mobile data without internet" (see the rules). Then Wi-Fi **on**. Run ADD VISITS and CHECK 1. Mock location app on. **If the SIM cannot give it**, still do this run for O1, O2 and O3: keep mobile data **off** in step 3, skip steps 9 and 10, and in step 11 turn airplane mode **off** just before Wi-Fi **on**. O7a and O7b stay WAITING.
2. Open the app. Wait for "Online. Nothing waiting to upload". Open a new visit and wait for its tasks.
3. Wi-Fi **off**, mobile data **on**, then airplane mode **on**, in this order. Later, only mobile data comes back.
4. Check in and wait 20 seconds. Answer one task. Type half a note. Do not save it.
5. Wait 65 minutes. **Restart the phone.** Airplane mode must still be on.
6. Connect the cable. On the laptop, run `adb reverse tcp:8081 tcp:8081` (a restart removes it). Start the mock location app again.
7. Open the app. *See (O1, O3):* the visit list, **not** the sign-in screen. The visit says "Checked in". Open it: the half note is back.
8. Finish and save the note. Check out. *See:* four records, all Waiting to upload.
9. **O7a.** Airplane mode **off**, Wi-Fi still off. Check the 4G sign and Chrome again. Open the app. *See:* within about 30 seconds "No connection. Your work is saved on this phone." The visits stay.
10. **Force stop** the app. Open it. Wait 2 minutes. *See:* the visit list, not the sign-in screen.
11. **O2.** Stay on My visits. Start the screen recorder. Wi-Fi **on**, then do not touch the app. *See:* "Online" and "Nothing waiting to upload", without a restart. **Write down the seconds** from the Wi-Fi sign. Expected: within about a minute.
12. Mobile data **off**. Run CHECK 1 and CHECK 2. *Server:* `events` +2, `answers` +1, `notes` +1, nothing twice.

**O5. The server ends the sign-in**
1. Mobile data **off**, Wi-Fi **on**, "Online". Airplane mode **on**. In the visit of the run above, answer **another** task and save one note. Wait 65 minutes.
2. In the SQL editor, end Carer B's sessions. This signs Carer B out on every phone.

```sql
delete from auth.sessions
 where user_id = (select id from auth.users where email = 'carer.b@test.local');
```

3. Airplane mode **off**. Leave the app open.
4. *See:* the sign-in screen with "Your sign-in has ended. Please sign in again. Anything not yet sent is still on this phone."
5. Sign in as **Carer A**. *See:* refused: "This phone holds records from another user…"
6. Sign in as **Carer B**. *See:* the visits, and both records become Saved.

*Server:* Carer B `answers` +1, `notes` +1, once each. Carer A's record counts do not change.

**O7b. Sign out with an expired sign-in**
1. Run CHECK 1. Nothing waiting to upload. Wi-Fi **off**, mobile data **on**, then airplane mode **on**. Wait 65 minutes.
2. Airplane mode **off**, Wi-Fi still off. Check the 4G sign and Chrome. Open the app and wait for "No connection".
3. Start the screen recorder. Tap **Sign out** and confirm. **Write down the seconds.** More than 2 seconds: tell the planner before the merge.
4. **Force stop** the app. Open it. *See:* the sign-in screen and no visits.
5. Mobile data **off**, Wi-Fi **on**. Sign in.

*Server:* the record counts do not change. `sessions` goes up by 1, as in O10.

### Part 2: after merge, before G2 (S9)

**O8. Deactivated while offline**
1. Airplane mode **on**. Wait for "No connection".
2. Open a visit. Answer one task and save one note.
3. *See:* both say Waiting to upload.
4. In the SQL editor, run the **deactivate** block from [tasks-and-notes.md](tasks-and-notes.md), section 11, V33, step 3.
5. Run CHECK 1. *See:* Carer B `deactivated`.
6. Airplane mode **off**. Leave the app open.
7. *See:* within about a minute, the sign-in screen with "This account is not active in an agency. Please speak to your manager." This message proves that the row count arrived from hosted: without the count, the app keeps the carer signed in.
8. Run CHECK 2. *See:* two new `HELD` rows with `author_not_active`.
9. Run the **reactivate** block (V33, step 5). Sign in as Carer B.
10. *See:* the visits, and the two records as Rejected.

*Server:* `held` +2, `answers` and `notes` the same.

**O11. Online for more than 65 minutes**
1. Developer options: **Stay awake** on. Phone on the charger, normal Wi-Fi.
2. Open the app. Leave it open and on screen for 70 minutes.
3. Open a visit and save a note.
4. *See:* Saved, with no sign-in.

*Server:* `notes` +1.

**O12a. Sign out while a record is being sent on a bad connection.** The app never lets a carer sign out while a record waits, so this is as close as they can get.
1. Mobile data without internet (see the rules). Do the full proof, website included, and note it here and in the O7b row.
2. Open a visit. Answer one task.
3. Go back. *See:* **Sign out** is dimmed, with "You can sign out once everything has uploaded."
4. Scroll and open visits for a minute. *See:* the app does not hang.
5. Wi-Fi **on**.
6. *See:* the answer becomes Saved, usually within a minute.
7. Tap **Sign out** as soon as it can be tapped. *See:* the sign-in screen, within 10 seconds.
8. Sign in again.

*Server:* `answers` +1.

**O12b. Deactivated, with several records being sent**
1. Mobile data without internet (see the rules). Do the full proof, website included, and note it here and in the O7b row. Wait for "No connection".
2. Open a visit. Answer five tasks.
3. Run the deactivate block (O8, step 4).
4. Wi-Fi **on**.
5. *See:* the "not active" message within about a minute. The app does not hang.
6. Run CHECK 2. *See:* five new `HELD` rows, with five different task ids.
7. Run the reactivate block. Sign in again.

*Server:* `held` +5.

**O14. "Sign in again" with a half-typed note behind it** (development build). The developer button makes every renewal fail on this phone only. It changes nothing on the server and lasts until the app closes.
1. S9 on the cable, Metro running. Open the app as Carer B.
2. Airplane mode **on**. Wait 65 minutes.
3. My visits, at the bottom: tap **Make renewals fail**. *See:* "Renewing the sign-in: fails on purpose".
4. Open a visit. Type half a note. Do not save it.
5. Airplane mode **off**. Stay on this visit.
6. *See:* after about 2 to 3 minutes, at the bottom: "We could not renew your sign-in. Your work is saved on this phone."
7. Tap **Sign in again**. Sign in as **Carer A**. *See:* "That is someone else's account. Nothing has changed…"
8. Now sign in as **Carer B**.
9. *See:* the page closes, the same visit is open, the half note is still in the box, and the message is gone.
10. Finish and save the note. *See:* Saved.
11. My visits: tap **Let renewals work again**.

*Server:* Carer B `notes` +1. Carer A's record counts do not change. Sentry may show one "Sign-in not renewed" issue: mark it Resolved.

### Part 3: the release build and the Huawei

**The build** (fixes list item 14). In the gitignored `android/app/build.gradle`, remove only `"--skip-server"`; the line becomes `extraPackagerArgs = ["--max-workers", "2"]`. Stop Metro. From `C:\dev\kharis-care\mobile\android`, with R8 off for this build:

```powershell
.\gradlew.bat app:assembleRelease -x lint -x lintVitalRelease -x test "-PreactNativeArchitectures=arm64-v8a" "-Pandroid.enableMinifyInReleaseBuilds=false"
```

Then install it over the old app (do not uninstall), one phone on the cable at a time:

```powershell
adb install -r app\build\outputs\apk\release\app-release.apk
```

**O1 and O2. Open offline, then come back**
1. Online: open the app. *See:* "Online".
2. Airplane mode **on**. Open a visit and type half a note. Do not save it.
3. Wait 65 minutes.
4. **Force stop** the app. Open it.
5. *See:* the visit list, **not** the sign-in screen.
6. Open the same visit. *See:* the half note is back.
7. Check in. Answer one task. Finish and save the note. Check out.
8. *See:* four records, all Waiting to upload.
9. Go to My visits. Start the screen recorder.
10. Airplane mode **off**. Do not touch the app.
11. *See (O2):* "Online" and "Nothing waiting to upload", without a restart. **Write down the seconds from the moment Wi-Fi connects.** Expected: within about a minute.

*Server:* `events` +2, `answers` +1, `notes` +1.

**O3. Phone restart during a visit**
1. Online: open a new visit. Check in. Wait for Saved.
2. Airplane mode **on**. Answer one task. Wait 65 minutes.
3. **Restart the phone.** Check that airplane mode is still on.
4. Start the mock location app again. Open Kharis Care. *See:* the visit list, with this visit "Checked in".
5. Save a note. Check out.
6. Airplane mode **off**. *See:* everything Saved.

*Server:* `events` +2, `answers` +1, `notes` +1.

**O4. Overnight and a low battery**
1. Evening, online: open the app. *See:* "Online".
2. Airplane mode **on**. Check in to a visit. Save one note.
3. Leave the phone **off** the charger. Let the battery fall below 15 percent at some point.
4. Below 15 percent: open the app and answer one task. *See:* it is saved.
5. Next morning, still offline: **Force stop** the app. Open it.
6. *See:* the visit list. All three records say Waiting to upload.
7. Check out. Airplane mode **off**. *See:* everything Saved.

*Server:* `events` +2, `answers` +1, `notes` +1.

### Results

| Test | S9 | Huawei | Times and notes |
|---|---|---|---|
| O1 Opens offline with an expired sign-in | PASS | WAITING | 29 Dec 2026, commit `d1f79ed`, one run with O2, O3 and O7a. Last online 17:37, opened at 19:03 in airplane mode: the visit list, not the sign-in screen, and the half note was back. CHECK 1, Carer B, before and after: sessions 2 and 2, events 0 and 2, answers 0 and 1, notes 0 and 1, held 4 and 4; Carer A the same (3, 3, 2, 3, 13). CHECK 2: the four new records once each, in the order made. Battery 40.2 °C about 15 minutes after the run; not measured before or during it |
| O2 Comes back without a restart | PASS | WAITING | 29 Dec 2026, commit `d1f79ed`. From the tap on Wi-Fi: "Online" after about 28 s, "Nothing waiting to upload" after about 39 s, the app not touched (screen recording). All four records on the server between 17:09:33 and 17:09:45 UTC. Counts: see O1 |
| O3 Phone restart during a visit | PASS | WAITING | 29 Dec 2026, commit `d1f79ed`. Restarted at about 18:55 (the phone's own record), still in airplane mode. The visit said "Checked in" (17:42); then the note and the check-out (19:03) were saved offline. Counts: see O1 |
| O4 Overnight, low battery | only as the fallback | WAITING | |
| O5 The server ends the sign-in | PASS | not planned | Commit `d1f79ed`, two runs. **29 Dec 2026:** answer saved offline at 21:46, airplane mode off at 22:57. The app was closed about 28 s after Wi-Fi came back and opened again: the right words on the sign-in screen; Carer A was refused with the right words; Carer B signed in and the answer became Saved. No note was made in this run (forgotten). The app's own sign-out ("Signing out…", nobody tapped it) took about 5 s, online: more than 2 seconds, cause unknown. Battery 33 °C at the start, about 38 °C at that sign-out, at most 39.8 °C later (phone log). CHECK 1, Carer B, before and after: sessions 2 and 1, events 2 and 2, answers 1 and 2, notes 1 and 1, held 4 and 4. **30 Dec 2026, again with the app left open:** answer and note saved offline at 23:21 and 23:22, airplane mode off at 00:38. The sign-in screen with the right words came by itself about 30 s later; its own sign-out took about 2 s. Carer B signed in: both records Saved. Battery at most about 38 °C (phone log). CHECK 1, Carer B, before and after: sessions 1 and 1, events 2 and 2, answers 2 and 3, notes 1 and 2, held 4 and 4. CHECK 2: every new record once. Carer A the same in both runs (3, 3, 2, 3, 13) |
| O6 Nobody signed in, offline | PASS | not planned | 26 Dec 2026. The right words about 0.3 s after the tap; the button came back. **Again on 27 Dec 2026, commit `d1f79ed`:** PASS, about 0.4 s. The sign-out just before it, online, took about 4.5 s. Later, back online, the keyboard closed but its empty space stayed and the Sign in button was out of view; the owner restarted the app. On 28 Dec the keyboard was closed 10 more times on the same screen, and the button came back every time (the phone's battery was at 49.1 °C). Not tried: whether scrolling reaches the button. CHECK 1 before and after the same (Carer B: sessions 2, events 0, answers 0, notes 0, held 4; Carer A: 3, 3, 2, 3, 13); CHECK 2 the same 4 `HELD` rows |
| O7a Connected, but no internet (mobile data) | PASS on mobile data without internet | not planned | 29 Dec 2026, commit `d1f79ed`. H+ sign with data arrows; in Chrome a page kept loading for more than 10 s, with "No internet connection" above it. The app kept the visits and said "No connection. Your work is saved on this phone." After a force stop: the visit list again. It stayed open there for about 38 s, not the planned 2 minutes. **The 2 minutes were done on 30 Dec 2026**, at the start of O7b: after a force stop the app stayed open for about 2 minutes 20 s, and the visits stayed. Counts: see O1 |
| O7b Sign out with an expired sign-in (mobile data without internet) | PASS on mobile data without internet; network proof incomplete (no website opened) | not planned | 30 Dec 2026, commit `d1f79ed`. Last synced 01:10, airplane mode off at 02:19, Wi-Fi off. Mobile data sign with arrows; Chrome said "No internet connection" and its start page kept loading for more than 15 s (no website was opened this time; the same SIM as in O7a). The question "You need the internet to sign in again. Sign out anyway?" came. Sign-out took about 1.5 s from the tap to the sign-in screen (screen recording), battery about 38.5 °C. After a force stop, still without internet: the sign-in screen, no visits. Back on Wi-Fi, Carer B signed in and the visits came back about 40 s after the tap on Sign in: slow, cause unknown: "Signing in…" about 17 s (limit 30 s), "Getting things ready…" about 11 s (the membership check inside it has a limit of 15 s), then about 12 s until the first sync. In both O5 runs the visits came about 5 to 6 s after the tap. Time it again in O8. For about 1 s the list said "No visits in the next 7 days" before the visits came. Battery at most 42.3 °C, after the test (phone log). CHECK 1, Carer B, before and after: sessions 1 and 2, as expected, events 2 and 2, answers 3 and 3, notes 2 and 2, held 4 and 4; Carer A the same (3, 3, 2, 3, 13). CHECK 2: no new rows |
| Short check on real Wi-Fi without internet: the visits stay, "No connection", and it comes back by itself | WAITING | not planned | Does not block the merge |
| O8 Deactivated while offline | WAITING | not planned | |
| O9 Ordinary sign-out and sign-in | PASS | not planned | 26 Dec 2026. Sign-out took 1.4 s, online (screen recording). The same 6 visits came back; server counts unchanged. **Again on 27 Dec 2026, commit `d1f79ed`:** PASS. Sign-out took 1.4 s, online (screen recording). The visits came back. CHECK 1 and CHECK 2: see O6 |
| O10 Sign out offline | PASS | not planned | 26 Dec 2026. The warning came, and Go back kept the carer signed in with the 6 visits. Sign-out took about 1.5 s, in airplane mode (screen recording). After a force stop, still offline: the sign-in screen, no visits. After signing in online the 6 visits came back. Sessions went from 1 to 2, as expected; other server counts unchanged |
| O11 Online for more than 65 minutes | WAITING | not planned | |
| O12a, O12b Records being sent on a bad connection | WAITING | not planned | |
| O13 A different carer on the same phone | PASS | not planned | 26 Dec 2026. The draft question came, and Go back kept the draft. Carer A saw nothing of Carer B and synced; Carer B's 6 visits came back without the deleted draft. Two sign-outs, about 1.3 s each, online (screen recording). Server counts unchanged |
| O14 "Sign in again" | WAITING | not planned | |
| Release build without `--skip-server` | | WAITING | |
| Production-bundle check ([packages.md](packages.md), section 4) | | WAITING | |
