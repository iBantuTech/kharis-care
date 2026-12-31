# The manager screens (web)

Status: built in Task 19b (Phase 1), December 2026. Source of truth for `web/`, next to [backend/docs/manager-reads.md](../../backend/docs/manager-reads.md), which holds the rules of the database. Do not change a rule here without the owner's agreement.

Fake data only, in tests and in this document.

**On a shared computer, always press Sign out.** Closing the browser does not sign you out (section 4).

## 1. What a manager can do

| Page | Address | What it shows |
|---|---|---|
| Sign in | any page, while nobody is signed in | Email and password |
| The visits of one day | `/` is today, `/?day=2027-01-15` is that day | Time, client, assigned person, state, tasks, number of notes. Previous day, Today, Next day, Refresh, Add a visit |
| One visit | `/visit/<visit id>?day=...` | The plan, check-in and check-out, tasks by care area, notes. Earlier answers and earlier versions of a note are folded away |
| Add a visit | `/add-visit?day=...` | Client, who does the visit, date, start, end |

Not on the web yet: changing or cancelling a visit, a week view, the client pages, records waiting for a decision, maps, distances, alerts, password reset, two-step sign-in. It runs on the owner's laptop only; putting it online is a task of its own.

**Who may come in:** an active coordinator, registered manager or admin (the owner is an admin) whose role may use the dashboard (`role_surface_settings`). Anybody else reads why not and is signed out. This check is only for a clear message: the database protects the data.

**The words** are all in one file, [lib/words.ts](../lib/words.ts). The states, care areas and reasons are the phone's own words, and a test compares them.

| State | When |
|---|---|
| Not started yet | No check-in or check-out, and the planned end has not passed |
| No check-in recorded | The same, after the planned end |
| Checked in | There is a check-in and no check-out |
| Finished | There is a check-out, also without a check-in |
| Cancelled | The visit was cancelled, whatever else was recorded |

Quiet lines on one visit, only when they apply:

- "Arrived at ...": the time on the phone and the time at the server differ by more than 5 minutes, in either direction. The phone was offline, or its clock is wrong.
- "Added after the visit should have started.", under "Assigned at": somebody added the visit after its planned start.
- "Added late by a manager's decision.", "The phone reported a test location.", "Check-in and check-out came from different phones."

Coordinates and device ids are checked and then dropped. They never reach the screen.

## 2. Starting it

Commands run from `C:\dev\kharis-care\web`, one at a time. Settings: `web/.env.local` (gitignored), with the names of [.env.example](../.env.example). They are built into the pages, so build again after a change.

```powershell
npm run build
```

```powershell
npm start
```

Then open `http://localhost:3000`. Stop it with Ctrl+C. It answers only on this laptop (`-H localhost`), not on the network. For programming, `npm run dev` shows changes at once; tests by hand and the demo use the production build.

## 3. The rules for all web code

1. **Client and care data only through the logged functions:** `list_visits`, `read_visit` and `list_clients_to_schedule`. Never straight from the tables: most give a manager their **own** rows without an error, which looks like an answer and is wrong.
2. **Never the service key.** Only the public (publishable) key and the person's own sign-in.
3. **One view on the screen = one call = one line in the log.** No loading in advance, no automatic refresh, no silent second try.
4. **A refusal, an ended sign-in, no network and an error each have their own words.** "No visits on this day." appears only after a good answer with an empty list.
5. **No client data is kept outside the open page:** no cache, no browser storage, no page title, no name in an address, no log line, no error report.
6. **Times are the agency's,** never the laptop's.

What holds them in place:

- `tests/guards.test.ts` reads every code file and fails when a rule is broken. Its list of planted mistakes proves each guard.
- `lib/manager-api.ts` is the only file that asks the database something. `lib/supabase.ts` is the only file that makes a connection or touches the browser's storage.
- `proxy.ts` and `lib/page-policy.ts` send a policy with every page: only our own scripts run, and a page may talk only to our own server, Supabase and Sentry in the EU. Pages are never kept (`no-store`).
- `next.config.ts` keeps Cache Components and Partial Prefetching off. With the first one on, pages that were left stay in the browser with their data, and our policy blocks every script. **Check both after every update of Next.js.**
- Our pages may not use React's `style=`: the policy blocks it. Use Tailwind classes.

**What one view writes in the log**

