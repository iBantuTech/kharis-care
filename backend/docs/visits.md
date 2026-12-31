# Visits: the plan, what happened, who sees it, and what a carer's phone receives

Status: designed by the user and the planner for Task 16 (the plan) and Task 16b (visit events); decisions confirmed by the user on 2026-12-18. This is the source of truth for visits. Do not change a rule here without the user's agreement.

Built in migration 22 (`20261217223255_visits.sql`: the table), migration 23 (`20261217224737_visit_functions.sql`: the functions and erasure) migration 24 (`20261217230103_publish_visits.sql`: publishes visits) and migration 25 (`20261217234846_carer_client_details.sql`: the narrow copy of client details for phones, added in review). Task 16b added migration 26 (`20261218110607_visit_events.sql`: the events table), migration 27 (`20261218111736_submit_visit_event.sql`: the upload door and the held shelf), migration 28 (`20261218113949_visit_event_rules.sql`: cancelling and erasing) and migration 29 (`20261218120043_publish_visit_events.sql`). Task 18 changed `add_visit` (migration 31), the held limit of the upload door (migration 32), and `cancel_visit` and the erasure (migration 33). Task 18b added migration 35 (`20261221205247_visit_notes.sql`: the extras table, and a new unique key on `visit_events`), migration 36 (`20261221210407_visit_note_doors.sql`: the note door, accept and dismiss), migration 37 (`20261221210903_visit_note_erasure.sql`: the erasure, and the event door with three optional values, swapped and reopened in one transaction) and migration 38 (`20261221213440_publish_visit_notes.sql`: publishes `visit_notes`). Sync config: `backend/powersync/sync-rules.yaml`.

## Purpose

A visit row is the **plan**: which client, who goes, and when. What actually happened is recorded separately:

- Check-in and check-out are **visit events** (`public.visit_events`, below): permanent records that are never edited. Phase 2 designs corrections as records of their own.
- **Hours worked come from the events** (check-out time minus check-in time), not from the plan.
- **The tasks of a visit, and what the carer did about each,** are in [care-tasks.md](care-tasks.md).
- **Visit notes, and the extra facts of an event** (which phone, why no location, a faked location), are in [visit-notes.md](visit-notes.md).
- The visit row has **no status column** and nothing the phone updates.

Rows hold ids, times and codes only: never a name or free text.

## The table `public.visits`

| Column | Why it exists |
|---|---|
| `id` | Permanent visit id. Visit events point at it. |
| `agency_id` | The tenant wall. Every read filters on it. |
| `client_id` | Who the visit is for. Linked with `agency_id` to a client of the same agency. |
| `assigned_member_id` | Who does the visit. Linked with `agency_id` to a member of the same agency. |
| `planned_start`, `planned_end` | When it is planned. The end is after the start; at most 24 hours long. |
| `created_by` | Who scheduled it (a member of the same agency). |
| `created_at` | When it was scheduled. |
| `cancelled_at`, `cancelled_by`, `cancel_reason` | Empty until the visit is cancelled; then all three are set: when, who (a member of the same agency), and a reason code. |

**Keys and checks**

- Unique `(agency_id, id)`, so visit events can link with `(agency_id, visit_id)` and never point at another agency's visit.
- The client, the assignee, `created_by` and `cancelled_by` each use a composite key with `agency_id`.
- `planned_end > planned_start`, and `planned_end - planned_start <= 24 hours` (decided by the user on 2026-12-18: live-in care is assumed to be in shifts; raise the limit later if needed).
- The three cancel fields are all empty or all set.
- `cancel_reason` is one of `client_cancelled`, `client_unavailable` (hospital, away), `staff_unavailable`, `created_in_error`, `other`. There is no free-text reason.

**Indexes:** `(agency_id, assigned_member_id)` for "my visits" and the sync stream; `(agency_id, client_id)` for a client's visits and erasure; `(agency_id, planned_start)` for dashboard lists later.

**Left out on purpose:** a status column (progress comes from events), `updated_at` (nothing edits a visit except cancelling it), free-text reasons, geostamp and distance fields (Phase 2), a day field (see "The window"), and notes.

## What happened: `public.visit_events`

One row is one fact: this member checked in to (or out of) this visit, at this time, here. The phone makes it; nobody ever edits it.

| Column | Why it exists |
|---|---|
| `id` | Made on the phone, so sending an event twice can never create two. |
| `agency_id` | The tenant wall. |
| `visit_id` | Which visit. Linked with `agency_id`, so never another agency's visit. |
| `membership_id` | The author: the member whose phone made it. Linked with `agency_id`. |
| `kind` | `check_in` or `check_out`. |
| `occurred_at` | When it happened, by the **phone's** clock. |
| `received_at` | When the **server** first received it (for a late entry: when it was held). Trust this one for ordering: phone clocks drift. |
| `latitude`, `longitude` | The raw location, to 6 decimals. Empty when there is none. |
| `accuracy_m` | How exact it is, in metres. Empty when the phone does not say. |
| `location_unavailable` | True exactly when there is no location. |
| `late_entry` | True only when someone above the author filed it from the held shelf. |

