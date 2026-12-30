# Tasks and notes on the phone (Task 18c)

What the carer sees and does with a visit's care tasks and their own notes, how it is saved and sent, and the phone checklist. The visit screens themselves (list, check-in, check-out, location) are in [visit-screens.md](visit-screens.md). The server side is in [care-tasks.md](../../backend/docs/care-tasks.md) and [visit-notes.md](../../backend/docs/visit-notes.md). Fake data only until the pilot.

Design approved by the owner on 22 Dec 2026 ("all as recommended").

## 1. The rules

- **Never block care.** An answer or a note is always saved on the phone: without a check-in, on a cancelled visit, on a withdrawn task. Nothing here waits for the network.
- **Nothing is changed or deleted.** An answer or a note is saved once. A change is a **new** record that points at the old one (`corrects`).
- **Nothing is lost.** A refused record is copied to a phone-only table before it leaves the upload queue, and shows as Rejected with plain words (the Task 13b rule). Sign-out is blocked while anything exists only on this phone.
- **An answer holds codes only.** Words about a client go in a note.
- **What is typed is saved as it is typed** (G1 condition C3): a started note survives a closed app, a restart or a flat battery.
- **Everything comes from the phone's own database,** so it works the same in airplane mode.
- **Note words, task labels and drafts never go into Sentry, a log or a breadcrumb.**

## 2. The Tasks section

On the visit screen, under the Check in and Check out buttons.

**Groups.** By care area, always in the order of the old paper care plan. Empty groups are hidden. An area the app does not know goes under Other. Inside a group: by the manager's order (`sort_order`), then by label, then by id.

| Code | Words |
|---|---|
| `safe_environment` | Safe environment |
| `communication` | Communication |
| `breathing` | Breathing |
| `eating_drinking` | Eating and drinking |
| `elimination` | Elimination |
| `personal_cleansing_dressing` | Personal cleansing and dressing |
| `body_temperature` | Body temperature |
| `mobilising` | Mobilising |
| `sleeping` | Sleeping |
| `other` | Other |

**A task with no answer:** its label and two big buttons, **Done** and **Not done**. Done saves at once. Not done shows the six reasons as big buttons, and **Go back**; tapping a reason saves at once.

| Reason code | Words |
|---|---|
| `client_declined` | Client said no |
| `client_unwell` | Client was unwell |
| `client_unavailable` | Client was not there |
| `not_needed_today` | Not needed today |
| `could_not_complete` | Could not finish it |
| `other` | Another reason |

**A task with an answer:** "Done" or "Not done: Client said no", the status word (section 6), the reason if it was rejected, and **Change**. Change shows Done / Not done / Go back. Choosing what is already the answer saves nothing. Anything else saves a new answer that corrects the current one.

**A withdrawn task** (a manager took it off the visit): a grey box with "No longer needed". Its answer, if any, stays visible. With no answer it shows only **Record it anyway**, which opens Done / Not done: never blocked, but a carer working down the list does not answer it by mistake.

**Tasks change while the screen is open.** A task added after the check-in appears, and a withdrawn one turns grey, without leaving the screen. An answer is never hidden.

**The current answer** is the server's rule: leave out every answer that another answer corrects, then take the newest (by the phone's time, then the server's time, then the id). Answers still waiting to upload count, and so do rejected copies: a Rejected answer stays the current one, with its word, as a rejected check-in does (the owner's rule from Task 17).

**Two plain lines under a task.** Neither ever blocks anything.

- While the answer is "Client was not there": "If the client did not answer the door, call the office now." The manager flag comes with the Phase 2 live view; the agency's no-access policy is a question for the operator and a clinical-safety adviser.
- While the answer is "Another reason": "Add a note about this?" with **Add a note**, which opens the note box below. A note is offered, never asked for.

## 3. The Notes section ("Your notes")

Only the carer's own notes reach the phone, so a colleague's notes are never shown.

**Add a note** opens a box of several lines. Under it: the counter, **Save note** and **Cancel**. One box at a time, so there is one draft per visit.

**The limits** are the server's: at most **1,500 characters** and at most **3,000 bytes as sent**. "As sent" means the words written as JSON in UTF-8, without the two quote marks: a letter is 1 byte, `€` 3, an emoji 4, a line break, quote mark or backslash 2, an invisible control character 6. The phone counts exactly as the server does, so a note it lets through is never refused as too large.

- **The counter** says "N characters left": the smaller of the characters left and the bytes left, so it is honest for plain words (characters run out first) and for many line breaks or emoji (bytes run out first). At 0: "The note is full."
- **Typing or pasting past a limit** keeps the longest start that fits. It cuts between whole characters, so no emoji is broken in half. If a paste was cut while a little room is left (an emoji that did not fit), it says "Some of the pasted words did not fit."
- **Saving:** the words are trimmed at both ends. A blank note cannot be saved.