| What the manager does | Event |
|---|---|
| Opens a day, presses Refresh, or goes back to the list | `visit_list.viewed` |
| Opens or refreshes a visit | `visit.viewed` |
| Opens the add-visit form | `client_list.viewed`, kind `schedule` |
| Adds a visit | `visit.added` |

Not logged, because it is not client data: the names of the team, the person's own membership, the agency's name and time zone, the dashboard setting.

**A line too many is possible, a view without a line is not.** A second line comes from an answer that was overtaken (Next day pressed twice), from "Try again" in the form, or from the browser itself (section 7).

## 4. Signing in and out

**One browser = one account.** All tabs share one sign-in and one 30 minutes. Another account only after Sign out.

- The sign-in is kept in the browser's storage: two tokens, the user id, when the first token expires, and the time of the last activity. Nothing else. Every sign-in gets a new random name, and a tab that started with another name clears itself.
- **30 minutes without activity** signs everybody in this browser out. Activity is a key, a click, a touch or a scroll in any tab. Moving the mouse does not count. The last minute shows a warning. A click after the limit rescues nothing.
- **Sign out** clears the page, deletes the sign-in, tells the server (at most 3 seconds, the page is blank meanwhile) and opens the sign-in page. It ends this browser's sign-in only, never the person's phone.
- The page renews the sign-in by itself, one tab at a time. When the renewal gets no clear answer, the sign-in stays and the page says that it could not reach the server.
- What was typed in the form is lost at a sign-out.
- When access changes while a page is open, what is on the screen stays until the next click that asks the server. Then the page clears itself.

**When the browser is closed without Sign out**

- Within 30 minutes after the last activity, whoever opens this browser is in, with your name.
- After that nobody gets in with it. The old sign-in still lies on the disk until the app is opened again, which deletes it.
- So on a shared computer: always press Sign out.

This is accepted for the demo with fake data. It is looked at again with two-step sign-in (Phase 3) and before real data (data-protection adviser list).

## 5. Adding a visit

- Clients: active ones whose responsible person is the manager or somebody below them. People: active ones in the manager's team, the manager too.
- `add_visit` copies the client's usual tasks into the visit by itself.
- The day and times are the agency's. An end earlier than the start is on the next day. The whole plan stands in words above the button: **read that line, not the boxes.**
- In the night the clocks change: a time that does not exist is refused, and for a time that happens twice the form asks which one.
- A visit in the past can be added. The form asks first, and the visit's page says that it was added late.
- The result stands above every page until it is closed: "The visit was added.", a refusal that ends with "Nothing was added.", or "We do not know if the visit was added. Refresh the list before you try again." After the last one the form is closed. Look at the day in the list first.

## 6. The files

| File in `web/` | What it does |
|---|---|
| `app/layout.tsx`, `app/page.tsx`, `app/visit/[id]/page.tsx`, `app/add-visit/page.tsx` | The addresses. Each only puts a component on the page |
| `app/global-error.tsx` | The screen after a crash |
| `proxy.ts`, `lib/page-policy.ts` | The policy sent with every page |
| `components/session-gate.tsx`, `lib/session.ts` | In front of every page: sign-in, "who is this", then the page |
| `components/sign-in-form.tsx`, `lib/start-words.ts` | The sign-in form, and why the last sign-in ended |
| `lib/sign-in.ts`, `lib/supabase.ts` | The steps of the sign-in; the server and the browser's storage |
| `lib/idle.ts`, `lib/activity.ts`, `components/idle-watch.tsx` | The 30 minutes |
| `lib/manager-api.ts`, `lib/call-result.ts` | Every call, and what its answer means |
| `lib/view-loader.ts`, `components/use-view.ts`, `components/view-status.tsx` | One view = one call; loading, time of the update, problems |
| `components/day-list.tsx`, `components/visit-details.tsx`, `lib/visit-view.ts` | The two reading screens; checking and reading the answers |
| `components/add-visit-form.tsx`, `lib/add-visit-rules.ts`, `lib/adding.ts`, `components/adding-panel.tsx` | The form, its rules, and what became of each visit |
| `lib/dates.ts`, `lib/words.ts`, `lib/addresses.ts`, `components/ui.tsx` | Times, words, addresses, buttons and fields |
| `lib/report.ts`, `lib/sentry-scrub.ts` | What Sentry may know: [sentry.md](sentry.md) |
| `tests/` | One file for each file in `lib/` except `report.ts`, and the guards. Run: `npm test` |