**Rules**

- **One check-in and one check-out per visit.** A second one is held (`already_recorded`), never lost.
- **The order is not checked.** A check-out without a check-in is stored: an order rule would fail carers who are offline.
- **An event for a cancelled visit is stored.** The care happened.
- Latitude is -90 to 90, longitude -180 to 180, accuracy 0 or more. The time must be a real moment, not "infinity".
- **Append-only on every path**, the SQL editor and the service role included: "Visit events cannot be changed or deleted". The one exception is `private.erase_client`, which names the client in a setting that lasts only for its own transaction (`kharis.erasing_client`); then only the events of that client's visits can go.
- **Storing an event writes no audit event:** it is itself a permanent record with an author and times. Holding and deciding are audited (see [held-records.md](held-records.md)).

**Left out on purpose:** `client_id` (the visit gives it), free text, a status, and distance or mismatch columns (Phase 2).

**Who can read events through the API**

| Who | Reads |
|---|---|
| Any active member, directly from the table | only the events they wrote (since migration 41 for coordinators and above too) |
| Active coordinator, manager, admin, through `read_visit` | every event of the agency, a deactivated author's included. Each view is logged: [manager-reads.md](manager-reads.md) |
| Deactivated members, other agencies, platform staff, `anon` | nothing |
| Service role | everything (read only) |

## The upload door: `public.submit_visit_event`

```
submit_visit_event(
  p_id uuid, p_agency_id uuid, p_membership_id uuid, p_visit_id uuid,
  p_kind text, p_occurred_at timestamptz,
  p_latitude numeric, p_longitude numeric, p_accuracy_m numeric,
  p_location_unavailable boolean,
  p_device_id uuid default null,       -- new in migration 37
  p_location_reason text default null, -- new in migration 37
  p_is_mock boolean default null       -- new in migration 37
) returns jsonb
```

**The three optional values (Task 18b).** Older builds send 10 values; those calls work exactly as before and store no extras. The values are cleaned, never a reason to hold: an unknown reason becomes `other`, a reason sent with a location is dropped. They are stored in `visit_event_extras`, which is never published. Details in [visit-notes.md](visit-notes.md).

The only way a phone can send an event. Signed-in users only. It answers like `submit_probe_note`: `{"outcome": ..., "reason_code": ...}` with `stored`, `duplicate`, `held` or `already_held`. What each outcome means for the phone is in [held-records.md](held-records.md).

### Reason codes, and the words for the phone

| Code | When | Plain words |
|---|---|---|
| `author_not_active` | The author is deactivated. | Your account was not active when this arrived. Your manager will decide. |
| `access_changed` | The author's access changed while it was being sent. | Your access changed while this was being sent. Your manager will decide. |
| `agency_contained` | The agency has no active member left. | Your agency's access is paused. This is kept safely. |
| `visit_not_assigned` | The visit is not the author's, or was not found. | This visit is not on your list. Your manager will decide. |
| `already_recorded` | The visit already has an event of this kind. | This visit already has a check-in (or check-out). Your manager will decide. |
| `invalid_record` | A missing visit id, unknown kind, bad time, bad location, or an id used by someone else's event. A bug in our app. | Something in this record was not right. Your manager will decide. |

- **One code for "not yours" and "not found",** another agency's visit included, so the answer does not say whether a visit exists. Another agency's visit can never be told from an unknown one. One small gap remains inside an agency: see "Known gaps".
- **An event with no known visit is held without its location** (decided by the user on 2026-12-18). There is no client to link it to, so an erasure could never find it, and it may be an erased client's home. Who, when and which visit are kept, with `location_removed: true`. Since migration 32 a `kind` that is not one of our two codes is left out for the same reason, with `text_removed: true`. It can only be dismissed.

### The order of the checks

1. Signed in, READ COMMITTED, and the refusals that raise an error.
2. The author lock; then already filed (`duplicate`) or already on the shelf (`already_held`).
3. The write fence: an active non-carer takes the agency lock, then the author is re-read and held. Not active or changed: held.
4. The visit's client, then the visit, are locked.
5. Bad content, then not the author's visit, then an id already used, then a second event of the same kind: held.
6. Stored.

The errors and the size limit (4,096 bytes) are the same as for `submit_probe_note`. The limit is **500 held records per author** since migration 32 (it was 100), all kinds counted together; `submit_probe_note` stays at 100. See [held-records.md](held-records.md). When it raises an error, the phone must keep its copy.

**For the app (Task 17):** some phones report a negative accuracy when they have no real location. Send those as `location_unavailable`.

## The author and the visit can differ

An accepted event stays the **author's**, even when the visit is a colleague's (they covered it). Accepting one for a colleague's visit also needs the client's branch: the person must be above the author **and** be the client's responsible person or above them (decided by the user on 2026-12-18). Otherwise one branch could fill another branch's visit and stop it from being cancelled. Details in [held-records.md](held-records.md). The author's phone then receives the event **without the visit**; the colleague's phone receives the visit without the event. The screens must cope with both. Coordinators see everything.

## Rules for the plan