**The list:** the current notes, newest first: leave out every note that another note corrects (waiting and rejected ones included). Each shows its day and time, a "Correction" label if it corrects an earlier note, the words, the status word, the reason if rejected, and **Correct this note**.

**Correct this note** opens the box filled with the old words. **Save correction** works once the words have changed, and saves a new note that corrects the old one; the old one leaves the list.

**A carer cannot withdraw a note, only correct it.** A note written on the wrong visit stays there (Phase 2 corrections).

## 4. Drafts

- **Saved** in the phone-only table `note_drafts`: half a second after the last key press, at once when the app goes to the background, when the carer taps outside the box, and when the visit screen closes.
- **Restored** when the carer opens that visit again: the box opens with the words, a new note or a correction as it was.
- **Removed** in the same step that saves the note, after any draft save still waiting has finished: a draft can never come back after its note was saved. **Cancel** with words asks "Delete this unsaved note?" (**Keep writing** / **Delete**); a blank box asks nothing. Either way the box closes only when the draft was really deleted; otherwise it stays open with "This note could not be deleted on the phone. Please try again." and the box is saved again as a draft.
- **Before a note is saved,** any draft save still waiting is written first, so if saving fails the newest words are kept.
- **At the carer's own sign-out:** "You have a note you have not saved. Delete it and sign out?" (or "You have N notes ..."), with **Go back** and **Delete and sign out** (the owner's decision, 2026-12-22; there is no "keep" choice, so no note words stay on a signed-out phone). A draft never greys out the Sign out button.
- **When the app signs someone out** (for example they were deactivated), drafts are kept hidden for that same user. When a different person signs in on the phone, they are deleted without blocking that person, or a deactivated carer's phone could never be used again. They are deleted only after the server has confirmed that person is an active member: a refused sign-in, or one while the server is down, deletes nothing.

A draft is not a record: it never uploads and never blocks anything.

## 5. "You have not checked in. Check in now?"

Asked after an answer or a note has been **saved**, only when all of these are true: the visit is planned for today (a visit over midnight counts on both days), it is not cancelled, the phone has no check-in and no check-out for it, and the app has not asked about this visit since it was opened.

- **Check in now** is the ordinary check-in (Task 17): the time of this tap, the location as usual.
- **Not now** goes on. It is not asked again for that visit until the app is restarted.
- Never asked on another day's visit: "now" would be the wrong time for its check-in.

A silent automatic check-in would need a server column saying how the event was made: Phase 2.

## 6. Sending

**One queue, in the order things were saved.** PowerSync keeps one upload queue for check-ins, answers and notes, and a temporary problem stops the whole queue. So an original always reaches the server before its correction. A check-in joins the queue only when its location search ends (up to 20 seconds), so an answer made in that time can arrive first; the server does not need a check-in for answers.

| Phone table | Server door | Values sent |
|---|---|---|
| `visit_task_results` | `submit_task_result` | id, agency, membership, visit, visit task, outcome, reason, corrects, occurred_at |
| `visit_notes` | `submit_visit_note` | id, agency, membership, visit, body, corrects, occurred_at |
| `visit_events` | `submit_visit_event` | the 10 values of Task 17, plus the three extras (section 7) |

What each answer of the server means is decided in one place, `src/lib/powersync/upload-result.ts`: the same four outcomes, held reason codes and error messages for every door.

**Status words** (the same four as for check-ins): Waiting to upload / Uploaded, waiting for confirmation / Saved / Rejected.

**Rejected: the words.**

| Reason | Words |
|---|---|
| `author_not_active` | Your account was not active when this arrived. Your manager will decide. |
| `access_changed` | Your access changed while this was being sent. Your manager will decide. |
| `agency_contained` | Your agency's access is paused. This is kept safely. |
| `visit_not_assigned`, answer | This visit is not on your list. Your manager will decide. |
| `visit_not_assigned`, note | This visit is not on your list. Your manager will decide. Your words are kept on this phone; please tell your manager what you wrote. |
| `not_sent` (the server has no copy) | This answer (or note) could not be sent. It is still on this phone. Please tell your manager. |
| anything else, `invalid_record` included | Something in this record was not right. Your manager will decide. |

**Why the extra sentence for a note.** When the server does not know a note's visit at all, it holds the note **without its words** (`text_removed`, see visit-notes.md). That mark is inside the server's held copy, never in its answer, so the phone cannot tell it apart from "a colleague's visit". The extra sentence is true in both cases.