The components have no tests of their own: they were tried in Chrome, and section 9 checks them by hand. Every pull request runs the check "web checks": [backend/docs/ci.md](../../backend/docs/ci.md), section 9.

## 7. Known limits

**Adding**

- **A visit can be added twice by the browser itself.** When the line is cut just after a question was sent, Chrome may send it again. No web code can prevent it, and the page knows of only one. The database has no protection yet (a request id, Phase 2). What to do: look at the day in the list. If there are two, have one cancelled **before the carer checks in** (section 8).
- A reload of the page while a visit is being sent loses the result. Look at the list.
- No check for overlapping visits, and no hour limits (Phase 2).
- A visit of exactly 24 hours (09:00 to 09:00) cannot be entered.
- Two clients, or two people, with the same name look the same in the form. A wrong pick sends a carer to the wrong home. Needed before real data, whatever the size of the agency.
- The list of people comes in rows, and the server cuts it at its row limit (1,000 locally) without saying so. In a team larger than that, deactivated people counted, somebody can be missing. Phase 2: one document from the database, with active people only.
- The date box follows the browser's language: 1 July can show as 07/01. The line in words is the one to read.
- The day list does not show that a visit was added late; the visit's own page does.

**Clocks**

- No answer holds the server's time. "No check-in recorded", "Not started yet", "Updated at" and "This is in the past" use the laptop's clock. Set it automatically.
- If the laptop's clock is set back during sleep by almost as long as the sleep, the 30 minutes may not notice. The same when the clock is set back and the only open tab is closed.
- The last activity is written at most once a second.
- What is on the screen can stay up to 5 seconds after the 30 minutes, and an answer that was already asked for can still appear in that time. A tab that is looked at again, or a page that comes back with Back, is checked at once.
- A visit from the first 01:30 to the second 01:30, in the night the clocks go back, reads "01:30 to 01:30".
- A check-in with a year far away (a phone with a broken clock) does not hide the day list, but that visit's own page says "Something went wrong".

**Signing out**

- The server may keep its session open after a sign-out without network, after a long sleep, or during a renewal. This browser has deleted its key.
- A tab in the background asks nothing until somebody looks at it.
- After a sign-out in one tab, the other tabs say "Your sign-in has ended. Please sign in again."
- The crash screen shows no name and no Sign out. "Back to the start" brings both back.

**Look**

- The picture in the browser's tab is still the one of Next.js, until there is a logo. Light colours only. "Page not found" is Next.js's own plain page.

**The guards** read the code as text. A name put together while the program runs, or a call hidden on purpose, is not seen; nor are `.svg` and `.html` files in `public/`. The review stays needed.

## 8. The SQL blocks

For the SQL editor of `kharis-care-dev`. Fake data only. Clear the editor before each block. Words in CAPITALS are the one place to fill in. The blocks act as, or look at, `owner.b@test.local` (Agency B). No client name is shown.

### Which visits are there to look at?

Changes nothing. Newest first; times are the agency's.

```sql
select to_char(v.planned_start at time zone a.time_zone, 'YYYY-MM-DD') as day,
       to_char(v.planned_start at time zone a.time_zone, 'HH24:MI') as starts,
       v.cancelled_at is not null as cancelled,
       (select count(*) from public.visit_events e
         where e.visit_id = v.id and abs(extract(epoch from e.received_at - e.occurred_at)) > 300) as arrived_later,
       (select count(*) from public.visit_task_results r where r.visit_id = v.id) as answers,
       (select count(*) from public.visit_task_results r
         where r.visit_id = v.id and r.corrects is not null) as changed_answers,
       (select count(*) from public.visit_tasks t
         where t.visit_id = v.id and t.withdrawn_at is not null) as withdrawn_tasks,
       (select count(*) from public.visit_notes n where n.visit_id = v.id) as notes,
       (select count(*) from public.visit_notes n
         where n.visit_id = v.id and n.corrects is not null) as corrected_notes
  from public.visits v
  join public.agencies a on a.id = v.agency_id
  join public.memberships m on m.agency_id = v.agency_id
  join auth.users u on u.id = m.user_id
 where u.email = 'owner.b@test.local'
 order by v.planned_start desc
 limit 40;
```