- **Who may be assigned:** any active member in the scheduler's branch, **themselves included** (small agencies have coordinators who do visits).
- **Which clients:** only an `active` client gets a new visit ("on hold" and "discharged" get none). Changing a client's status later does not touch its existing visits (Phase 2 decides that).
- **Past times are allowed:** a coordinator can enter a cover visit after the fact (decided by the user on 2026-12-18).
- **Only a first cancellation may change a visit, on every path** (the trigger `visits_guard`, which also holds for the SQL editor and the service role). The plan (client, assignee, times, who scheduled it and when) never changes, and a cancelled visit never changes again: "A visit's plan cannot be changed", "A cancelled visit cannot be changed". Phase 2 relaxes this in a new migration when rota changes are built. The guard does not block a delete, so `erase_client` can remove a client's visits.

## A deactivated member's visits

They **stay assigned**. Deactivating a member does not cancel or move their visits (decided by the user on 2026-12-18; Phase 2 builds the reassign screens).

- `deactivate_member` is not changed and no commit-time rule is needed: nothing else can change who is assigned, and `add_visit` refuses an inactive assignee.
- The deactivated member sees nothing and receives nothing. A coordinator still sees the visits and can cancel them.
- If the member is reactivated, they see their visits again.
- **How a coordinator finds them** (the "flag" is this query; no column, no view). In the SQL editor, or later on the dashboard:

  ```sql
  select v.id, v.client_id, v.assigned_member_id, v.planned_start
    from public.visits v
    join public.memberships m on m.agency_id = v.agency_id and m.id = v.assigned_member_id
   where v.agency_id = '<agency id>'
     and v.cancelled_at is null
     and v.planned_start > now()
     and m.status <> 'active'
   order by v.planned_start;
  ```

Tests prove: the visits are unchanged and not cancelled after `deactivate_member`; the coordinator still sees them; the deactivated carer sees none; they can still be cancelled; `add_visit` refuses a deactivated assignee; after `reactivate_member` the carer sees them again.

## Who can change visits

Signed-in staff change visits only through two functions. Nobody can insert, update or delete the table directly through the API. Both follow the write-fencing pattern in `CLAUDE.md`, need READ COMMITTED, have no privileged path (a caller with no sign-in is refused), and write one audit event in the same transaction. Refused calls write none.

**The branch rule** (the same as for clients): you may act on a visit when the client's responsible person is you or anyone below you in the staff tree.

### `add_visit(p_client_id uuid, p_assigned_member_id uuid, p_planned_start timestamptz, p_planned_end timestamptz) returns uuid`

An active coordinator or above schedules a visit and gets its id back. Since migration 31 it also copies the client's active usual tasks onto the visit, in the same transaction; a client without usual tasks gets a visit without tasks. See [care-tasks.md](care-tasks.md). Messages, in the order they are checked:

| Situation | Message |
|---|---|
| Not signed in | You must be signed in to schedule a visit |
| No client / no assignee / no times | A client is required / Someone must be assigned to the visit / A start and end time are required |
| End not after start | A visit must end after it starts |
| Longer than 24 hours | A visit can be at most 24 hours long |
| Not READ COMMITTED | This request must run under READ COMMITTED, not … |
| Not a member (platform staff included) | You are not a member of an agency |
| Deactivated caller | Your access changed while this request was running |
| A carer | Your role cannot schedule visits |
| Unknown client, another agency's, or outside your branch | You cannot schedule visits for this client |
| Client on hold or discharged | Visits can only be scheduled for an active client |
| Assignee unknown, of another agency, or not you or below you | That person is not in your branch |
| Assignee not active | That person is not active, so they cannot be given a visit |

### `cancel_visit(p_visit_id uuid, p_reason text) returns void`

The client's responsible person, or anyone above them, cancels a visit once with a reason code. It works whatever the assignee's status.

| Situation | Message |
|---|---|
| Not signed in | You must be signed in to cancel a visit |
| Missing or unknown reason | Unknown cancel reason |
| Not a member / deactivated | You are not a member of an agency / Your access changed while this request was running |
| A carer (even on their own visit); unknown visit, another agency's, or outside your branch | You cannot change this visit |
| Already cancelled | This visit is already cancelled |
| It has any event (a check-in or a check-out), or any answer to a task, done or not done | This visit has already started |

An event or an answer still on the held shelf does not block cancelling, and can be accepted afterwards.

**A note does not block it** (Task 18b, owner 2026-12-21): a note does not prove care happened. See [visit-notes.md](visit-notes.md).

Rota screens and changing a visit's times or carer come in Phase 2. Until then, a wrong visit is cancelled (`created_in_error`) and scheduled again. Run the functions from the SQL editor as the scheduler's signed-in identity (see "Running a function as someone" below).

## Who can read visits through the API

| Who | Reads |
|---|---|
| Any active member, directly from the table | the visits assigned to them only, cancelled ones included (since migration 41 for coordinators and above too) |
| Active coordinator, manager, admin, through `list_visits` and `read_visit` | every visit of the agency. Each view is logged: [manager-reads.md](manager-reads.md) |
| Deactivated members, other agencies, platform staff, `anon` | nothing |
| Service role | everything (read only: no insert, update, delete or truncate) |