**Rejected copies** go in `held_task_results` and `held_visit_notes` (the note's copy keeps the words). When someone accepts a held record, the server's copy arrives through sync with the same id and the rejected copy is removed.

**A correction of a Rejected original** is still sent with `corrects`. The server then holds it too, and the manager decides both together (accept the original first). Leaving `corrects` out would give two separate notes after the original was accepted.

**A colleague's visit.** An answer or note accepted for a visit that is not the author's arrives without that visit or task: it is not shown and breaks nothing. Unsent answers and notes whose visit is not on the list appear under "Other records" on the list screen (as "Task answer" or "Note", the time, the word; never the label or words), because they can block sign-out.

**The list screen** shows Rejected (or else Waiting to upload) on a visit row when any of its check-ins, answers or notes is.

## 7. The three extras of a check-in or check-out

Sent with every check-in and check-out from this build on. For managers (Phase 2 flags); they never stop anything; older builds keep working.

| Value | What the phone sends |
|---|---|
| `p_device_id` | The install id (below) |
| `p_location_reason` | Empty when there is a location. Otherwise: permission refused `permission_denied`; location switched off for the phone `location_off`; the 20 seconds ran out and Android said it could not deliver positions at all `no_provider`; the 20 seconds ran out otherwise `timed_out`; the app was closed during the wait, a location error, or anything else `other` |
| `p_is_mock` | The position's "mocked" flag (Android: `Location.isMock`; iPhone: Apple's "simulated by software"). Empty when there is no position |

- "Check in now" at a check-out saves two events; both get the same three values.
- A mock-location app sets `is_mock` true: that is expected in testing, and is the proof.
- **The install id** is a random uuid made once with SQLite's `uuid()` and kept in secure storage (`kharis.install_id`). It is **not** a hardware or advertising id. Sign-out does not change it; a reinstall on Android makes a new one. **On an iPhone secure storage can survive an uninstall,** so a reinstall there may keep the same id (check at the iPhone test, week 15). If it cannot be read, it is sent empty.
- **How they travel:** as PowerSync upload metadata (the table option `trackMetadata` and the `_metadata` column at insert). The phone's `visit_events` table keeps exactly its 12 columns, and the extras are never shown. The connector unpacks them; anything odd is sent empty. If a phone test ever shows the metadata does not arrive, the fallback is three phone-only columns (a new decision).

## 8. The tables on the phone

**Synced** (the columns the streams send; ids and times arrive as text, `late_entry` as 0 or 1, an empty field is left out):

| Table | Columns |
|---|---|
| `visit_tasks` | id, agency_id, visit_id, label, area, sort_order, created_at, withdrawn_at |
| `visit_task_results` | id, agency_id, visit_id, visit_task_id, membership_id, outcome, reason, corrects, occurred_at, received_at, late_entry |
| `visit_notes` | id, agency_id, visit_id, membership_id, body, corrects, occurred_at, received_at, late_entry |

**On this phone only** (never uploaded or downloaded):