### What is in the log?

Two parts. First, **before** the views to count, this gives one number:

```sql
select coalesce(max(e.id), 0) as start_number from public.audit_events e;
```

Then use the web app. Afterwards put the number in place of `START_NUMBER`:

```sql
select e.id, to_char(e.occurred_at at time zone 'Africa/Harare', 'HH24:MI:SS') as laptop_time,
       e.action, e.details
  from public.audit_events e
  join public.memberships m on m.agency_id = e.agency_id and m.id = e.actor_membership_id
  join auth.users u on u.id = m.user_id
 where u.email = 'owner.b@test.local'
   and e.id > START_NUMBER
 order by e.id;
```

One row for each view, with ids, dates and counts only.

### A visit was added twice: cancel one

Cancel it **before the carer checks in**: a check-in, a check-out or a task answer blocks it. Then let the phone go online once, until one of the two shows Cancelled.

**Step 1. Look.** Put the day in place of `THE_DAY`, for example `2027-01-15`. Changes nothing.

```sql
select v.id as visit_id,
       to_char(v.planned_start at time zone a.time_zone, 'HH24:MI') as starts,
       to_char(v.planned_end at time zone a.time_zone, 'HH24:MI') as ends,
       to_char(v.created_at at time zone a.time_zone, 'Dy HH24:MI:SS') as added,
       exists (select 1 from public.visit_events e where e.visit_id = v.id)
         or exists (select 1 from public.visit_task_results r where r.visit_id = v.id) as started,
       v.cancelled_at is not null as cancelled,
       count(*) filter (where v.cancelled_at is null)
         over (partition by v.client_id, v.assigned_member_id, v.planned_start, v.planned_end) as same_plan
  from public.visits v
  join public.agencies a on a.id = v.agency_id
  join public.memberships m on m.agency_id = v.agency_id
  join auth.users u on u.id = m.user_id
 where u.email = 'owner.b@test.local'
   and (v.planned_start at time zone a.time_zone)::date = 'THE_DAY'
 order by v.planned_start, v.created_at;
```

`same_plan` 2 means: the same client, person and times twice. `started` true: that one cannot be cancelled, so cancel the other one. The first column is the id for step 2.

**Step 2. Cancel ONE visit.** Paste the id of the visit to cancel in place of `VISIT_ID`. The block never chooses one itself.

```sql
begin;
select set_config('request.jwt.claims', json_build_object(
  'sub', (select id from auth.users where email = 'owner.b@test.local'),
  'role', 'authenticated')::text, true);
set local role authenticated;
select public.cancel_visit('VISIT_ID', 'created_in_error');
commit;
```

It shows one empty line under `cancel_visit`, or "Success. No rows returned". Both are right: step 3 is the proof. An error changes nothing: "This visit has already started" or "This visit is already cancelled" means the wrong one of the two was pasted.

**Step 3. Look again** with the block of step 1. Exactly one of the two now has `cancelled` true, and `same_plan` is 1.

## 9. Checklist for the owner (W1 to W36)

One thing at a time: do the step, compare, write PASS or FAIL. If something is different: stop, write down what you see, take a picture, go on with the next step. Never put a password, a key or a web address with a token in a note or picture.

**Logins, all fake:** `owner.b@test.local` (manager), `owner.a@test.local` (another agency), `carer.b@test.local` (carer), `carer2.a@test.local` (deactivated).

### Part 1: get ready

1. **The laptop's clock is set automatically.** Windows Settings, Time & language, Date & time: "Set time automatically" is on. Press **Sync now**.
2. Stop a development server that is still running (Ctrl+C), and close programs you do not need.
3. Build and start the **production** build (section 2). The list at the end of the build shows only `/`, `/_not-found`, `/add-visit` and `/visit/[id]`, and a line for the proxy.
4. Open one normal Chrome window with one tab. Keep the SQL editor in another browser window.
5. Run "Which visits are there to look at?" (section 8) and keep the result. You need the day of a visit with changed answers, one with a withdrawn task, one with a corrected note, and one that arrived later. It can be one and the same visit.

   **If there is no such visit, make one with the phone** (the S9 as Carer B, with the mock location app):
   - On the web add a visit for today: Test Client B3, the carer, start now, one hour long. Open it: its id stands in the address, between `/visit/` and `?`.
   - Take one task off the visit **before** anybody answers it and before the check-out: the SQL block of V24 in [mobile/docs/tasks-and-notes.md](../../mobile/docs/tasks-and-notes.md), with this visit id and the label `Offer a drink`.
   - On the phone open the visit, then airplane mode **on**. Check in. Answer "Make breakfast" Done, then **Change** it to Not done. Write a note and save it, then **Correct this note**. Check out. Wait 6 minutes. Airplane mode **off**, and wait until everything says Saved.