## What a phone receives

The phone reads from PowerSync, not the API, so the filter lives in the `powersync` publication and in `backend/powersync/sync-rules.yaml`.

**The publication** adds `visits` (migration 24; all columns: ids, times and codes), **`carer_client_details`** (migration 25) and `visit_events` (migration 29; all columns, the raw location included). **`clients` itself is never published** (guarded by `sync_guard_test.sql` S07). Migration 34 adds `visit_tasks` and `visit_task_results`, with the streams `my_visit_tasks` and `my_visit_task_results`: see [care-tasks.md](care-tasks.md). Migration 38 adds `visit_notes`, with the stream `my_visit_notes`; `visit_event_extras` is never published: see [visit-notes.md](visit-notes.md).

**Why a separate table:** PowerSync's first copy of a published table runs `SELECT *` and ignores a publication column list. This was found in the review of Task 16 by reading PowerSync's source code. So the client columns a phone may receive live in their own narrow table, and PowerSync never reads `clients`, whatever query it runs.

**How the copy works** (migration 25):

- A trigger on `clients` writes the copy whenever a client is added or one of the copied columns changes, on every path (the functions, the service role and the SQL editor). Status and responsible-person changes do not touch it.
- A guard refuses every other insert or update, `postgres` included: "Carer client details are written only by the copy from clients". A delete is allowed, so erasure works.
- Nobody reads or writes it through the API: no rights for `anon` or `authenticated`, row-level security on with no policy. The service role may read only.
- A client cannot be deleted directly while its copy exists (no cascade); `erase_client` deletes the copy first.
- Guarded by `sync_guard_test.sql` (S04, S08, S09), `sync_probe_test.sql` (B01) and `carer_client_details_test.sql`. A new column needs a migration, and S08 fails until the owner decides.

**The columns copied to `carer_client_details`** (approved by the user column by column on 2026-12-18):

| Column | What it is | Sent to a carer's phone | Why |
|---|---|---|---|
| `client_id` | client id (sent as `id`) | yes | the link from visits |
| `agency_id` | tenant | yes | the tenant wall on the phone |
| `display_name` | name | yes | the carer must know who they visit |
| `preferred_name` | what they like to be called | yes | how to greet them |
| `date_of_birth` | identity | yes | identity check (medicines later); review at the checkpoint |
| `address_line1`, `address_line2`, `town`, `postcode` | address | yes | where to go |
| `latitude`, `longitude` | the geostamp point | yes | an offline distance warning later (never blocks care) |
| `status` | active, on hold, discharged | **no** (not in the copy) | management field |
| `responsible_member_id` | the coordinator answerable | **no** (not in the copy) | management field; a carer cannot use a membership id |
| `created_at`, `updated_at` | housekeeping | **no** (not in the copy) | not needed |

**The streams** (all switched on automatically for every signed-in user, and only while their membership is active):

- `my_visits`: their own visits, **cancelled ones included**: `id, agency_id, client_id, assigned_member_id, planned_start, planned_end, cancelled_at`. The phone shows "Cancelled" when `cancelled_at` is set. The cancel reason is not sent.
- `my_visit_events`: the events they **wrote**, all 12 columns, whoever the visit belongs to.
- `my_visit_clients`: the 11 approved client columns from `carer_client_details` (on the phone a table of the same name, with `id` = the client id), for the clients of their visits.
- `my_sync_probe`: unchanged (throwaway, removed after G1).

**Cancelling a visit no longer removes the client from the phone** (decided by the user on 2026-12-18, so a carer can see whose visit was cancelled). Until the server-side window exists, a client stays on the phone as long as the carer has any visit with them, past or cancelled. Acceptable only with fake data.

**On the phone the types change** (confirmed in the proof, Run 2): ids, times, `latitude`, `longitude` and `accuracy_m` arrive as text, `location_unavailable` and `late_entry` as 0 or 1.

**Who receives what**

- A carer: their own visits, those visits' clients (11 columns), and the events they wrote. Never another carer's visits or events, another agency's data, or a client they have no visit with.
- Coordinators and above: the same streams, so only visits assigned to themselves and events they wrote. Nothing agency-wide: managers use the web, through the logged functions in [manager-reads.md](manager-reads.md).
- A deactivated member: nothing.
- **Carers have no API read of `clients`** (decided in Task 16), nor of `carer_client_details`: the stream is the only door, and it sends only the approved columns. `carer_attack_test.sql` refuses everyone on `clients` (since migration 41) and on `carer_client_details`.
- PowerSync's service itself sees every row of the published tables (all agencies): `visits`, `visit_events` (every check-in's time and location) and the 11-column copies in `carer_client_details`, never `clients`. This is on the list for the data-protection adviser. Each user receives only what their streams select.

## The window: how far back and ahead

**The owner's rule (2026-12-18):** a carer's phone shows visits for the **next 7 days and the last 2 days**. Older history (for example "my hours last month") is read **online** through the API, which already lets a carer read their own visits.

