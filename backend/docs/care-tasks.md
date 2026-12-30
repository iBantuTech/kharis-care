# Care tasks: what is planned on a visit, and what the carer did

Status: designed by the user and the planner for Task 18; decisions confirmed by the user on 2026-12-21. This is the source of truth for care tasks. Do not change a rule here without the user's agreement.

Built in migration 30 (`20261221121636_care_tasks.sql`: the three tables), migration 31 (`20261221124015_care_task_functions.sql`: the managers' functions), migration 32 (`20261221125856_submit_task_result.sql`: the upload door and the held shelf), migration 33 (`20261221133028_task_result_rules.sql`: cancelling and erasing) and migration 34 (`20261221133841_publish_care_tasks.sql`: publishing). Sync config: `backend/powersync/sync-rules.yaml`.

## The idea

1. A manager lists a client's **usual tasks** (`client_tasks`).
2. When a visit is scheduled, the active ones are **copied onto it** (`visit_tasks`). The visit then always shows what was planned.
3. The carer marks each one **done or not done** (`visit_task_results`). An answer is permanent; a mistake is corrected by a new answer.

**Left out on purpose:**

- **Free text from the carer.** An answer holds codes only. Words about a client need their own erasure rules: visit notes, Task 18b.
- **Medicines, vitals and the versioned care plan.** Later phases. A medicine must never be written as a care task: a tick is not a medication record.

## The tables

### `public.client_tasks`: a client's usual tasks

| Column | Why it exists |
|---|---|
| `id` | The task's id. |
| `agency_id` | The tenant wall. |
| `client_id` | Whose task. Linked with `agency_id`. |
| `label` | The task in plain words, 1 to 200 characters. |
| `area` | The care area (below). |
| `sort_order` | The order on the list, 0 or more. |
| `created_by`, `created_at` | Who added it, and when. |
| `retired_at`, `retired_by` | When it stopped, and who stopped it. Both empty while it is active. |

**The areas** are the nine of the old paper care plan, plus `other`: `safe_environment`, `communication`, `breathing`, `eating_drinking`, `elimination`, `personal_cleansing_dressing`, `body_temperature`, `mobilising`, `sleeping`.

**A task is never edited.** To change one, retire it and add a new one.

### `public.visit_tasks`: the tasks of one visit

| Column | Why it exists |
|---|---|
| `id` | What an answer points at. |
| `agency_id`, `visit_id` | Which visit. |
| `source_task_id` | The usual task it was copied from. Empty for a task of this visit only. |
| `label`, `area`, `sort_order` | Copied, so they never change. |
| `created_by`, `created_at` | Who put it on the visit, and when. |
| `withdrawn_at`, `withdrawn_by` | When it was taken off, and by whom. Both empty while it stands. |

- There is no `client_id`: the visit gives it, so a task can never name the wrong client.
- A usual task is on a visit at most once.
- Two tasks with the same `sort_order` are shown by label.

### `public.visit_task_results`: what the carer did

| Column | Why it exists |
|---|---|
| `id` | Made on the phone, so sending an answer twice can never create two. |
| `agency_id`, `visit_id`, `visit_task_id` | Which task of which visit. The database checks that the task is on that visit. |
| `membership_id` | The author: the member whose phone made it. |
| `outcome` | `done` or `not_done`. |
| `reason` | Why it was not done (below). Empty when done. |
| `corrects` | The earlier answer this one replaces: always the author's own, for the same task. |
| `occurred_at` | When it happened, by the **phone's** clock. |
| `received_at` | When the **server** first received it (for a late entry: when it was held). |
| `late_entry` | True only when someone above the author filed it from the held shelf. |

| Reason | Plain words |
|---|---|
| `client_declined` | Client said no |
| `client_unwell` | Client was unwell |
| `client_unavailable` | Client was not there |
| `not_needed_today` | Not needed today |
| `could_not_complete` | Could not finish it |
| `other` | Another reason |

### Protection, on every path

The SQL editor and the service role included:

- A usual task can only be retired, once. A visit's task can only be withdrawn, once. An answer never changes.
- Nothing is deleted, except by `private.erase_client`, and then only the rows of the client being erased.
- Nobody writes directly through the API. The service role may only read.

## What belongs in a label

A label describes what to do: "Help with a shower". It is free text about someone's care, it is copied to phones, and PowerSync holds it. So **never write in a label:** names, telephone numbers, key-safe codes, medicines or a diagnosis. The database cannot check this; the manager screens must say it.

## The current answer

A task can have several answers. To find the one that counts:

1. Leave out every answer that another answer corrects.
2. Of what is left, take the newest by `occurred_at` (then `received_at`, then `id`).

Step 1 comes first for a reason (decided by the user on 2026-12-21): a phone clock can be set back, and then a correction looks older than the mistake.

```sql
select r.*
  from public.visit_task_results r
 where r.visit_task_id = '<visit task id>'
   and not exists (select 1 from public.visit_task_results c where c.corrects = r.id)
 order by r.occurred_at desc, r.received_at desc, r.id desc
 limit 1;
```

In the database this rule lives in one place, the view `private.current_task_results` (migration 39). `read_visit` marks the answer that counts with `is_current`.

## Who can read what, through the API

| Who | `client_tasks` | `visit_tasks` | `visit_task_results` |
|---|---|---|---|
| Any active member, directly from the tables | nothing (permission denied) | the tasks of the visits assigned to them | only the answers they wrote |
| Active coordinator, manager, admin, through the functions | the whole agency (`read_client`) | the whole agency (`read_visit`) | the whole agency (`read_visit`) |
| Deactivated members, other agencies, platform staff, `anon` | nothing | nothing | nothing |

Since migration 41 managers read these tables only through the functions, and **each view is logged** (decided by the user on 2026-12-21, Spec 7.2): [manager-reads.md](manager-reads.md).

## Who can change tasks

An active coordinator or above, when the client's responsible person is them or anyone below them in the staff tree. The client may have any status.

| Function | What it does |
|---|---|
| `add_client_task(p_client_id, p_label, p_area, p_sort_order) returns uuid` | Adds a usual task, and puts it on the client's **open visits**. |
| `retire_client_task(p_task_id)` | Stops a usual task, and withdraws it from the client's open visits. Where it already has an answer, it stays. |
| `add_visit_task(p_visit_id, p_label, p_area, p_sort_order) returns uuid` | Adds a task to one visit only. |
| `withdraw_visit_task(p_visit_task_id)` | Withdraws one unanswered task from one visit. The usual task is not touched. |
| `add_visit(...)` | As before (see [visits.md](visits.md)), and copies the client's active usual tasks. |

**An open visit** is not cancelled, not checked out, and planned to end in the future. A visit that runs late is not reached by the first two functions; use the one-visit functions, which work until the check-out.

| Situation | Message |
|---|---|
| Not signed in | You must be signed in to change care tasks |
| Not a member / deactivated | You are not a member of an agency / Your access changed while this request was running |
| A carer | Your role cannot change care tasks |
| Unknown client, or outside your branch | You cannot change this client's tasks |
| Unknown task, or outside your branch | You cannot change this task |
| Unknown visit, or outside your branch | You cannot change this visit |
| No label / too long | A task needs a description / A task can be at most 200 characters long |
| Unknown area / bad order | Unknown care area / The order must be 0 or more |
| Done before | This task is already retired / This task is already withdrawn |
| One-visit change, too late | This visit is cancelled / This visit has ended |
| Withdrawing an answered task | This task already has an answer |

**A change reaches a phone only when it has signal.** Nothing alerts the carer. For anything urgent or unsafe, **phone the carer**.

Visits scheduled before migration 31 have no tasks. An open one gets those that are added later.

## The upload door: `public.submit_task_result`

```
submit_task_result(
  p_id uuid, p_agency_id uuid, p_membership_id uuid, p_visit_id uuid,
  p_visit_task_id uuid, p_outcome text, p_reason text,
  p_corrects uuid, p_occurred_at timestamptz
) returns jsonb
```

The only way a phone can send an answer. Signed-in users only. It gives the same `{"outcome": ..., "reason_code": ...}` as the other doors: `stored`, `duplicate`, `held` or `already_held`. The errors, the 4,096 bytes per record and the 500 held records per author are the same as for `submit_visit_event`: see [held-records.md](held-records.md).

**Care is never blocked.** An answer needs no check-in, and is stored for a cancelled visit and for a withdrawn task too.

| Code | When it is held | Plain words for the phone |
|---|---|---|
| `author_not_active` | The author is deactivated. | Your account was not active when this arrived. Your manager will decide. |
| `access_changed` | The author's access changed while it was being sent. | Your access changed while this was being sent. Your manager will decide. |
| `agency_contained` | The agency has no active member left. | Your agency's access is paused. This is kept safely. |
| `visit_not_assigned` | The visit is not the author's, or was not found. | This visit is not on your list. Your manager will decide. |
| `invalid_record` | Anything in the content is wrong (below). A bug in our app. | Something in this record was not right. Your manager will decide. |

**`invalid_record` means one of these:** no visit or task id; an unknown outcome or reason; "not done" without a reason, or "done" with one; no real time; an id that is already someone else's answer; a task that is not on that visit; a correction of nothing, of itself, of another task or of someone else's answer.

**When the visit is not known, only our own codes are kept.** An `outcome` or `reason` that is not one of the codes above is left out of the held record, which then says `text_removed: true`. There is no client to link it to, so an erasure could never find words about them. The ids, the time and every known code stay. With a known visit the answer is kept exactly as sent, and an erasure empties it. (Added after review, 2026-12-21.)

**The order of the checks:** the errors; already filed or held; the author's access; missing or wrong content; the visit; the id; the task; the correction. The locks are the same, in the same order, as for `submit_visit_event`.

**Accept and dismiss** work as for visit events, the rule for another branch's visit included. One extra message: "Accept the result it corrects first".

## What a phone receives

**`client_tasks` is never published** (guarded by `sync_guard_test.sql` S07). The other two are published whole: PowerSync sees every row of every agency, the labels included. This is on the list for the data-protection adviser.

| Stream | Phone table | Columns | Who gets which rows |
|---|---|---|---|
| `my_visit_tasks` | `visit_tasks` | 8: `id, agency_id, visit_id, label, area, sort_order, created_at, withdrawn_at` | the tasks of the member's own visits, cancelled visits and withdrawn tasks included |
| `my_visit_task_results` | `visit_task_results` | 11: `id, agency_id, visit_id, visit_task_id, membership_id, outcome, reason, corrects, occurred_at, received_at, late_entry` | the answers the member **wrote** |

- On the phone, ids and times should arrive as text, `sort_order` as a number and `late_entry` as 0 or 1 (to be confirmed in the proof below).
- PowerSync leaves out empty fields, so a task that stands shows no `withdrawn_at`.
- A deactivated member receives nothing.
- As with visits, nothing looks at the date yet: see "The window" in [visits.md](visits.md).

### For the screens (Task 18c)

- Send answers in the order they were made. A correction that arrives before its original is held.
- If the original is held, its correction will be held too.
- Show a withdrawn task as "No longer needed", also when it has an answer. Do not hide the answer.
- A task can appear after the carer checked in: `created_at` is later than the check-in.
- Use the rule in "The current answer" on the phone too, with the answers that still wait to upload.
- An accepted answer for a colleague's visit reaches its author **without** the visit and the task.
- The colleague whose visit it is does not receive that answer.
- When "Another reason" is chosen, ask for a note (once 18b exists).
- When the client is not there, tell the carer to call the office: it may be a welfare concern.
- The four outcomes, the errors and the reason codes are already known to `mobile/src/lib/powersync/upload-result.ts`. The upload code still has to send this table to its own door.

## Cancelling and erasing

- **A visit with any stored answer cannot be cancelled,** done or not done: "This visit has already started". An answer on the held shelf does not block it.
- **`private.erase_client`** deletes the client's answers, visit tasks and usual tasks, with their events and visits, and empties their held answers. The audit events stay: they never held a label. The procedure is in [clients.md](clients.md).
- **A phone that sends after an erasure:** the answer is held as `visit_not_assigned`, without a client. It holds ids and codes only.

## Audit events

`client_task.added`, `client_task.retired`, `visit_task.added` and `visit_task.withdrawn`: ids, the area code and a number of visits. **Never the label:** it can describe someone's health, and an append-only log cannot forget. An answer writes no audit event (it is itself a permanent record with an author and times); holding and deciding do. Details in [audit-events.md](audit-events.md).

## Hosted setup (the owner does this, after the pull request is merged)

**Not before the Task 14 server checks are done** (Tuesday 22 December 2026). Until then nothing touches hosted, and Carer A must not be used.

In this order. Deploying the streams first fails, because PowerSync cannot find the tables.

1. **Push,** from an up-to-date `main`, one command at a time: `npx supabase migration list --remote`, then `npx supabase db push --dry-run --remote` (it must list exactly migrations 30 to 34), then `npx supabase db push --remote`.
2. **PowerSync's database login,** in the SQL editor:

   ```sql
   grant select on public.visit_tasks, public.visit_task_results to powersync_role;
   ```

   Then check it. `client_tasks`, `clients` and `held_records` must stay closed:

   ```sql
   select t as table_name,
          has_table_privilege('powersync_role', 'public.' || t,
            'select,insert,update,delete,truncate,references,trigger')
          or has_any_column_privilege('powersync_role', 'public.' || t,
            'select,insert,update,references') as any_right,
          has_table_privilege('powersync_role', 'public.' || t, 'select') as may_read
     from unnest(array['client_tasks', 'clients', 'held_records',
                       'visit_task_results', 'visit_tasks']) t;
   ```

   Expected: `false`, `false` for the first three; `true`, `true` for the last two.
3. **Streams.** Paste `backend/powersync/sync-rules.yaml` into the PowerSync dashboard, validate, then deploy.
4. **Check that the phone still syncs:** send one note and wait for "Saved".

## Stream proof checklist

pgTAP cannot test what PowerSync sends. **Fake data only.** How to read the Sync Test, and how to run something as a signed-in person, is in [visits.md](visits.md) (Stream proof checklist): the SQL box runs only the first statement, and rows are read from the tables or from `ps_untyped`, not counted in `ps_oplog`.

### Two extra blocks for the SQL editor

**List the tasks and answers that are really there.** These numbers are the expected answers; do not trust old notes:

```sql
select m.full_name, v.id as visit_id, v.planned_start, v.cancelled_at is not null as cancelled,
       x.id as visit_task_id, x.label, x.withdrawn_at is not null as withdrawn,
       (select count(*) from public.visit_task_results r where r.visit_task_id = x.id) as answers
  from public.visits v
  join public.memberships m on m.agency_id = v.agency_id and m.id = v.assigned_member_id
  left join public.visit_tasks x on x.agency_id = v.agency_id and x.visit_id = v.id
 order by m.full_name, v.planned_start, x.sort_order, x.label;
```

**Send an answer as a carer** (change the email and the two ids):

```sql
begin;
select set_config('request.jwt.claims',
  json_build_object('sub', (select id from auth.users where email = 'carer.a@test.local'),
                    'role', 'authenticated')::text, true);
set local role authenticated;
select public.submit_task_result(gen_random_uuid(), m.agency_id, m.id,
         '<visit id>', '<visit task id>', 'done', null, null, now())
  from public.memberships m where m.user_id = (select auth.uid());
commit;
```

### Before the check

1. As Owner A, reactivate Carer 2 A.
2. As Owner A, add two usual tasks to Test Client A1: `select public.add_client_task('<client id>', 'Help with a shower', 'personal_cleansing_dressing', 1);` and `'Make breakfast', 'eating_drinking', 2`.
3. As Owner A, schedule one visit in the coming days with Test Client A1 for Carer A, and one for Carer 2 A.
4. In Agency B, as its owner: one client, one usual task and one coming visit for Carer B. (Test Client B1 was erased in the Task 17 tests; add another fake client if none is left.)
5. Run the list above.

### The check

Switch **Development tokens ON** (Development instance only), then connect in **Sync Test** as each user.

| User | `visit_tasks` | `visit_task_results` | Never present |
|---|---|---|---|
| Carer A | exactly the tasks of their own visits in the list, with only the 8 columns | none yet | `source_task_id`, `created_by`, `withdrawn_by`; a `client_tasks`, `clients` or `held_records` table; tasks of Carer 2 A's visits; anything of Agency B |
| Carer 2 A | exactly those of their own visits | none yet | tasks of Carer A's visits; anything of Agency B |
| Carer B | exactly those of their own visits | none yet | anything of Agency A |

### Live changes (stay connected; do not reconnect)

Connected as **Carer A** for steps 1 to 7:

1. **A new visit brings its tasks.** As Owner A, schedule another visit with Test Client A1 for Carer A: the visit and its 2 tasks arrive.
2. **A task for one visit arrives.** As Owner A: `select public.add_visit_task('<that visit id>', 'Bring in the bins', 'other', 9);`
3. **A withdrawn task stays.** As Owner A: `select public.withdraw_visit_task('<that visit task id>');` The task stays, now with `withdrawn_at`.
4. **Their own answer arrives.** Send an answer as Carer A: it appears with its columns, `late_entry` 0.
5. **A colleague's answer never arrives.** Send one as Carer 2 A for their own visit: nothing changes on Carer A's copy, also after a minute.
6. **A held answer does not arrive.** Send one as Carer A for Carer 2 A's visit: the answer says `held`, `visit_not_assigned`, and nothing arrives.
7. **An answered visit cannot be cancelled.** As Owner A, try to cancel the visit from step 4: "This visit has already started".
8. **Deactivation empties the copy.** Connect as Carer 2 A: their own answer from step 5 is there, and Carer A's is not. Stay connected and deactivate them as Owner A: everything is gone (0 buckets).
9. **Switch Development tokens OFF** and check that the page shows them off.

### What to do if it fails

Only if the Sync Test shows a leak: **stop**, and take the two tables out of the feed at once.

```sql
alter publication powersync drop table public.visit_tasks, public.visit_task_results;
revoke select on public.visit_tasks, public.visit_task_results from powersync_role;
```

Then deploy the previous `sync-rules.yaml` (without `my_visit_tasks` and `my_visit_task_results`), and follow the rest of "What to do if it fails" in [visits.md](visits.md). The permanent migration then updates S04, S12, S13 and B01.

### Answers recorded

**Run 1: 22 December 2026 (UTC), hosted `kharis-care-dev` (migrations 1 to 38), streams version 7 (Tasks 18 and 18b deployed together). Result: PASS.** Run together with the proof in [visit-notes.md](visit-notes.md).

- Hosted setup: the dry run listed exactly migrations 30 to 38; the push was clean. One grant for `visit_tasks`, `visit_task_results` and `visit_notes`; the check showed `false`, `false` for `client_tasks`, `clients`, `held_records` and `visit_event_extras`, and `true`, `true` for the three new tables. Step 4 (a phone note reaching Saved) is the first step of the phone checklist in `mobile/docs/tasks-and-notes.md`.
- Before the check: Test Client A1 got two usual tasks ("Help with a shower", "Make breakfast"); Carer A and Carer 2 A got one visit each, two days ahead; Agency B got a new Test Client B2 with one usual task ("Offer a drink") and a visit for Carer B. Older visits (made before tasks existed) have no tasks.
- First check: Carer A exactly the 2 tasks of their own visit, 8 columns, no `source_task_id`, `created_by` or `withdrawn_by`; the only views were `carer_client_details`, `sync_probe`, `visit_events`, `visit_tasks` and `visits`. Carer 2 A exactly the 2 tasks of their own visit. Carer B exactly 1 task, Agency B only. No answers yet for anyone.
- Live, without reconnecting, as Carer A: two new visits brought their 4 tasks (tasks 2 to 6, visits 5 to 7) (1); a task added to one visit arrived (2); withdrawn, it stayed with `withdrawn_at` (3); Carer A's own answer arrived with `late_entry` 0 (4); Carer 2 A's answer never arrived, the ops count unchanged (5); Carer A's answer on Carer 2 A's visit was held as `visit_not_assigned` and did not arrive (6); cancelling the answered visit was refused with "This visit has already started" (7).
- Carer 2 A: their own answer only; deactivated while connected, the copy went to 0 buckets and 0 ops (8). Repeated once, because the first deactivation ran while the Sync Test was still connected as Carer A (Carer A's copy was not affected). Carer 2 A was reactivated afterwards.
- Development tokens ON for the run and OFF afterwards.
- Tool note: PowerSync leaves out empty values, so the Sync Test view of an answer showed 9 of its 11 columns (`reason` and `corrects` were empty). The rules send all 11.
- Left on hosted (fake): Test Client A1's two usual tasks; 4 new Agency A visits (1 cancelled) and 1 withdrawn visit task; 2 answers and 1 held answer. Test Client B2 with its task and visit were erased on 23 Dec 2026 ("Start again from zero" before the Task 18c phone run). Agency B now holds Test Client B3 with six usual tasks, seven visits, and the answers, notes, events and 2 held records of that run (see mobile/docs/tasks-and-notes.md, section 11). Agency A also holds Test Client A3 (added 23 Dec 2026 for V37 and V38 of the Task 18c run) with three usual tasks, two visits, one check-in (mock position 0, 0), one answer and one note.

## Known gaps

- **The server-side window is now more urgent.** PowerSync allows 1,000 lookup results per user, added up over all streams. Every visit now counts twice (its client and its tasks), so a carer with 8 visits a day would reach it in about 2 months instead of 4, and their sync would stop with `PSYNC_S2305`. It must exist before the pilot. See [visits.md](visits.md).
- **A mistaken answer blocks cancelling,** as a mistaken check-in does. A correction does not lift it. Phase 2.
- **Deciding many held answers one by one.** A deactivated carer's day can be 80 records. Managers need an "accept all" in Phase 2.
- **A dismissed answer stays dismissed.** If a correction of it is held too, that correction can only be dismissed.
- **Nobody is told when tasks change.** No alert reaches the carer, and the phone sees the change only with signal.
- **No order rule for time:** an answer for a visit in the future, or long after it, is stored. No screen flags it yet.
- **Races are not tested.** Two connections at once are needed. The two-connection script must add: an answer against `cancel_visit`, `erase_client`, `retire_client_task`, `withdraw_visit_task` and `accept_held_record`; `add_client_task` against `add_visit` and against a check-out; a carer deactivated or promoted while sending; two members sending the same id at once.

## Tests

- `care_tasks_test.sql` (103): the three tables' protection, links and checks, the guards, and who sees what (directly and through the functions).
- `care_task_functions_test.sql` (62): the managers' functions and `add_visit`: who may call them, every refusal, which visits change, and the audit events (K03: never a label).
- `task_result_upload_test.sql` (69): the upload door, corrections and the current answer, every reason code and error, the limit of 500, accept, dismiss, and who may decide.
- `task_result_rules_test.sql` (29): cancelling, erasing, and a phone that sends afterwards.
- `care_tasks_isolation_test.sql` (5): the five new functions refuse to run outside READ COMMITTED.
- `sync_guard_test.sql` S04, S07, S12 and S13, and `sync_probe_test.sql` B01: what is published, and that `client_tasks` never is.
- `carer_attack_test.sql`: the rows of the three tables, F01 (24 functions) and F28 (no sending as a colleague).