### Part 2: who may come in

**W1.** Open `http://localhost:3000`. *Expect:* "Kharis Care", Email, Password, Sign in. No name, no visits.

**W2. Wrong password.** `owner.b@test.local` with a wrong password. *Expect:* "The email or password is not right." The password box is empty again.

**W3. A carer.** Sign in as `carer.b@test.local`. *Expect:* "The dashboard is for managers. Please use the app.", and the sign-in form. The phone, if signed in as Carer B, stays signed in.

**W4. A deactivated person.** Sign in as `carer2.a@test.local`. *Expect:* "This account is not active in an agency."

**W5. A manager.** Sign in as `owner.b@test.local`. *Expect:* today's date, and at the top the name of the owner and the agency beside Sign out.

### Part 3: looking

**W6. Today.** Look at "Updated at". *Expect:* UK time: in winter two hours earlier than the laptop, in the UK's summer one hour.

**W7. Other days.** Press **Previous day**, then **Next day** twice quickly. *Expect:* you end on tomorrow, and the heading and the list belong together. Press **Today**: today again.

**W8. A day without visits.** Open `http://localhost:3000/?day=2027-06-01`. *Expect:* "No visits on this day."

**W9. A date that does not exist.** Open `http://localhost:3000/?day=2027-02-30`. *Expect:* "This is not a real date. Go to today's visits." **Today** brings you there.

**W10. A full visit.** Open the visit with answers from Part 1. *Expect:* tasks under their care areas, each with the answer, who and when. "1 earlier answer" opens the old one. The withdrawn task says "No longer needed". The corrected note shows its last text, and "1 earlier version" opens the old one. Tasks nobody answered say "Not answered".

**W11. A visit made offline.** Open the visit that arrived later. *Expect:* the time on the phone, and under it "Arrived at ..." with a later time. No coordinates anywhere.

**W12. A damaged address.** Open `http://localhost:3000/visit/123`. *Expect:* "This visit address is not right. Open the visit from the list."

**W13. No network.** Open a day with visits. Turn the laptop's Wi-Fi off (and take out a network cable). Press **Refresh**. *Expect:* "We could not reach the server. ..." with **Try again**, no old list, and never "No visits". Wi-Fi on, a few seconds later **Try again**: the list is back.

### Part 4: adding

**W14. Add a visit.** Go to tomorrow, press **Add a visit**. Client "Test Client B3", the carer of Agency B, 09:00 to 10:00. *Expect:* the plan in words above the button, "UK time". **Double-click** the button. *Expect:* "The visit was added.", once. Press **Open that day**. *Expect:* the visit, once, "Not started yet". (Seeing it on the phone is step 4 of the rehearsal, section 10.)

**W15. In the past.** Add a visit for yesterday, 09:00 to 10:00. *Expect:* "This is in the past. Add it anyway? ..." **Go back**: nothing is added. Press the button again, then **Add it anyway**. Open the visit. *Expect:* your name beside "Assigned by", the time beside "Assigned at", and under it "Added after the visit should have started."

**W16. A time that does not exist.** Date 28 March 2027, start 01:30, end 03:00. *Expect:* "01:30 does not exist on Sun 28 Mar 2027, because the clocks go forward. Choose another time." The button adds nothing.

**W17. No network.** Fill the form for tomorrow, 11:00 to 12:00. Wi-Fi off. Press the button. *Expect:* "We do not know if the visit was added. Refresh the list before you try again.", and the form is closed. (If the sign-in had to be renewed just then, it says "We could not reach the server. Nothing was changed. ...", and the form stays open: also right.) Wi-Fi on, **Open that day**. *Expect:* the list tells the truth. Write down whether the visit is there.