- **Today every own visit and every own event is sent**, past, future and cancelled. Sync streams cannot read the clock, so a server-side window needs a stored day on each visit and a small nightly job that moves the window. That is its own small task.
- **Until then the app screens apply the rule** (Task 17).
- **The server-side window must come before the pilot.** PowerSync limits each user to 1,000 lookup results by default, added up over all streams, and every visit counts, past and cancelled ones included (our reading of the docs). Since Task 18 a visit counts twice, once for its client and once for its tasks. A carer doing 8 visits a day would reach the limit in about 2 months (about 4 before Task 18), and their sync would stop with `PSYNC_S2305`. It also keeps old clients' details off phones.
- **The window must cover visits, cancelled visits, events, tasks, answers and clients alike.**

## CHECKPOINT before real data

**Before any real data and before the pilot**, after the encrypted local database (block 3c) and the adviser sign-offs, review again, column by column:

- the columns of `carer_client_details` (in particular `date_of_birth`);
- every column of every published table, `memberships.full_name` included (an open item since Task 9);
- the event locations in `visit_events`, and that PowerSync holds them for every agency;
- the task labels in `visit_tasks`: free text about someone's care, which PowerSync holds for every agency (what may be in a label is in [care-tasks.md](care-tasks.md));
- the note text in `visit_notes`, which PowerSync holds for every agency, and the phone install id in `visit_event_extras` (see [visit-notes.md](visit-notes.md));
- that the server-side window exists and covers cancelled visits, events, tasks, answers, notes and clients.

Whether any of this may be held on a phone is for the data-protection adviser, not this document.

**Client details are a separate task:** the owner wants contact details, next of kin, allergies and notes for each client. They need their own design (next of kin as its own table, allergies with the care plan and its audit, rules for notes), with a carer yes or no for every field. **Allergies must reach the carer.** Each new column or table is a publication decision.

## Erasure

`private.erase_client` deletes, in this order: the answers to the tasks of the client's visits and then those tasks (migration 33), the extras of the visits' events (migration 37), the events of the visits (migration 28), the visits' notes (migration 37), the visits, cancelled ones included (migration 23), the client's usual tasks (migration 33), the client's copy in `carer_client_details` (migration 25), and then the client. Held events, answers and notes of that client are emptied, not deleted (see [held-records.md](held-records.md)). The `visit.added` and `visit.cancelled` audit events stay: they hold ids and codes only, like `client.erased`. See [clients.md](clients.md).

**A phone that sends after the erasure:** the visit no longer exists. A new, valid event from an active author is held as `visit_not_assigned`; from a deactivated author as `author_not_active`. Either way it is held without its location. An event that was **already held** before the erasure and is sent again gets `already_held` with its old reason, and nothing new is kept.

## Audit events

| Action | Subject | `details` (ids and codes only) | Written by |
|---|---|---|---|
| `visit.added` | visit | `client` (client id), `assigned` (membership id). No times. | `add_visit` |
| `visit.cancelled` | visit | `reason` (the code) | `cancel_visit` |

Details in [audit-events.md](audit-events.md).

## Running a function as someone (SQL editor)

Since Task 19b a manager can add a visit on the web ([web/docs/manager-screens.md](../../web/docs/manager-screens.md), which also has a block that cancels a visit added twice). Cancelling has no screen yet. To run `add_visit` or `cancel_visit` by hand, use the SQL editor as the scheduler's signed-in identity (their user id from Authentication > Users):

```sql
begin;
select set_config('request.jwt.claims',
  json_build_object('sub', '<their user id>', 'role', 'authenticated')::text, true);
set local role authenticated;
select public.add_visit('<client id>', '<assignee membership id>',
                        '2027-01-20 09:00+00', '2027-01-20 10:00+00');
commit;
```

For a cancellation, use `select public.cancel_visit('<visit id>', 'client_cancelled');` in place of the `add_visit` line. The same block runs `add_member` and `add_client`.

**Look up ids before `set local role authenticated`,** or write them in by hand. After that line the block reads as that person, and since migration 41 a manager reads no clients and only their own visits directly. `mobile/docs/visit-screens.md` has an example.

## Hosted setup for Task 16b (done on 18 December 2026)

**For the next push, do not follow these steps.** For migrations 39 to 41, use "Hosted setup" in [manager-reads.md](manager-reads.md). For an older push it was "Hosted setup" in [visit-notes.md](visit-notes.md): migrations 30 to 38 if Task 18's push has not happened yet, then access to the two task tables ([care-tasks.md](care-tasks.md)) and to `visit_notes`, then the streams. The current `sync-rules.yaml` also reads those tables, so deploying it before that access is given fails. The steps below are kept as the record of Task 16b.

In this order. Deploying the streams first fails, because PowerSync cannot find the table. Tables from Task 16 are already set up.