| Table | Columns | Why |
|---|---|---|
| `held_task_results` | id (the answer's), user_id, agency_id, membership_id, visit_id, visit_task_id, outcome, reason, corrects, occurred_at, state (held / not_sent), reason_code, updated_at | Rejected answers |
| `held_visit_notes` | id (the note's), user_id, agency_id, membership_id, visit_id, body, corrects, occurred_at, state, reason_code, updated_at | Rejected notes, with their words |
| `note_drafts` | id, user_id, visit_id, corrects, body, updated_at | A note being typed; one per user and visit |

## 9. The numbers and the files

In `src/lib/visits/constants.ts`: `NOTE_MAX_CHARS` 1,500 and `NOTE_MAX_BYTES` 3,000 (must match the server; never raise them here alone), `DRAFT_SAVE_DELAY_MS` 500.

| File | What it is |
|---|---|
| `src/lib/visits/note-rules.ts` | Counting, the counter, cutting at the limit, trimming, current notes |
| `src/lib/visits/task-rules.ts` | Areas and reasons in words, grouping, current answer, the two lines |
| `src/lib/visits/location-reason.ts` | The extras: how a search ended, the codes, packing and unpacking |
| `src/lib/visits/visit-rules.ts` | Also `asksToCheckInFirst` and its words |
| `src/lib/visits/event-words.ts` | Also `rejectedRecordWords` |
| `src/lib/visits/use-visit-records.ts` | Reading tasks, answers, notes and the draft; the list screen's words |
| `src/lib/install-id.ts` | The install id |
| `src/components/task-list.tsx` | The Tasks section |
| `src/components/notes-section.tsx` | The Notes section and draft saving |
| `src/lib/powersync/schema.ts`, `database.ts`, `connector.ts` | The tables; saving and counting; sending |
| `src/lib/visits/location.ts`, `record-event.ts` | The search reports how it ended; the extras are sent |
| `src/app/visit/[id].tsx`, `src/app/index.tsx`, `src/components/sync-panel.tsx` | The screens |
| `src/lib/sentry-scrub.ts`, `src/lib/sentry.ts` | Masks for words; reports for rejected answers and notes (ids only) |

Tests (`npm test`): `note-rules.test.ts`, `task-rules.test.ts`, `location-reason.test.ts`, and new groups in `visit-rules.test.ts`, `event-words.test.ts`, `upload-result.test.ts` and `sentry-scrub.test.ts`.

## 10. Privacy, and known gaps

- **Note words and task labels sit in the phone's database,** and a rejected note's words stay in `held_visit_notes` while the app has signed someone out. The encrypted phone database is planned in block 3c (data-protection adviser list).
- **The install id** links a carer's check-ins to one phone: on the adviser list with every use of location.
- **Sentry:** the app never puts words, labels or drafts in an error. As a second line, `sentry-scrub.ts` blanks the value after a quoted `body`, `note`, `label` or `draft`, after the door arguments `p_body`, `p_note`, `p_label`, and after `body=` and the like. Words on their own cannot be recognised by any pattern. The owner adds the same keys as a dashboard rule ([sentry.md](sentry.md)), because native crashes skip the phone's filter.
- **"Text removed" is invisible to the phone** (section 6).
- **An emoji made of joined pieces** (some family or skin-tone emoji) may lose its last pieces when it lands exactly at the limit. The note is still valid.
- **A deactivated carer's draft** stays hidden on the phone and is deleted when someone else signs in (section 4).
- **A note held without its words (must be fixed before real data; planner decision).** When the server does not know a note's visit, it keeps the note without its words, and the phone says "please tell your manager what you wrote". But Other records never shows the words, the visit screen is gone, and a sign-out the carer taps deletes the phone's copy, which may then be the only copy. Options: let Other records open a held note's words, or treat such a note like "not sent" so it blocks sign-out (a change to the Task 13b rule). Found by CodeRabbit, 23 Dec 2026.
- **One queue for check-ins, answers and notes.** If an author already has 500 held records, the next record that would be held waits at the front of the queue (the server says "too many records are waiting"), and everything behind it waits too, check-ins included, until a manager decides some held records. Nothing is lost. The same as Task 13b open item (f), now for check-ins too. Planner decision: a way to decide many held records at once (Phase 2), or a separate path for check-ins.
- **A draft on a visit that has moved out of the list** (more than 2 days back) cannot be opened from the app: Other records lists answers, notes and check-ins, not drafts. Sign-out still counts it and asks before deleting it, so nothing goes without the carer choosing it. Planner item: show visits that have a draft in Other records. Found by CodeRabbit, 24 Dec 2026.
- **Delete and Save remove only the box's own draft.** Each draft save writes a new row id, and a box deletes only the row it wrote or restored, so a newer draft from the same visit opened again is never removed (CodeRabbit, 24 Dec 2026).
- **A not-sent answer or note on a visit that has left the phone** cannot be shown or released in the app: Other records shows its kind, time and status, not the words, and it blocks sign-out. Same as Task 13b open item (a); planner decision before real data (a manager path, or Other records showing the words).
- **Installing an older build** while answers or notes wait to upload loses them: an older build does not know these tables and drops them from the queue. Sign out first (the same rule as Task 17 and Task 13b).
- **The search ending `no_provider`** is not proven. The Huawei (no Google services, V37) proved the fallback to Android's own location, but a phone that has Android's own location never reaches `no_provider`.
- **Every phone test needs the hosted push** of migrations 30 to 38, the grants and the deployed streams. Before that, the server has no answer or note door: an answer then waits in the queue and **holds up everything behind it, check-ins included** (it is never lost). Do not put this build on a phone used for anything else before the push.
- Carried over: the phone cannot learn a manager's decision on a held record (Phase 1 screens); nothing alerts a carer when tasks change (phone them for anything urgent); a note does not block cancelling a visit while an answer does (Phase 2).

## 11. The phone checklist

Continues the numbering of [visit-screens.md](visit-screens.md), section 11. Plan about 3 hours (measured on 23 Dec 2026, with screen recordings).

### Rules for the test

- **First:** the owner has pushed migrations 30 to 38 to hosted, granted select on `visit_tasks`, `visit_task_results` and `visit_notes` to `powersync_role`, deployed `backend/powersync/sync-rules.yaml`, and the stream proofs in care-tasks.md and visit-notes.md passed. Until then, nothing here can run.
- **Phone and login:** the S9, as `carer.b@test.local` (Agency B). Carer A and the Huawei only after the owner's go (V37, V38).
- **Always use the mock location app** at 51.500000, -0.120000, accuracy 10 m. Fake GPS ignores changes while running: Stop, change, Play.
- **Keep the S9 on the cable with Metro running,** also in airplane mode. Red error boxes in airplane mode are normal in a development build: tap Dismiss.
- **Fake words only** in notes and labels. No names, phone numbers, key-safe codes, medicines or diagnoses.
- If something is not as described: stop, write down what you see, take a picture, go on with the next check.

### Part 1: get ready

**1. Sign out on the phone** (wait for "Nothing waiting to upload").

**2. Agency B is empty.** If not, use "Start again from zero" at the end.

**3. Metro,** from `C:\dev\kharis-care\mobile`:

```powershell
npx expo start --dev-client --localhost --max-workers 2 --clear
```

Install the new development build first if the app was built before this task (`npx expo run:android` from the same folder).

**4. Add the client, the usual tasks and the visits.** SQL editor of `kharis-care-dev`, **once**, between 02:00 and 20:00:

```sql
begin;
select
  set_config('test.carer', (select m.id::text from public.memberships m
    join auth.users u on u.id = m.user_id where u.email = 'carer.b@test.local'), true),
  set_config('test.owner', (select m.id::text from public.memberships m
    join auth.users u on u.id = m.user_id where u.email = 'owner.b@test.local'), true),
  set_config('request.jwt.claims', json_build_object(
    'sub', (select id from auth.users where email = 'owner.b@test.local'),
    'role', 'authenticated')::text, true);
set local role authenticated;

select set_config('test.client', public.add_client('Test Client B3', 'Bea', '1940-02-28',
  '3 Fake Street', null, 'Faketown', 'ZZ3 3ZZ', 51.500000, -0.120000,
  current_setting('test.owner')::uuid)::text, true);

-- Six usual tasks in four areas. The two in "Eating and drinking" test the order.
select public.add_client_task(current_setting('test.client')::uuid, label, area, sort_order)
  from (values
    ('Check the room is safe',    'safe_environment',            1),
    ('Offer a drink',             'eating_drinking',             2),
    ('Make breakfast',            'eating_drinking',             1),
    ('Help with a shower',        'personal_cleansing_dressing', 1),
    ('Help to dress',             'personal_cleansing_dressing', 2),
    ('Help to walk to the chair', 'mobilising',                  1)
  ) as t(label, area, sort_order);

with plan (n, checks, starts_in, ends_in) as (values
  (1, 'V20 to V28 (tasks)',        interval '-5 min', interval '3 hours'),
  (2, 'V22, V26, V27, V29 to V31', interval '-5 min', interval '3 hours'),
  (3, 'V32 (airplane mode)',       interval '0 min',  interval '3 hours'),
  (4, 'V33 (rejected)',            interval '5 min',  interval '3 hours'),
  (5, 'V35a (mock, permission)',   interval '10 min', interval '3 hours'),
  (6, 'V35b (location off)',       interval '15 min', interval '3 hours'),
  (7, 'V28 (tomorrow: no question)', interval '1 day', interval '1 day 1 hour')
)
select checks,
       to_char((date_trunc('minute', now()) + starts_in) at time zone 'Africa/Harare',
               'Dy HH24:MI') as starts,
       public.add_visit(current_setting('test.client')::uuid, current_setting('test.carer')::uuid,
                        date_trunc('minute', now()) + starts_in,
                        date_trunc('minute', now()) + ends_in) as visit_id
  from plan
 order by n;
commit;
```

It prints 7 lines. **Keep them**: V24, V25, V32, V33 and V35 need the `visit_id`. Each visit gets the six tasks. On the phone the first two visits start at the same time: open each and check the tasks, or match them by the order they print in.

**5. Start the mock location app** and check the dot in Google Maps (central London).

**6. Sign in** as `carer.b@test.local` and wait for the visits.

### Part 2: tasks

**V20. Tasks listed and grouped.** Open the visit marked V20.
*Expect:* a **Tasks** heading, then four groups in this order: Safe environment (Check the room is safe), Eating and drinking (**Make breakfast, then Offer a drink**), Personal cleansing and dressing (Help with a shower, then Help to dress), Mobilising (Help to walk to the chair). Each task has **Done** and **Not done**. Below: **Your notes**, then **Client**.

**V21. Done, and V28. The question after the first answer.** Do not check in. Tap **Done** on "Check the room is safe".
*Expect:* at once "Done", "Waiting to upload", then within seconds "Saved". **V28:** "You have not checked in. Check in now?" with **Not now** and **Check in now**. Tap **Not now**. Tap **Done** on "Make breakfast": no question this time.

**V23. Change (a correction).** On a task answered Done, tap **Change**, then **Not done**, **Client said no**.
*Expect:* "Not done: Client said no", Waiting, then Saved; the old answer is not shown. Tap **Change**, **Not done**, **Client said no** again: nothing new is saved (no Waiting appears).

Now tap **Check in** on this visit (it is needed for V25). Leave "Help to walk to the chair" unanswered.

**V24. A task withdrawn while the visit is open.** Keep the visit open on the phone, online. In the SQL editor, put in the `visit_id` marked V20:

```sql
begin;
select
  set_config('test.task', (select t.id::text from public.visit_tasks t
    where t.visit_id = '<visit_id marked V20>' and t.label = 'Help to walk to the chair'), true),
  set_config('request.jwt.claims', json_build_object(
    'sub', (select id from auth.users where email = 'owner.b@test.local'),
    'role', 'authenticated')::text, true);
set local role authenticated;
select public.withdraw_visit_task(current_setting('test.task')::uuid);
commit;
```

*Expect:* within seconds, without touching the phone, the task turns grey with "No longer needed" and shows only **Record it anyway**. Tap it: Done / Not done / Go back. Tap **Go back**.

**V25. A task added after the check-in.** Same visit, still open:

```sql
begin;
select set_config('request.jwt.claims', json_build_object(
  'sub', (select id from auth.users where email = 'owner.b@test.local'),
  'role', 'authenticated')::text, true);
set local role authenticated;
select public.add_visit_task('<visit_id marked V20>', 'Help into bed', 'sleeping', 1);
commit;
```

*Expect:* a new group **Sleeping** with "Help into bed" appears at the bottom of the tasks, with Done and Not done. Nothing else moves or is lost.

**V28 (other day).** Open the visit marked "V28 (tomorrow)". Tap **Done** on any task.
*Expect:* no question about checking in.

**V22. Not done, with each reason.** Open the visit marked "V22, V26, V27, V29 to V31". Tap **Not done** on the first task.
*Expect:* six buttons with the words of section 2, and **Go back**. Tap **Go back**: Done and Not done are back. Then answer all six tasks Not done, each with a **different** reason (after the first one, "Check in now?" appears: tap **Not now**). Each shows "Not done: <the reason>", then Saved.

**V26. "Client was not there".** *Expect,* under the task answered **Client was not there:** the yellow line "If the client did not answer the door, call the office now." Nothing is blocked.

**V27. "Another reason".** *Expect,* under the task answered **Another reason:** the yellow line "Add a note about this?" with **Add a note**. Tap it: the note box opens under Your notes, and stays visible above the keyboard. Tap **Cancel**.

### Part 3: notes

**V29. A draft survives a force-stop.** Same visit as V22. Tap **Add a note**, type "Fake note, draft test". Wait one second. Force-stop the app (phone Settings, Apps, Kharis Care, Force stop) and open it again. Open the same visit.
*Expect:* the box is open with "Fake note, draft test". Tap **Save note**. *Expect:* the note in the list with Waiting, then Saved; the box is closed. Force-stop and reopen again: no box, the note is there.

**V30. Both size limits.**
1. Characters: paste a text of more than 1,500 plain letters (for example the word "fake " typed once, then copied and pasted many times). *Expect:* it stops at 1,500; the counter says "The note is full." Save it. *Expect:* Saved, not Rejected.
2. Bytes: paste the euro sign `€` many times (3 bytes each). *Expect:* it stops at 1,000 characters, when the 3,000 bytes are full; "The note is full." Save it. *Expect:* Saved. (Line breaks and quote marks count 2 bytes each as sent, so a block of Enter and `"` fills both limits at once, at 1,500 characters and 3,000 bytes: valid, but it does not show the byte limit on its own.) To see the sizes the server stored:

```sql
select left(n.body, 20) as starts, char_length(n.body) as characters,
       octet_length(to_jsonb(n.body)::text) - 2 as bytes_as_sent
  from public.visit_notes n where n.visit_id = '<visit_id marked V22>'
 order by n.received_at;
```
3. Blank: open a new note and type only spaces and Enter. *Expect:* **Save note** stays dimmed.

**V31. Correct a note.** On the note from V29, tap **Correct this note**.
*Expect:* the box opens with the old words; **Save correction** is dimmed until something changes. Change a word and save. *Expect:* one note in the list for it, with the "Correction" label, Waiting, then Saved; the old one is gone from the list.

### Part 4: airplane mode, rejections, sign-out

**V32. Both doors in airplane mode.** Open the visit marked V32. Airplane mode **on**. Tap **Check in**. Answer three tasks (one Done, one Not done with a reason, then **Change** one of them). Write two notes, then **correct the first one** (a correction made offline, sent after its original, is the point of this check). Force-stop and reopen once (everything still shows Waiting; the status box counts the waiting records). Airplane mode **off**.
*Expect:* within about a minute every check-in, answer and note says Saved. Then check the server, in the SQL editor:

```sql
select 'event' as kind, e.id, null::uuid as corrects, e.kind as what, e.occurred_at, e.received_at
  from public.visit_events e where e.visit_id = '<visit_id marked V32>'
union all
select 'answer', r.id, r.corrects, r.outcome || coalesce(' ' || r.reason, ''), r.occurred_at, r.received_at
  from public.visit_task_results r where r.visit_id = '<visit_id marked V32>'
union all
select 'note', n.id, n.corrects, left(n.body, 30), n.occurred_at, n.received_at
  from public.visit_notes n where n.visit_id = '<visit_id marked V32>'
 order by received_at;
```

*Expect:* the check-in usually first (an answer made during its location search may arrive before it, section 6), 4 answers and 3 notes, no row twice; `received_at` follows the order they were made; each correction's `corrects` is the id of a row above it. Nothing new in held records.

**V33. A rejected answer and a rejected note.** Follow the steps in this order; do not force-stop the app until step 6.

1. Open the visit marked V33. Airplane mode **on**.
2. Answer one task Done (if "Check in now?" appears, tap **Not now**) and write one note ("Fake note, rejected test"). **Wait until** both show Waiting to upload.
3. In the SQL editor, deactivate Carer B **as Owner B** (no privileged path; see sync-tests.md, T4b). The member's id is looked up **before** the role switch: a signed-in role cannot read `auth.users`, and must never be granted it. **Wait until** it shows a result row.

```sql
begin;
select set_config('test.carer_mid', (select m.id::text from public.memberships m join auth.users u on u.id = m.user_id where u.email = 'carer.b@test.local'), true);
select set_config('request.jwt.claims', json_build_object('sub', (select id from auth.users where email = 'owner.b@test.local'), 'role', 'authenticated')::text, true);
set local role authenticated;
select public.deactivate_member(current_setting('test.carer_mid')::uuid);
commit;
```

4. Airplane mode **off**. Stay on the visit screen. **Do not reactivate yet.**
*Expect:* within a minute the answer and the note show **Rejected**, with "Your account was not active when this arrived. Your manager will decide." The visit leaves the phone ("This visit is no longer on this phone"); My visits shows "No visits in the next 7 days" and the two records under **Other records**; the status box says "2 records rejected. Not lost: the reason is shown with each one." The running app does **not** sign out (it is not told; see the findings below).
5. **Only now** reactivate Carer B:

```sql
begin;
select set_config('test.carer_mid', (select m.id::text from public.memberships m join auth.users u on u.id = m.user_id where u.email = 'carer.b@test.local'), true);
select set_config('request.jwt.claims', json_build_object('sub', (select id from auth.users where email = 'owner.b@test.local'), 'role', 'authenticated')::text, true);
set local role authenticated;
select public.reactivate_member(current_setting('test.carer_mid')::uuid);
commit;
```

6. Force-stop and reopen the app; sign in if asked.
*Expect:* the visits are back; the two stay Rejected on the visit and in the status box (the server holds them; nobody has decided).

If Carer B is reactivated before the phone comes online, the server stores both records normally (they were never refused): run the check again.

**V34. Sign-out blocked or asked.**
1. Open any visit, tap **Add a note**, type "Fake draft", go back to the list, tap **Sign out**. *Expect:* "You have a note you have not saved. Delete it and sign out?" Tap **Go back**: still signed in; the draft is still in the visit's box.
2. Airplane mode **on**, answer one task, go back, tap **Sign out**. *Expect:* the button is dimmed with "You can sign out once everything has uploaded." Airplane mode **off**, wait for Saved.
3. Tap **Sign out**, then **Delete and sign out**. *Expect:* signed out. Sign in again: the draft is gone, the saved records are back. The phone's copies of rejected records (V33) are cleared by a sign-out the carer taps (Task 13b rule); the server keeps them for a manager.

### Part 5: the extras

**V35. `is_mock`, `location_reason` and the install id.**
1. Visit V35a: **Check in** with the mock location app running. Then phone Settings, Apps, Kharis Care, Permissions, Location: **Don't allow**. **Check out**. Allow the location again.
2. Visit V35b: switch Location **off** in the quick-settings panel. **Check in**. Switch it on again.

Then in the SQL editor:

```sql
select e.visit_id, e.kind, e.location_unavailable, x.device_id, x.location_reason, x.is_mock
  from public.visit_events e
  left join public.visit_event_extras x on x.agency_id = e.agency_id and x.event_id = e.id
 where e.visit_id in ('<visit_id marked V35a>', '<visit_id marked V35b>')
 order by e.occurred_at;
```

*Expect:* V35a check-in: `location_unavailable` false, `location_reason` empty, `is_mock` **true**. V35a check-out: `location_unavailable` true, `location_reason` **permission_denied**, `is_mock` empty. V35b check-in: `location_reason` **location_off**. The same `device_id` on all three (and on every event from this phone since the new build).

**V36. The production-bundle check** ([packages.md](packages.md), section 4), with Metro stopped. The developer-only texts must give 0 files, except "Correct this note", which is now a carer button and must be found; the carer's new texts must be found ("No longer needed", "characters left", "You have not checked in", "Correct this note").

### Part 6: waiting for the owner's go

**V37. The Huawei** (after Task 14 is done and the owner says go): install the release build made from this task, sign in as Carer A, check in once on a fake visit with Location on and Google services absent. *Expect:* the check-in Saved; `location_reason` empty with a position, or `no_provider` / `timed_out` without one; never blocked. Also proves V17 of Task 17.

**V38. A short run as Carer A** (after the owner's go): V20, V21 and V29 on a fake Agency A visit. Also proves V18 of Task 17.

### Results

Run on 23 Dec 2026 on the S9 (SM-G960U1, Android 10, development build) as Carer B, Fake GPS at 51.5, -0.12; each check screen-recorded. Fake data: Test Client B3, six tasks, seven visits. V37 and V38 were run late on 23 Dec 2026 on the Huawei as Carer A, after the review fixes (Test Client A3, three tasks, two visits).

| Check | What | Result |
|---|---|---|
| V20 | Tasks listed and grouped | PASS: four groups in order; Make breakfast before Offer a drink; Help with a shower before Help to dress; Your notes, then Client |
| V21 | Done | PASS: Done, Waiting, Saved in about 15 s |
| V22 | Not done, each reason | PASS: six reasons and Go back; all six tasks answered with a different reason, each Saved |
| V23 | Change (a correction) | PASS: "Not done: Client said no", Saved; the same answer again saved nothing new |
| V24 | A task withdrawn while the visit is open | PASS: grey "No longer needed" with only Record it anyway, without touching the phone; Go back works |
| V25 | A task added after the check-in | PASS: group Sleeping with "Help into bed" at the bottom; nothing else moved |
| V26 | "Client was not there" line | PASS: the yellow "call the office now" line |
| V27 | "Another reason" offers a note | PASS: Add a note opens the box, visible above the keyboard; Cancel with text asks "Delete this unsaved note?" |
| V28 | The question after the first answer; not on another day | PASS: asked after the first answer only; Not now; no question on tomorrow's visit |
| V29 | A draft survives a force-stop | PASS: draft back after a force-stop; Saved; no box after a second force-stop ("Check in now?" asked again after the restart, by design) |
| V30 | Both size limits | PASS: server stored 1,499 characters (trailing space trimmed), 1,500 characters / 3,000 bytes (quote marks and Enter), 1,000 characters / 3,000 bytes (€); all Saved; blank note keeps Save dimmed |
| V31 | Correct a note | PASS: old words in the box, Save correction dimmed until a change; Correction label, Saved; the old note gone from the list |
| V32 | Both doors in airplane mode | PASS: 6 records survived a force-stop offline and were Saved within a minute; a top-up run added an answer, a note and its correction offline. Server: check-in first, 4 answers, 4 notes, no row twice, in the order made; the note correction arrived 2 s after its original |
| V33 | A rejected answer and a rejected note | PASS on the second run: both Rejected with the right words, "2 records rejected"; still Rejected after reactivation and a restart (first run: Carer B was reactivated before the phone came online, so both were stored normally) |
| V34 | Sign-out with a draft and with records waiting | PASS: "You have 2 notes you have not saved" (a second draft was open on another visit); Go back keeps the draft; Sign out dimmed while an answer waited; Delete and sign out, then sign in: draft gone, records back |
| V35 | `is_mock`, `location_reason`, install id | PASS: V35a check-in position and is_mock true; V35a check-out permission_denied; V35b check-in location_off; one device_id on all three |
| V36 | Production-bundle check | PASS: 24 developer-only texts 0 files; 7 carer texts found, "Correct this note" included |
| V37 | The Huawei | PASS: HUAWEI nova 9 (NAM-LX9), Android 12, security patch 5 Dec 2021, Google services checked absent; release build of this branch with R8 on; Carer A; Fake GPS pinned at 0, 0. Check-in made offline; Android's fused provider gave the mock position (checked with `dumpsys location` before going online). Server: position 0, 0, accuracy 10, `location_reason` empty, `is_mock` true, a new device id. `no_provider` is not proven (it needs a phone with no location provider at all) |
| V38 | Carer A | PASS: same phone and build, Carer A, Test Client A3: V20 groups and order, V21 Done and Saved, V29 draft back after a force-stop, then Saved. Server: 1 answer and 1 note |

### Findings from the run

None of these is a failure; they go to the Phase 1 screens list unless the planner decides otherwise.

- "No tasks for this visit." flashes for about a second when a visit opens (like the known "No notes yet." flash).
- A long note is shown in full in the box and in the list, so the screen gets very long.
- The note box does not take focus by itself (by design; one more tap).
- A **Rejected** answer still offers **Change**. A change would point at an answer the server never filed, so it would be held as invalid_record (nothing lost, a second rejection). Suggestion: offer "Answer again" instead.
- A running app is not told that the carer was deactivated: the visits leave the phone and the records show Rejected, but there is no sign-out until the next start (Task 13b open item d).
- A sign-out the carer taps clears the phone's copies of rejected records; the server keeps them (Task 13b rule). A carer then no longer sees them.
- The first release build with **R8** on (Android's code shrinker) worked on the Huawei: sign-in, sync, check-in, answer, note and draft. One good sign only; the R8 test itself (sync-tests.md fixes list 15) stays open.
- **Mock location without Google:** Fake GPS warns that it needs Google services, yet it does mock Android's GPS and network providers; it cannot set a position there, so it stays at 0, 0. Huawei's own maps ignore the mock and show the real place. Lesson: on a phone without Google, check `adb shell dumpsys location` for `mock` on the fused provider before letting anything upload.

### Start again from zero

Use the block in [visit-screens.md](visit-screens.md), section 11, "Start again from zero". Since Tasks 18 and 18b, `erase_client` also removes the client's tasks, answers, notes and event extras (see care-tasks.md and visit-notes.md); held rows stay, emptied.