**W18. Cancel a double.** Add the visit of W14 a second time, on purpose. Do the three steps of "A visit was added twice" (section 8) with tomorrow's date. Press **Refresh**. *Expect:* one of the two says Cancelled. Open it: "Created by mistake", with the name and time.

### Part 5: the log

**W19. Each view left one line, and nothing else did.** Close all other tabs of the app. Open today's list. In the SQL editor run the first block of "What is in the log?". Then do exactly this, waiting for each page: **Refresh**; **Next day**; **Previous day**; go to the day of a visit you know with the day buttons, **counting your presses**; move the mouse over the clients' names without clicking; open one visit; **Back to the list**; **Add a visit**; **Back to the list**. Run the second block. *Expect,* in this order: 3 rows `visit_list.viewed`, one more for each press you counted, then `visit.viewed` (one, with the id in the address of the visit you opened), `visit_list.viewed`, `client_list.viewed`, `visit_list.viewed`. Nothing about any other visit.

**W20. A page that asked nothing left no line.** Run the first block again. Open `http://localhost:3000/?day=2027-02-30`, then `http://localhost:3000/visit/123`. Run the second block. *Expect:* no rows.

### Part 6: signing out

**W21. Sign out, then Back.** Open a visit, press **Sign out**. *Expect:* "You are signed out." Press the browser's **Back** button, several times. *Expect:* always the sign-in page, never a client's name, not even for a moment.

**W22. Two tabs.** Sign in. Open the app in a second tab: signed in there too. Press **Sign out** in the first. Look at the second. *Expect:* "Your sign-in has ended. Please sign in again."

**W23. One browser, one account.** Both tabs show the sign-in form. In the first, sign in as `owner.a@test.local`. Look at the second. *Expect:* it opens by itself, with the same name and agency as the first. Sign out.

**W24. A closed tab opened again.** Sign in as `owner.b@test.local`. Open a visit in a second tab and close that tab. Press **Sign out** in the first. Press Ctrl+Shift+T. *Expect:* the closed tab comes back with the sign-in page.

**W25. A frozen page.** Sign in and open a visit. In the same tab, type `example.com` in the address bar. In a second tab open the app and press **Sign out**. In the first tab press **Back**. *Expect:* the sign-in page. The client's name never appears.

**W26. A private window.** Sign in normally. Open a private window (Ctrl+Shift+N) and the app in it. *Expect:* the sign-in form. Sign in there and open a day: it works. Close the private window; the normal one is still signed in. (If the private window says "This browser cannot keep you signed in. ...", write that down: also right.)

**W27. The browser closed without Sign out.** Signed in, close all Chrome windows. Within a few minutes open Chrome and the app. *Expect:* **still signed in.** That is the known limit of section 4, and why a shared computer needs Sign out.

### Part 7: time (about 3 hours, mostly waiting)

Set Windows so that the laptop does not go to sleep by itself. Leave the app's tab open and visible, and do not touch its window. Write down the times.

**W28. The warning.** Open a visit and leave it. *Expect,* after 29 minutes: a bar at the bottom, "You will be signed out in 1 minute. ..." Press **Stay signed in**. *Expect:* the bar goes, the visit stays.

**W29. The real half hour.** Leave it again. *Expect,* 30 minutes after that press: the sign-in page with "You were signed out after 30 minutes without activity. ..." (It can come up to a minute late.)

**W30. Asleep.** Sign in and open a visit. Open a new tab, type `about:blank`, press F12 and choose **Console**. Paste this line and press Enter (if Chrome asks, type `allow pasting` first):

```js
var wall = Date.now(), steady = performance.now();
```

Go back to the visit. Put the laptop to sleep for **at least 35 minutes** (Start, Power, Sleep). Wake it and click once on the visit's page. *Expect:* the sign-in page with "You were signed out after 30 minutes without activity. ..." The click opens nothing. Then in the console of the other tab:

```js
[Math.round((Date.now() - wall) / 60000), Math.round((performance.now() - steady) / 60000)]
```

Write down both numbers of minutes. The second one says whether the browser's steady clock ran during sleep. Both answers are fine; we want to know it.

**W31. Two tabs for more than an hour.** Sign in and open the app in two tabs. For **65 minutes** use only the first: press **Refresh** at least every 20 minutes. Then press **Refresh** in the second. *Expect:* the list, in both. Nobody was signed out.

### Part 8: other ways to use it