1. **Push.** `npx supabase migration list --remote`, then `npx supabase db push --dry-run --remote` (it must list exactly migrations 26 to 29), then `npx supabase db push --remote`.
2. **PowerSync's database login.** In the SQL editor:

   ```sql
   grant select on public.visit_events to powersync_role;
   ```

   `powersync_role` never gets any right on `clients` or `held_records`. Check it:

   ```sql
   select has_table_privilege('powersync_role', 'public.clients',
            'select,insert,update,delete,truncate,references,trigger')
          or has_any_column_privilege('powersync_role', 'public.clients',
            'select,insert,update,references') as clients_any,
          has_table_privilege('powersync_role', 'public.held_records',
            'select,insert,update,delete,truncate,references,trigger')
          or has_any_column_privilege('powersync_role', 'public.held_records',
            'select,insert,update,references') as held_any,
          has_table_privilege('powersync_role', 'public.visits', 'select') as visits,
          has_table_privilege('powersync_role', 'public.visit_events', 'select') as events,
          has_table_privilege('powersync_role', 'public.carer_client_details', 'select') as details;
   ```

   Expected: `false`, `false`, `true`, `true`, `true`.
3. **Streams.** Paste `backend/powersync/sync-rules.yaml` into the PowerSync dashboard (Sync Streams editor), validate, then deploy.

## Stream proof checklist (after the hosted setup)

pgTAP cannot test what PowerSync sends. This is checked by hand in the PowerSync dashboard. **Fake data only**, emails ending `@test.local`. The logins `owner.a`, `carer.a`, `carer2.a` and `carer.b`, the clients and the visits from Task 16 are already there.

### Two blocks for the SQL editor

**Run something as Owner A** (put one call in place of the last `select`):

```sql
begin;
select set_config('request.jwt.claims',
  json_build_object('sub', (select id from auth.users where email = 'owner.a@test.local'),
                    'role', 'authenticated')::text, true);
set local role authenticated;
select public.reactivate_member('<membership id>');
commit;
```

**Send a check-in as a carer** (change the email and the visit id):

```sql
begin;
select set_config('request.jwt.claims',
  json_build_object('sub', (select id from auth.users where email = 'carer.a@test.local'),
                    'role', 'authenticated')::text, true);
set local role authenticated;
select public.submit_visit_event(gen_random_uuid(), m.agency_id, m.id, '<visit id>',
         'check_in', now(), 51.500000, -0.120000, 12, false)
  from public.memberships m where m.user_id = (select auth.uid());
commit;
```

### Before the check

This is the check for visits and events; the one for tasks and answers is in [care-tasks.md](care-tasks.md). Test Client B1 (Agency B) was erased from hosted in the Task 17 tests, so step 2 sets up a new client and visit for Carer B. The recorded runs below name what was there at the time.

1. As Owner A, reactivate Carer 2 A (deactivated at the end of the Task 16 proof).
2. As Owner A, add a second fake client. It prints the new client id:

   ```sql
   select public.add_client('Test Client A2', null, '1940-01-01', '2 Fake Street', null,
            'Faketown', 'ZZ1 1ZZ', null, null,
            (select m.id from public.memberships m where m.user_id = (select auth.uid())));
   ```

   Then make sure of these visits, all **not cancelled and with no event** (use `add_visit` as Owner A):
   - Carer A: one with Test Client A1, and **exactly one** with Test Client A2.
   - Carer 2 A: one with Test Client A1.
   - Carer B, **as the owner of Agency B**: one with a fake client of Agency B. If there is no such client, add one first with `add_client`. Without this visit Carer B receives no client at all.
3. List what is really there. **These numbers are the expected answers;** do not trust old notes:

   ```sql
   select m.full_name, m.id as membership_id, v.id as visit_id, v.client_id, v.planned_start,
          v.cancelled_at is not null as cancelled,
          (select count(*) from public.visit_events e where e.visit_id = v.id) as events
     from public.visits v
     join public.memberships m on m.agency_id = v.agency_id and m.id = v.assigned_member_id
    order by m.full_name, v.planned_start;
   ```

### The check

1. In the PowerSync dashboard, Client Auth: switch **Development tokens ON** (Development instance only; fake data only).
2. Open **Sync Test**, enter a user id (from Authentication > Users), and connect. Do this for each user below.

| User | `visits` | `carer_client_details` | `visit_events` | Never present |
|---|---|---|---|---|
| Carer A | exactly their visits in the list, **cancelled ones included**, with only 7 columns: `id, agency_id, client_id, assigned_member_id, planned_start, planned_end, cancelled_at` | the clients of those visits (11 columns) | none yet | `cancelled_by`, `cancel_reason`; any `memberships`, `clients` or `held_records` row; Carer 2 A's visits; anything of Agency B |
| Carer 2 A | exactly theirs, cancelled ones included | the clients of those visits | none yet | Carer A's visits; anything of Agency B |
| Carer B | exactly theirs | only Agency B's client | none yet | anything of Agency A |

PowerSync leaves out empty fields, so an uncancelled visit shows no `cancelled_at`.

**Reading the Sync Test:**

