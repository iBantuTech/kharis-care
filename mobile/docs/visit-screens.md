# The visit screens: the carer's day on the phone (Task 17)

Status: built in December 2026. The phone checklist is in section 11, with its results.

The server side is in [backend/docs/visits.md](../../backend/docs/visits.md). What happens to a record the server refuses is in [held-notes.md](held-notes.md); check-ins and check-outs follow the same rules.

**Since Task 18c** the visit screen also has the visit's **Tasks** and the carer's **notes** ("Your notes"), and every check-in and check-out sends three extra facts. Those are described in [tasks-and-notes.md](tasks-and-notes.md); this document keeps the check-in side.

Fake data only, in tests and in this document.

## 1. The rules

- **Never block care.** Every question has a way to go on. A missing location never stops a check-in.
- **A visit's state is never stored.** The phone works it out each time from the visit's check-ins and check-outs.
- **Everything works in airplane mode.** The screens read only the phone's own database.
- **Location only while the app is open on the screen.** Never in the background.
- **The phone never guesses a time.** A check-out time is always the moment of the tap.

## 2. The list: "My visits"

It shows the visits from 2 days back to 7 days ahead, in this order:

1. **Checked in now**: any visit with a check-in and no check-out.
2. **Today's visits.** A visit that runs over midnight counts as today on both days.
3. **Upcoming visits (n)**: folded away behind "Show upcoming visits", so nobody opens the wrong day by mistake (the owner's idea, 19 Dec 2026).
4. **The last 2 days**, shown plainly, so a missing or rejected check-in is not hidden.
5. **Other records**: check-ins and check-outs, and since Task 18c task answers and notes, that are not filed yet and whose visit is not in the list ("Records for visits that are not in this list."). Without this, a carer could be unable to sign out and not see why. An answer or note shows only "Task answer" or "Note", its time and its word, never the label or words.

| State word | When |
|---|---|
| Not started yet | Nothing recorded, and the planned end has not passed |
| Checked in | A check-in, no check-out |
| Finished | A check-out |
| No check-in recorded | Nothing recorded, and the planned end has passed. Never "missed" or "late": the phone cannot know that |
| Cancelled | The office cancelled it. The row has a grey background; its text stays at full strength, so it is still easy to read |

A waiting or rejected check-in counts too, so a carer is not asked to check in twice.

Beside the state word a row shows **Rejected**, or else **Waiting to upload**, when any of the visit's check-ins, answers or notes is (answers and notes since Task 18c).

Other texts: "Loading your visits" until the first sync has finished, "No visits today", "No visits in the next 7 days", "Client details not on this phone yet".

## 3. The visit screen

It shows, in this order: the day and times, the state, what was recorded, the buttons, **Tasks** and **Your notes** (since Task 18c, see [tasks-and-notes.md](tasks-and-notes.md)), the client's details under the heading **Client**, **Open in Maps** and the sync status. The screen moves up with the keyboard, as the sign-in screen does, so the note box is never hidden.

| The carer does | What happens |
|---|---|
| Taps **Check in** | Saved at once: "Checked in 09:02" |
| Taps **Check in** on a visit for another day | "This visit is planned for Tue 22 Dec. Check in anyway?" |
| Taps **Check in** on a cancelled visit | "This visit was cancelled. Check in anyway?" |
| Taps **Check out** after checking in | Saved at once |
| Taps **Check out** without checking in | "You have not checked in. Check in now?" with "Check in now" (records both in one step, with the time now: both are saved or neither), "Check out without checking in" and "Go back" |
| Taps **Check out again** on a visit that has a check-out | "This visit already has a check-out. Send another one? Your manager will decide." with "Send another" and "Go back" |
| Does nothing after the start has passed | A quiet line: "Not checked in. Check in now?" |

After a check-out, only **Check out again** is left (the owner's finding, 20 Dec 2026). It is for a check-out tapped by mistake, or made too early on another phone: without it the real time could not be recorded. The first check-out that reaches the server counts. The other one is kept with its own time, shown as Rejected, and a manager decides. The button is hidden while the last check-out is still finding its location.

On a cancelled visit, Check out appears only after a check-in.

A check-in made by mistake cannot be undone, and its visit can no longer be cancelled. That is why the wrong-day question exists.

**Each check-in and check-out has its own status**, with the same words as notes: Waiting to upload; Uploaded, waiting for confirmation; Saved; Rejected. Under "Rejected" is the reason:

| Reason code | Text |
|---|---|
| `author_not_active` | Your account was not active when this arrived. Your manager will decide. |
| `access_changed` | Your access changed while this was being sent. Your manager will decide. |
| `agency_contained` | Your agency's access is paused. This is kept safely. |
| `visit_not_assigned` | This visit is not on your list. Your manager will decide. |
| `already_recorded` | This visit already has a check-in (or check-out). Your manager will decide. |
| `invalid_record`, or one the app does not know | Something in this record was not right. Your manager will decide. |
| `not_sent` (the phone's own) | This check-in (or check-out) could not be sent. It is still on this phone. Please tell your manager. |

## 4. From a tap to a saved check-in

1. **The tap** is saved at once in `pending_events`, with its final id and the time of the tap.
2. **The phone looks for its location** for up to 20 seconds and keeps the most exact one. It stops early at 20 metres or better. The screen shows "Finding your location…" and the carer can go on.
3. **The row becomes one event** in `visit_events`, in a single step: either both changes happen or neither. From then on it is in the upload queue.
4. **If the app is closed during the wait**, the next start finishes the event as "location unavailable".
5. **If step 3 fails** (a phone database error), it is tried again up to 3 times, 2 seconds apart. If all fail, the tap is still safe and the next start finishes it.

"Check in now" saves its two taps in one step and finishes them in one step, so both have the same time and the same location. If a check-in arrived a moment before (the combined save is then refused), the check-out is saved on its own.

**The three extras (Task 18c).** In step 3 the event also gets its extras as PowerSync upload metadata: the install id, why there is no location, and whether the location was faked. An event finished at the next start (step 4) gets the reason `other`. They are never a column on the phone and never shown; see [tasks-and-notes.md](tasks-and-notes.md), section 7.

There is always exactly one event, with the same id, however often it is sent. No usable location in time gives "location unavailable". A location without an accuracy is not used (iPhones mark a bad one with a negative accuracy). Neither is a remembered one from more than 10 seconds before the tap.

## 5. "Check out now?"

Each time the app is opened, it looks for a visit that is checked in, not checked out, and more than 30 minutes past its planned end. Only then does it look where the phone is, once.

- Surely more than 500 m from the client, even if the location is wrong by its whole accuracy: it asks "Check out now?", with "Check out now" and "Not now".
- Near the client, no location, or a client without a position: it says nothing.

After "Not now", it can ask again when the app is next opened, but not within 5 minutes.

## 6. "Last seen near"

While a carer is checked in and has the visit open, the phone looks at most every 5 minutes whether it is within 500 m of the client. A check-in and the "Check out now?" look count too. It keeps **the time only, never the place**, in `last_seen_near`.

It is **not uploaded**. It is kept for Phase 2, when a manager and a carer may need to agree on a check-out time. It is cleared at every sign-out, and when the visit leaves the list. A look that ends after a sign-out writes nothing unless the same person is signed in again.

## 7. The numbers

All in `src/lib/visits/constants.ts`.

| Number | Value |
|---|---|
| Days shown back / ahead | 2 / 7 |
| Longest wait for a location | 20 seconds |
| Good enough to stop looking | 20 metres |
| Oldest location used, before the tap | 10 seconds |
| "Check out now?" after the planned end | 30 minutes |
| Near the client | 500 metres (the owner's choice, 19 Dec 2026; it was 200) |
| Location check at most every | 5 minutes |

## 8. The files

In `mobile/src/`. The rules that need no phone are in their own files, and each has a test in `mobile/tests/` (`npm test`).

| File | What it does |
|---|---|
| `app/index.tsx` | The list |
| `app/visit/[id].tsx` | One visit |
| `app/dev-notes.tsx`, `components/notes-screen.tsx` | The old notes screen, development builds only |
| `components/check-out-prompt.tsx` | "Check out now?", on every screen |
| `components/location-line.tsx` | The line shown when the location cannot be used |
| `components/sync-panel.tsx` | Sync status and Sign out |
| `components/event-line.tsx`, `components/ui.tsx` | Shared pieces, colours and sizes |
| `lib/visits/constants.ts`, `visit-rules.ts`, `event-words.ts`, `format.ts`, `maps.ts` | The numbers, the rules and the words |
| `lib/visits/use-visits.ts` | Reads everything the screens show |
| `lib/visits/record-event.ts` | What happens at a tap |
| `lib/visits/location.ts` | The only file that uses the location package |

The files of Task 18c (tasks, notes, drafts, the extras) are listed in [tasks-and-notes.md](tasks-and-notes.md), section 9.

### The tables on the phone

| Table | Synced? | What it holds |
|---|---|---|
| `visits` (7 columns) | Yes, read only | The plan, cancelled visits included |
| `visit_events` (12 columns) | Yes, both ways | The carer's own check-ins and check-outs. Since Task 18c the table carries upload metadata (the three extras); still 12 columns |
| `carer_client_details` (11 columns) | Yes, read only | The clients of those visits |
| `pending_events` | This phone only | Taps whose location is still being looked for |
| `held_events` | This phone only | Copies of rejected ones, with the reason |
| `last_seen_near` | This phone only | When the phone was near a client |

The tables of Task 18c (`visit_tasks`, `visit_task_results`, `visit_notes`, `held_task_results`, `held_visit_notes`, `note_drafts`) are in [tasks-and-notes.md](tasks-and-notes.md), section 8.

**Signing out** is blocked while anything exists only on this phone: in the queue, still looking for a location, or rejected and not sent.

## 9. The location package

`expo-location` ~58.0.24, through its newer half, `expo-location/next`, which is a **beta**.

**Google services.** The older half always uses Google's location service on Android, so it would fail on a phone without it. The newer half tries Google first and falls back to Android's own location. This was read in the package's source. On a phone it is proven only when the checklist items V14 and V17 pass (V17 passed on 23 Dec 2026 on the Huawei).

**How a search ended (Task 18c).** The search also reports why it found nothing (permission refused, location off, timed out, no provider, an error), and keeps the position's "mocked" flag, for the extras. The package's error callback is used now, but only remembered: it never stops the search, because a position may still arrive in time.

**Permissions.** Only the two "while using the app" permissions. `app.json` blocks the background one, and the S9 build was checked: it is not there.

**What the carer sees when the location cannot be used.** Each message ends with "Check-ins still work, but without your location."

| Cause | Message | Button |
|---|---|---|
| Permission not given yet | This app is not allowed to use your location yet. | Allow location |
| Permission refused | This app is not allowed to use your location. | Open settings |
| Location off for the whole phone | Location is switched off on this phone. | Turn on |

The phone's own permission question appears by itself at most once each time the app is started, when a visit is opened. Only that question: the settings, and the question to switch location on, open only when the carer taps the button.

**The iPhone permission text** names every use: at a check-in or check-out, while a visit is open, and when the app is opened while still checked in to a visit that has ended (for "Check out now?").

The line looks again when the app is opened, and on Android also when the panel at the top of the phone closes. Location can be switched off there without leaving the app.

## 10. Privacy, and known gaps

- **Sentry gets ids only.** Never a position, name, address or date of birth. See [sentry.md](sentry.md).
- **Open in Maps** hands the client's position, or else the address, to the phone's maps app. Never the name. On the data-protection adviser list, together with every use of location.

**Before real data or pay:**

- **The phone's clock is trusted for the time of a tap.** Someone could change it. The server also keeps the arrival time, which shows this only when the phone was online. Needs its own task.
- **Times are in the phone's time zone**, because the phone does not know the agency's. A phone in Harare shows a 09:00 UK winter visit as 11:00.
- **"Check in now" at check-out gives a visit of about 0 minutes.** A manager must be able to correct it.
- **The server is not told why there is no location** (refused, switched off or not found), and not whether a mock location app was used.
- **The server-side window is not built.** The phone receives every visit and only hides the older ones.

**Smaller:**

- A manager can see a second check-out but cannot make it the official one: the server allows one per visit and refuses to accept another. It needs a backend change.
- The server does not know which phone sent an event. When one carer uses two phones, the first check-in and the first check-out count, even if they come from different phones.
- A manager gets no alert yet about a visit without a check-in.
- A dismissed check-in stays "Rejected" on the phone.
- When a colleague's check-in is accepted for a visit, the assigned carer's phone does not receive it and still says "No check-in recorded".
- A phone clock more than 10 seconds ahead can make good locations look too old, so the event says "location unavailable".
- **Going back to an app version from before Task 17** loses anything only on this phone: a check-in or check-out waiting to upload, a tap still finding its location, or a rejected one that was never sent. The older app skips them. Before installing an older build, sign out: the app refuses while any such record exists, so a finished sign-out proves nothing is left.
- **After the app signs a carer out** (for example when they were deactivated) while a record still waits, everything stays on the phone so that record is not lost: the visits and the clients' details too (addresses, dates of birth). Nobody else can sign in until it has uploaded. "Last seen near" times are cleared anyway. Clearing the rest while keeping the waiting record needs the encrypted phone database (block 3c) and goes on the data-protection adviser list.

## 11. The phone checklist

This section is complete: every instruction and every SQL block for the test is here, in the order you need it. Plan about one hour.

**It continues at V20 in [tasks-and-notes.md](tasks-and-notes.md), section 11** (Task 18c). V17 and V18 below were run as V37 and V38 there, and passed on 23 Dec 2026.

A first run on 19 Dec 2026 passed V1 to V6 and V15. The owner then reset the test data and ran the whole list again on 20 Dec, with a screen recording. The results table is for that run. What it did not prove is repeated in part 6.

### Rules for the test

- **Phone and login:** the S9 only, as `carer.b@test.local` (Agency B). Until the three-day offline test (Task 14) is finished on Tue 22 Dec 2026, never write anything as Carer A, and do not touch the Huawei.
- **Always use the mock location app.** A check-in sends the phone's position to the server, where it cannot be edited. Never send a real home or office.
- **Keep the S9 on the USB cable with Metro running,** also in airplane mode. The development app needs Metro to open again after a force-stop.
- **To change anything in Fake GPS: press Stop, make the change, press Play.** It ignores changes while it is running (found on 20 Dec). Then check the dot in Google Maps.
- Red error boxes while in airplane mode are normal in a development build. Tap Dismiss.
- If something is not as described: stop, write down what you see, take a picture, and go on with the next check.

### Part 1: get ready

**1. The phone is signed out.** If not: wait for "Nothing waiting to upload", then tap Sign out.

**2. Old test data is gone.** Already done on 20 Dec. To start again another time, use "Start again from zero" at the end of this section.

**3. Metro runs,** from `C:\dev\kharis-care\mobile`:

```powershell
npx expo start --dev-client --localhost --max-workers 2 --clear
```

**4. Add the visits.** In the SQL editor of `kharis-care-dev`, **once**, between 02:00 and 20:00:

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

select set_config('test.client', public.add_client('Test Client B2', 'Bee', '1940-01-31',
  '2 Fake Street', null, 'Faketown', 'ZZ2 2ZZ', 51.500000, -0.120000,
  current_setting('test.owner')::uuid)::text, true);

with plan (n, checks, starts_in, ends_in) as (values
  ( 1, 'V15 (already ended)',     interval '-90 min', interval '-45 min'),
  ( 2, 'V2, V3, V4',              interval '-5 min',  interval '3 hours'),
  ( 3, 'V5 (forgot to check in)', interval '5 min',   interval '3 hours'),
  ( 4, 'V7, V8',                  interval '10 min',  interval '3 hours'),
  ( 5, 'V9, V10',                 interval '15 min',  interval '3 hours'),
  ( 6, 'V11 (cancelled)',         interval '20 min',  interval '3 hours'),
  ( 7, 'V12 (second check-in)',   interval '25 min',  interval '3 hours'),
  ( 8, 'V13 (airplane mode)',     interval '30 min',  interval '3 hours'),
  ( 9, 'V14 (without Google)',    interval '35 min',  interval '3 hours'),
  (10, 'V6 (tomorrow)',           interval '1 day',   interval '1 day 1 hour')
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

It prints 10 lines. **Keep them.** `checks` says which visit belongs to which check, and `starts` is the time you will see on the phone. V11 and V12 need the `visit_id`.

**The first visit on the phone is the one for V15. Leave it alone until the end.** It must have ended already, so no other visit can take its place.

**5. Start the mock location app.** Phone Settings, Developer options, "Select mock location app". Set it to **51.500000, -0.120000** with an accuracy of **10 m**, and start it. Open Google Maps: the dot must be in **central London**. If not, stop here.

**6. Sign in** as `carer.b@test.local`.

### Part 2: the ordinary day

**V1. The list.**
Look at the first screen.
*Expect:* 9 visits under "Today's visits", all Test Client B2. "Upcoming visits (1)" with a button; tap it and tomorrow's visit appears. Nothing from earlier days.

**V2. Check in.**
Open the visit marked V2. Because it has already started, it says "Not checked in. Check in now?". Tap **Check in**.
*Expect:* "Checked in" with the time, then Saved within a few seconds.

**V3. Check out in airplane mode.**
Airplane mode on. On the same visit tap **Check out**. Wait about half a minute, then airplane mode off.
*Expect:* "Finished" and "Waiting to upload" at once. Back online it becomes Saved. The time stays the time of the tap.

**V4. Open in Maps.**
On the same visit tap **Open in Maps**.
*Expect:* Maps opens in central London.

**V5. Forgot to check in.**
Open the visit marked V5 and tap **Check out**.
*Expect:* "You have not checked in. Check in now?" Choose **Check in now**. Both a check-in and a check-out appear, and both become Saved.

**V6. The wrong day.**
Open tomorrow's visit and tap **Check in**.
*Expect:* "This visit is planned for … Check in anyway?" Choose **Go back**. Nothing is recorded.

### Part 3: the location

**V7. The 20-second search.**
In the mock app press Stop, set the accuracy to **50 m**, press Play. Open the visit marked V7, tap **Check in** and watch for 20 seconds.
*Expect:* "Checked in" with the time **at once**, and "Finding your location…" under it for about 20 seconds. Then Saved.

**V8. The app closes during the search.**
First open phone Settings, Apps, Kharis Care, and leave that page open. Go back to the visit. Tap **Check out**, then at once: the recent-apps button, Settings, **Force stop**, OK. All within 10 seconds. Open the app again and look at the visit.
*Expect:* exactly one check-out, with the time of the tap. It becomes Saved.
Afterwards press Stop, set the accuracy back to **10 m**, press Play.

**V9. Permission refused.**
Phone Settings, Apps, Kharis Care, Permissions, Location: **Deny**. Open the app and the visit marked V9. If the phone itself asks for the location, choose Deny. Then tap **Check in**.
*Expect:* "This app is not allowed to use your location", with a button. The check-in works at once and becomes Saved.
Afterwards **allow** the location again.

**V10. Location switched off.**
Switch Location off for the whole phone, in the panel you pull down from the top. Close the panel. On the same visit tap **Check out**.
*Expect:* "Location is switched off on this phone." with the button "Turn on". The check-out works at once and becomes Saved.
Afterwards switch Location on, start the mock app again, and check in Google Maps that the dot is in **London**.

### Part 4: things that go wrong

**V11. A cancelled visit.**
Keep the list open on the phone. In the SQL editor, put in the `visit_id` marked V11 and run:

```sql
begin;
select set_config('request.jwt.claims', json_build_object(
  'sub', (select id from auth.users where email = 'owner.b@test.local'),
  'role', 'authenticated')::text, true);
set local role authenticated;
select public.cancel_visit('<visit_id marked V11>', 'client_cancelled');
commit;
```

*Expect:* within a few seconds the visit turns grey with "Cancelled", without touching the phone. Open it: "This visit was cancelled". Tap **Check in**: "This visit was cancelled. Check in anyway?" Choose **Check in anyway**. The check-in becomes Saved.

**V12. A second check-in is rejected.**
Airplane mode **on**. In the SQL editor, put in the `visit_id` marked V12 and run this. It is a check-in from "another phone":

```sql
begin;
select set_config('request.jwt.claims', json_build_object(
  'sub', (select id from auth.users where email = 'carer.b@test.local'),
  'role', 'authenticated')::text, true);
set local role authenticated;
select public.submit_visit_event(gen_random_uuid(), m.agency_id, m.id, '<visit_id marked V12>',
         'check_in', now(), 51.500000, -0.120000, 12, false)
  from public.memberships m where m.user_id = (select auth.uid());
commit;
```

Then on the phone, still in airplane mode, open that visit and tap **Check in**. Airplane mode **off**.
*Expect:* two check-ins on the visit. One is Saved (from "the other phone"). The phone's own one is **Rejected**: "This visit already has a check-in. Your manager will decide." The status box says "1 record rejected".

**V13. A whole visit in airplane mode.**
Airplane mode **on**. Force-stop the app and open it again. Open the visit marked V13, read the client's details, tap **Check in**, then **Check out**. Go back to the list and look at **Sign out**.
*Expect:* the details can be read. Both show "Waiting to upload". Sign out is grey: "You can sign out once everything has uploaded."
Airplane mode **off**. *Expect:* both become Saved, once each.

**V14. Without Google.**
At the bottom of the list tap **Find location without Google**. Airplane mode **on** (so the phone cannot work out its real place from Wi-Fi). Open the visit marked V14 and tap **Check in**. Wait until "Finding your location…" is gone. Airplane mode **off**.
*Expect:* Saved. The server list in part 5 shows whether it has a position. Without one it is still not blocked, but we must look at why.
Afterwards tap **Use Google location again**.

### Part 5: "Check out now?", and the server

**V15. The reminder.** Do this one last, because it moves the mock location.

1. Open the visit marked V15 (it has already ended), tap **Check in** and wait for Saved.
2. In the mock app press Stop, move to **51.520000, -0.120000** (about 2 km away), press Play. Check in Google Maps that the dot moved. Do this **before** you return to Kharis Care, or the question can wait up to 5 minutes.
3. Open Kharis Care again.

*Expect:* within about 20 seconds, "Check out now?". Tap **Check out now**: the visit becomes Finished.

**What the server stored.** Both blocks only read.

```sql
select to_char(v.planned_start at time zone 'Africa/Harare', 'Dy HH24:MI') as visit,
       e.kind,
       to_char(e.occurred_at at time zone 'Africa/Harare', 'HH24:MI:SS') as tapped,
       to_char(e.received_at at time zone 'Africa/Harare', 'HH24:MI:SS') as arrived,
       e.latitude, e.longitude, e.accuracy_m, e.location_unavailable
  from public.visit_events e
  join public.visits v on v.id = e.visit_id
  join public.memberships m on m.id = e.membership_id
  join auth.users u on u.id = m.user_id
 where u.email = 'carer.b@test.local'
 order by v.planned_start, e.occurred_at;
```

*Expect 15 rows:*

| Visit marked | Rows | Look for |
|---|---|---|
| V15 | check-in, check-out | The check-out at 51.52 |
| V2 | check-in, check-out | The check-out arrived later than it was tapped |
| V5 | check-in, check-out | Almost the same time |
| V7 | check-in, check-out | The check-in with accuracy 50; the check-out `location_unavailable` true |
| V9 | check-in, check-out | Both `location_unavailable` true |
| V11 | check-in | |
| V12 | check-in | Only the one from "the other phone", accuracy 12 |
| V13 | check-in, check-out | Both arrived later than they were tapped |
| V14 | check-in | A position |

```sql
select h.reason_code, h.status, h.payload->>'kind' as kind,
       to_char(h.received_at at time zone 'Africa/Harare', 'Dy DD Mon HH24:MI') as arrived
  from public.held_records h
  join public.memberships m on m.id = h.membership_id
  join auth.users u on u.id = m.user_id
 where u.email = 'carer.b@test.local' and h.target_table = 'visit_events'
 order by h.received_at;
```

*Expect:* one new row, `already_recorded`, `held`, `check_in`. Rows with an empty `kind` come from tests before a reset: they are emptied, never deleted.

### Part 6: the repeat

Complete on its own: do steps 1 to 12 from top to bottom. About 30 minutes. It covers V7, V8, V10, V11, V15 and the new V19.

Use the S9 only, on the USB cable, signed in as `carer.b@test.local`. Record the screen.

**Step 1. Run the tests.** In PowerShell, from `C:\dev\kharis-care\mobile`:

```powershell
npm test
```

*Expect:* 69 passed, 0 failed.

**Step 2. Start Metro.** Stop it first if it is running. Same folder:

```powershell
npx expo start --dev-client --localhost --max-workers 2 --clear
```

**Step 3. Add three visits.** In the SQL editor, **once**, at any time of day. (Around midnight the ended visit can count as yesterday. Then a check-in first asks "This visit is planned for … Check in anyway?" Tap **Check in anyway** and go on.) The third visit is cancelled straight away, for step 6.

```sql
begin;
select
  set_config('test.carer', (select m.id::text from public.memberships m
    join auth.users u on u.id = m.user_id where u.email = 'carer.b@test.local'), true),
  set_config('test.client', (select c.id::text from public.clients c
    join public.memberships m on m.agency_id = c.agency_id
    join auth.users u on u.id = m.user_id
   where u.email = 'owner.b@test.local' and c.display_name = 'Test Client B2'), true),
  set_config('request.jwt.claims', json_build_object(
    'sub', (select id from auth.users where email = 'owner.b@test.local'),
    'role', 'authenticated')::text, true);
set local role authenticated;

select set_config('test.cancelled', public.add_visit(
  current_setting('test.client')::uuid,
  current_setting('test.carer')::uuid,
  date_trunc('minute', now()) - interval '10 min',
  date_trunc('minute', now()) + interval '3 hours')::text, true);
select public.cancel_visit(current_setting('test.cancelled')::uuid, 'client_cancelled');

with plan (n, checks, starts_in, ends_in) as (values
  (1, 'V15 (already ended)', interval '-95 min', interval '-50 min'),
  (2, 'V7, V8, V19',         interval '-2 min',  interval '3 hours')
)
select checks,
       to_char((date_trunc('minute', now()) + starts_in) at time zone 'Africa/Harare',
               'Dy HH24:MI') as starts,
       public.add_visit(
         current_setting('test.client')::uuid,
         current_setting('test.carer')::uuid,
         date_trunc('minute', now()) + starts_in,
         date_trunc('minute', now()) + ends_in) as visit_id
  from plan
union all
select 'V11 (cancelled)',
       to_char((date_trunc('minute', now()) - interval '10 min') at time zone 'Africa/Harare',
               'Dy HH24:MI'),
       current_setting('test.cancelled')::uuid;
commit;
```

It prints 3 lines. Write down the start times:

- The **ended visit** (the line "V15"). Do not open it before step 10.
- The **open visit** (the line "V7, V8, V19").
- The **cancelled visit** (the line "V11"), for step 6.

**Step 4. Start Fake GPS.** Press Stop if it is running. Set 51.500000, -0.120000 and accuracy **10 m**. Press Play. Open Google Maps: the dot must be in **central London**. If not, stop here.

**Step 5. Open Kharis Care** and sign in if it asks. Both new visits are in the list.

**Step 6. The cancelled visit (V11).**

1. Open the **cancelled visit** from step 3 (grey, "Cancelled", with the start time you wrote down).
2. Tap **Check in**. It asks "This visit was cancelled. Check in anyway?" Tap **Check in anyway**.
3. Wait for Saved, then tap **Check out**.

*Expect:* both become Saved. The visit still says Cancelled.

**Step 7. Location switched off (V10).**

1. Go back to the list.
2. Pull down the panel at the top of the phone, switch **Location off**, close the panel.
3. *Expect:* "Location is switched off on this phone." with the button "Turn on".
4. Pull down the panel again, switch **Location on**, close the panel.
5. *Expect:* the line goes away.

**Step 8. The 20-second search, and closing the app (V7, V8).**

1. Fake GPS: press Stop, set the accuracy to **50 m**, press Play. Check in Google Maps that the dot is in London.
2. Open the **open visit** and tap **Check in**. Watch, and touch nothing.
3. *Expect:* "Checked in" at once, "Finding your location…" for about 20 seconds, then Saved.
4. Open the phone's Settings, Apps, Kharis Care. Leave that page open and go back to the visit in Kharis Care.
5. Tap **Check out**. Then at once, within 10 seconds: the recent-apps button, Settings, **Force stop**, OK.
6. Open Kharis Care and the same visit again.
7. *Expect:* one check-out, with the time you tapped. It becomes Saved.

**Step 9. Check out again (V19).**

1. Wait one minute, so the two times differ.
2. On the same visit tap **Check out again**, then **Go back**. *Expect:* nothing new.
3. Tap **Check out again**, then **Send another**.
4. *Expect:* a second check-out appears at once. The button is gone while it says "Finding your location…". Then it is **Rejected**: "This visit already has a check-out. Your manager will decide." The first one stays Saved and the visit stays Finished.

**Step 10. The reminder (V15).**

1. Fake GPS: press Stop, set the accuracy to **10 m**, press Play. Check in Google Maps that the dot is in London.
2. In Kharis Care open the **ended visit**, tap **Check in** and wait for Saved.
3. Leave Kharis Care. Fake GPS: press Stop, set **51.520000, -0.120000**, press Play.
4. Check in Google Maps that the dot moved.
5. Only now open Kharis Care again.
6. *Expect:* within about 20 seconds "Check out now?". Tap **Check out now**: the visit becomes Finished.

**Step 11. What the server stored.** In the SQL editor. It only reads.

```sql
select to_char(v.planned_start at time zone 'Africa/Harare', 'Dy HH24:MI') as visit,
       e.kind,
       to_char(e.occurred_at at time zone 'Africa/Harare', 'HH24:MI:SS') as tapped,
       to_char(e.received_at at time zone 'Africa/Harare', 'HH24:MI:SS') as arrived,
       e.latitude, e.longitude, e.accuracy_m, e.location_unavailable
  from public.visit_events e
  join public.visits v on v.id = e.visit_id
  join public.memberships m on m.id = e.membership_id
  join auth.users u on u.id = m.user_id
 where u.email = 'carer.b@test.local'
 order by v.planned_start, e.occurred_at;
```

*Expect 6 new rows* (older rows are still there too):

| Visit | Rows | Look for |
|---|---|---|
| The cancelled visit | check-in, check-out | Latitude 51.5 |
| The open visit | check-in, check-out | The check-in with accuracy 50. The check-out with `location_unavailable` true |
| The ended visit | check-in, check-out | The check-in at 51.50, the check-out at 51.52 |

**Step 12. What the server rejected.** It only reads.

```sql
select h.reason_code, h.status, h.payload->>'kind' as kind,
       to_char(h.received_at at time zone 'Africa/Harare', 'Dy DD Mon HH24:MI') as arrived
  from public.held_records h
  join public.memberships m on m.id = h.membership_id
  join auth.users u on u.id = m.user_id
 where u.email = 'carer.b@test.local' and h.target_table = 'visit_events'
 order by h.received_at;
```

*Expect:* the last row is `already_recorded`, `held`, `check_out` (from step 9). Above it is the one from the earlier run: `already_recorded`, `held`, `check_in`. Rows with an empty `kind` are old and emptied.

**If something is not as described:** write down the step and what you see, take a picture, and go on with the next step. A red error box right after a force-stop is normal in a development build: tap Dismiss.

### Results

| # | Check | Result |
|---|---|---|
| V1 | The list | PASS |
| V2 | Check in | PASS |
| V3 | Check out in airplane mode | PASS |
| V4 | Open in Maps | PASS |
| V5 | Forgot to check in | PASS |
| V6 | The wrong day | PASS |
| V7 | The 20-second search | PASS on the repeat (20 Dec). First run: the mock kept sending 10 m |
| V8 | The app closes during the search | PASS on the repeat (20 Dec). First run: Saved before the force-stop |
| V9 | Permission refused | PASS |
| V10 | Location switched off | PASS on the repeat (20 Dec), after a fix. First run: the line did not appear when Location was switched off in the panel at the top |
| V11 | A cancelled visit | PASS on the repeat (20 Dec) |
| V12 | A second check-in is rejected | PASS |
| V13 | A whole visit in airplane mode | PASS |
| V14 | Without Google | PASS. Found the position without Google |
| V15 | "Check out now?" | PASS (19 Dec, and again on 20 Dec, after the repeat, with one visit that had already ended) |
| V16 | The production-bundle check ([packages.md](packages.md), section 4), with Metro stopped | PASS (20 Dec): every developer-only text gives 0 files; the carer's texts are found |
| V17 | A check-in on the Huawei | PASS (as V37 in tasks-and-notes.md): HUAWEI nova 9 without Google services, release build; the check-in got its position from Android's own location (mock, 0, 0), Saved |
| V18 | The list and a check-in as Carer A | PASS (as V37 and V38): Carer A saw the list, checked in, answered a task and saved a note on the Huawei |
| V19 | Check out again | PASS (20 Dec) |

### Start again from zero

Only when you want to repeat the whole test. Sign out on the phone first. This erases **every client, visit and check-in of Agency B**. It cannot be undone. Agency A is not touched. The audit log and the emptied held rows stay.

```sql
begin;
do $$
declare
  r record;
begin
  for r in
    select c.id, c.status
      from public.clients c
      join public.memberships m on m.agency_id = c.agency_id
      join auth.users u on u.id = m.user_id
     where u.email = 'owner.b@test.local'
  loop
    if r.status <> 'discharged' then
      perform private.discharge_client(r.id, 'TEST-RESET-1');
    end if;
    perform private.erase_client(r.id, 'TEST-RESET-1');
  end loop;
end $$;

with b as (
  select m.agency_id
    from public.memberships m
    join auth.users u on u.id = m.user_id
   where u.email = 'owner.b@test.local'
)
select
  (select count(*) from public.clients      where agency_id = (select agency_id from b)) as clients_left,
  (select count(*) from public.visits       where agency_id = (select agency_id from b)) as visits_left,
  (select count(*) from public.visit_events where agency_id = (select agency_id from b)) as events_left;
commit;
```

*Expect:* 0, 0 and 0. Then start at part 1, step 3.