**W32. Only the keyboard.** Put the mouse away. Sign in, go to another day, open a visit, open "earlier answer", go back, fill in the form for a visit tomorrow, **do not** send it, and sign out. Tab, Shift+Tab, Enter, Space and the arrow keys are enough. *Expect:* a blue line always shows where you are.

**W33. A screen reader.** Windows Narrator: Ctrl+Windows+Enter starts and stops it. On the day list press **Refresh**. On the form go through every field. *Expect:* it reads "Updated at ...", the name of every field, and the plan in words when it changes.

**W34. Edge.** Do W5, W10, W14 (12:00 to 13:00) and W21 in Edge. *Expect:* the same.

**W35. A tablet's screen.** In Chrome press F12, then Ctrl+Shift+M, and choose an iPad, upright. Look at a day, a visit and the form. *Expect:* everything can be read and pressed. (A real tablet cannot reach the laptop; that waits until the app is online.)

**W36. A report reaches Sentry.** Sign in and open a visit. Press F12, **Console**, and paste:

```js
setTimeout(() => { throw new Error('Kharis test error (web, production)') })
```

*Expect,* in Sentry, project `kharis-care-web`, within a few minutes: an issue with that title, environment `production`, screen `/visit/[id]`, the user as an id only, and an `agency_id`. No client, no email, no visit id. Resolve the issue.

### Results

| Checks | Result | Date and commit |
|---|---|---|
| W1 to W36 | WAITING | |

## 10. The G2 rehearsal

*"One real visit goes from manager rota to carer phone, offline, back to the dashboard."* **L** is the laptop, **P** the S9. About 25 minutes.

**Before**

- L: the clock is set automatically. The production build runs. One Chrome tab with the app. In another window the SQL editor, with step 1 of "A visit was added twice" (section 8) and today's date filled in.
- P: cooler than 38 C. The mock location app plays 51.500000, -0.120000, accuracy 10 m, so no real position is sent. With a development build: on the cable, with Metro running. Signed in as `carer.b@test.local`, "Nothing waiting to upload", no visit still checked in.
- The times on the web are **UK time**. The phone shows its own time: in Zimbabwe two hours later in winter. Say so in the demo.

| | Where | Do | See |
|---|---|---|---|
| 1 | L | Sign in as `owner.b@test.local` | Today, the name and the agency |
| 2 | L | **Add a visit**: "Test Client B3", the carer, today, start 5 to 10 minutes from now **in UK time**, one hour long. Read the line in words aloud. Press once | "The visit was added." |
| 3 | L | **Open that day** | The visit **once**, "Not started yet", "3 not answered" (as many as the client has usual tasks). Twice? Cancel one now (section 8), and wait until the phone shows one as Cancelled |
| 4 | P | Look at My visits, **online** | The visit is there within a few seconds, two hours later on the clock |
| 5 | P | Open it, wait until its tasks show, then airplane mode **on** | The phone has everything it needs |
| 6 | P | **Check in**. Two tasks **Done**, one **Not done**, "Client said no". **Add a note**: "Fake note, rehearsal", **Save note**. **Check out** | Each says "Waiting to upload" |
| 7 | L | **Refresh** | Still "Not started yet": the office cannot know yet |
| 8 | P | Stay in airplane mode until **6 minutes after the check-out**. "Arrived at" shows only from 5 minutes | |
| 9 | P | Airplane mode **off** | Each becomes Saved |
| 10 | L | **Refresh** | "Finished", "2 done, 1 not done", "1 note" |
| 11 | L | Open the visit | Check-in and check-out with the time on the phone and "Arrived at ...", the answers, the note. "The phone reported a test location." is right: it is the mock app |
| 12 | L | **Sign out** | "You are signed out." |

**If something is different**

- The visit does not reach the phone within a minute: is the phone online? Close the app and open it again. Never add the visit again before you have looked at the list.
- "We do not know if the visit was added.": **Open that day** and look. Add it again only if it is not there.
- The list does not change: press **Refresh**. It never changes by itself.
- The start has passed before you press the button: the form asks "This is in the past. ...". **Go back** and choose a later time.

**In the first rehearsal,** try the cancel block once: add a visit for tomorrow twice, on purpose, and cancel one (W18).

| Rehearsal | Result | Date |
|---|---|---|
| 1 | WAITING | |