- Its SQL box runs only the **first** statement: one query per run.
- Read current rows with `select * from visits;` (or `visit_events`, `carer_client_details`). If a table is missing from the list, use `select type, id, data from ps_untyped;`.
- **Never count rows in `ps_oplog`:** it holds one record per bucket, so a row in two buckets shows twice. One exception: `visit_events` comes only through `my_visit_events`, so each event is there once. In Run 2 the events showed neither in the list nor in `ps_untyped`, and this worked: `select row_id, data from ps_oplog where row_type = 'visit_events';`.
- Tables that arrive later can lag: wait a moment and run the query again.

### Live changes (stay connected; do not reconnect)

Stay connected as **Carer A** for steps 1 to 5. Step 6 changes to Carer 2 A.

1. **Own event arrives.** Connected as Carer A, send a check-in as Carer A on their visit with Test Client A1: it appears in `visit_events` with the 12 columns (`late_entry` 0, `location_unavailable` 0).
2. **A colleague's event never arrives.** Still connected as Carer A, send a check-in as Carer 2 A on their own visit: nothing changes on Carer A's copy, also after a minute.
3. **A cancelled visit stays, and so does its client.** As Owner A, `cancel_visit` Carer A's only visit with Test Client A2: the visit stays on Carer A's copy, now with `cancelled_at`, and Test Client A2 stays too. No other visit keeps that client there, so this proves the rule.
4. **A started visit cannot be cancelled.** As Owner A, try to cancel the visit from step 1: "This visit has already started", and nothing changes.
5. **A held event does not arrive.** Send a second check-in as Carer A for the visit from step 1: nothing arrives. `select status, reason_code from public.held_records where target_table = 'visit_events';` in the SQL editor shows it as `held`, `already_recorded`.
6. **The colleague's own copy, and deactivation empties it.** Connect as Carer 2 A: their event from step 2 is there, and Carer A's is not. Stay connected and deactivate them as Owner A: visits, events and clients are all gone (0 buckets). Step 2 made sure there was an event to lose.
7. **Switch Development tokens OFF** and check that the page shows them off.

### What to do if it fails

**Only after the hosted setup, and only if the Sync Test shows a leak:** an excluded column, another user's row or another agency's row. (Before the push, these tables do not exist on hosted and the statements below fail harmlessly.) Then **stop** and contain it in this order. **Once migration 34 is on hosted, take out the task tables as well:** their statements are in [care-tasks.md](care-tasks.md) ("What to do if it fails").

1. **Stop the feed at the source, at once** (the owner, in the SQL editor):

   ```sql
   alter publication powersync drop table public.visits, public.visit_events, public.carer_client_details;
   revoke select on public.visits, public.visit_events, public.carer_client_details from powersync_role;
   ```

   Revoking alone is **not** enough: an established replication feed keeps carrying changes of every table in the publication. Removing the tables from the publication is what stops it. Verify with the publication query in [sync-probe.md](sync-probe.md): `powersync` must show only `memberships` and `sync_probe` (when the task tables were taken out too). This is an emergency step: hosted now differs from the migrations until step 4.
2. **If everything must stop at once,** also stop the PowerSync instance in its dashboard.
3. **Stop the phones:** paste the previous `sync-rules.yaml` (without `my_visits`, `my_visit_events` and `my_visit_clients`, nor `my_visit_tasks` and `my_visit_task_results`) into the dashboard and deploy it.
4. **Make it permanent:** a new migration, with the planner, that removes the same tables from the publication and applies cleanly whether or not step 1 already ran; it updates S04, S09 to S13 and B01.
5. **What none of this proves:** that copies PowerSync already received were cleared. The data is fake; if it must be cleared from PowerSync's storage, ask PowerSync how.

### Expected answers recorded

**Run 2: 18 December 2026 (UTC), hosted `kharis-care-dev` (migrations 1 to 29), streams version 6 (Task 16b: visit events and cancelled visits). Result: PASS.**

- Hosted setup: push of migrations 26 to 29 clean; `powersync_role` check `false`, `false`, `true`, `true`, `true`; publication = carer_client_details, memberships, sync_probe, visit_events, visits; existing notes still sync (a note reached Saved).
- First check: Carer A 4 visits (1 cancelled) and 2 clients; Carer 2 A 2 visits (1 cancelled) and 1 client; Carer B 1 visit and 1 client, Agency B only. Visits with 7 columns, clients with 11. No events yet, and no memberships, clients or held_records table.
- Live, without reconnecting: Carer A's own check-in arrived with exactly the 12 columns (1); Carer 2 A's did not reach Carer A (2); a cancelled visit stayed with `cancelled_at`, and so did its client, who had no other visit (3); the started visit could not be cancelled (4); a second check-in was held as `already_recorded` and did not arrive (5).
- Carer 2 A: their own event only, 3 buckets; after the deactivation 0 buckets (6). Repeated once, because the first time they were already deactivated before their copy was looked at.
- Development tokens ON for the run and OFF afterwards.
- Types as expected: ids, times, location and accuracy as text, the two yes/no fields as 0.
- Left on hosted (fake): Test Client A2, 7 visits (3 cancelled), 2 visit events, 1 held visit event, Carer 2 A deactivated.

**Run 1: 18 December 2026, hosted `kharis-care-dev` (migrations 1 to 25), streams version 5 (Task 16: cancelled visits were not sent then). Result: PASS.**

- Hosted setup: push of migrations 22 to 25 clean; `powersync_role` check `false`, `true`, `true`; publication = carer_client_details, memberships, sync_probe, visits; existing notes still sync (S9 note reached Saved).
- Carer A: exactly 2 visits, 6 columns; 1 client. The client columns end at `longitude`; empty fields (`preferred_name`, `address_line2`) are left out by PowerSync. No `status`, `responsible_member_id`, `created_at`, `updated_at`, no memberships or clients table.
- Carer 2 A: exactly 1 visit, the same client. A mistyped user id (one character short) received nothing.
- Carer B: only Agency B's visit and client.
- Live, without reconnecting: an added visit arrived (1); a cancelled visit left (2); cancelling Carer 2 A's only visit removed the client for them while Carer A kept it (3, seen on a fresh connection); a new visit brought the visit and the client back (4); deactivating Carer 2 A emptied their copy to 0 buckets (5).
- Development tokens switched ON for the run and OFF afterwards.
- Tool notes: the Sync Test SQL box runs only the first statement. Views for tables that arrive later may not appear in the list; then read the current rows with `select type, id, data from ps_untyped;` (or `ps_data__<table>` when it exists). `ps_oplog` is PowerSync's per-bucket record, not the current table: a row in two buckets appears twice, so do not count rows there. Live changes 4 and 5 were read from `ps_oplog`; each table was in one bucket, so those results stand.

## Known gaps

- **A held event shows whether its location was removed.** Someone who already knows the id of a colleague's visit, in their own agency, could tell from their own held record that the visit exists. Ids are random, and the record no longer shows the client. The content stays readable because managers need it to decide.
- **A check-in made by mistake cannot be undone,** and its visit can no longer be cancelled. Corrections of check-ins and check-outs come in Phase 2; they need a design, because a visit takes only one of each today.
- **A mistaken answer to a task can be corrected** by its author, with a new answer. The first answer stays recorded and still stops the visit from being cancelled, as the correction does. See [care-tasks.md](care-tasks.md).
- **Races are not tested.** Two connections at once are needed. The two-connection script must cover: a check-in against `cancel_visit`, against `erase_client` and against `accept_held_record`; a carer deactivated or promoted while sending; `add_visit` and `cancel_visit` against each other. The races with tasks and answers are listed in [care-tasks.md](care-tasks.md).
- **Flags for Phase 2 (nothing shows these yet):** a check-out without a check-in, an event on a cancelled visit, a late entry, and a phone clock far from `received_at`.
- **Someone with nobody above them** (the owner) cannot have their own held events decided; see [held-records.md](held-records.md).

## Not built yet

- The phone screens for tasks: Task 18c. (The visit screens were built in Task 17: `mobile/docs/visit-screens.md`.)
- Visit notes in the carer's own words, and which phone sent an event: built in Task 18b, see [visit-notes.md](visit-notes.md). Their phone screens: Task 18c.
- Rota screens, changing a visit's times or carer, corrections, geostamp and distance: Phase 2.
- The server-side window (day field and nightly job): before the pilot.
- Client details (contacts, next of kin, allergies, notes): a separate planner task.
- What happens to existing visits when a client goes on hold or is discharged: Phase 2.

## Tests

- `visits_test.sql` (55): the table's protection, links and checks, the guard, who sees what (directly and through `list_visits`), and a deactivated member's visits.
- `visit_functions_test.sql` (57): `add_visit` and `cancel_visit` for each role, every refusal, the audit events (K05: the exact shape of every visit event; K06: no text), erasure with visits, and the grants.
- `visits_isolation_test.sql` (2): both functions refuse to run outside READ COMMITTED.
- `carer_client_details_test.sql` (24): the copy's protection, that it follows its client on every path, the guard, no API read for anyone, erasure, and the keys.
- `visit_events_test.sql` (57): the events table's protection, links and checks, the append-only guard, and who sees what (directly and through `read_visit`).
- `visit_event_upload_test.sql` (108): the upload door, every reason code and error, accept, dismiss, who may decide, a visit of another branch, and the hidden client link.
- `visit_events_isolation_test.sql` (1): the door refuses to run outside READ COMMITTED.
- `visit_event_rules_test.sql` (30): a started visit cannot be cancelled, erasure with events, and a phone that sends afterwards.
- The tests for tasks, `add_visit` copying them and answers blocking a cancel are listed in [care-tasks.md](care-tasks.md).
- The Task 18b tests (notes, the event door's three new values, notes not blocking a cancel) are listed in [visit-notes.md](visit-notes.md).
- `sync_guard_test.sql` S04, S07 to S11 and `sync_probe_test.sql` B01: the publication's exact tables, `clients` never published, the copy's 11 columns, and the exact columns of `visit_events` and `visits`.
- `carer_attack_test.sql`: the `visits` and `visit_events` rows (everyone only their own, deactivated 0), F27 (no sending as a colleague), the `carer_client_details` row (permission denied for everyone), `clients` refused for everyone too (since migration 41), and F01 with `add_visit`, `cancel_visit` and `submit_visit_event`.
