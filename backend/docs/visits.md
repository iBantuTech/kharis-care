# Visits: the plan of a visit, who sees it, and what a carer's phone receives

Status: designed by the user and the planner for Task 16 (Phase 1); decisions confirmed by the user on 2026-12-18. This is the source of truth for visits. Do not change a rule here without the user's agreement.

Built in migration 22 (`20261217223255_visits.sql`: the table), migration 23 (`20261217224737_visit_functions.sql`: the functions and erasure) migration 24 (`20261217230103_publish_visits.sql`: publishes visits) and migration 25 (`20261217234846_carer_client_details.sql`: the narrow copy of client details for phones, added in review). Sync config: `backend/powersync/sync-rules.yaml`.

## Purpose

A visit row is the **plan**: which client, who goes, and when. What actually happened is recorded separately:

- Check-in and check-out will be **visit events** (Task 16b): permanent records that are never edited. A late or offline check-in, a forgotten check-out added later, and a correction each become their own record.
- **Hours worked come from the events** (check-out time minus check-in time), not from the plan.
- The visit row has **no status column** and nothing the phone updates.

Rows hold ids, times and codes only: never a name or free text.

## The table `public.visits`

| Column | Why it exists |
|---|---|
| `id` | Permanent visit id. Visit events (Task 16b) will point at it. |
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

## Rules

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

An active coordinator or above schedules a visit and gets its id back. Messages, in the order they are checked:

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

Rota screens and changing a visit's times or carer come in Phase 2. Until then, a wrong visit is cancelled (`created_in_error`) and scheduled again. Run the functions from the SQL editor as the scheduler's signed-in identity (see "Running a function as someone" below).

## Who can read visits through the API

| Who | Reads |
|---|---|
| Active coordinator, manager, admin | every visit of the agency |
| Active carer | their own visits only, cancelled ones included |
| Deactivated members, other agencies, platform staff, `anon` | nothing |
| Service role | everything (read only: no insert, update, delete or truncate) |

## What a phone receives

The phone reads from PowerSync, not the API, so the filter lives in the `powersync` publication and in `backend/powersync/sync-rules.yaml`.

**The publication** adds `visits` (migration 24; all columns: ids, times and codes) and **`carer_client_details`** (migration 25). **`clients` itself is never published** (guarded by `sync_guard_test.sql` S07).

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

- `my_visits`: their own visits that are not cancelled: `id, agency_id, client_id, assigned_member_id, planned_start, planned_end`.
- `my_visit_clients`: the 11 approved client columns from `carer_client_details` (on the phone a table of the same name, with `id` = the client id), for the clients of those visits. A cancelled visit drops out, and with it a client the user has no other visit with.
- `my_sync_probe`: unchanged (throwaway, removed after G1).

**Who receives what**

- A carer: their own non-cancelled visits and those visits' clients (11 columns). Never another carer's visits, another agency's data, or a client they have no visit with.
- Coordinators and above: the same streams, so only visits assigned to themselves. Nothing agency-wide: the manager side is the web dashboard (Phase 2).
- A deactivated member: nothing.
- **Carers have no API read of `clients`** (decided in Task 16), nor of `carer_client_details`: the stream is the only door, and it sends only the approved columns. `carer_attack_test.sql` keeps the carer's `clients` count at 0 and refuses everyone on `carer_client_details`.
- PowerSync's service itself sees every row of the published tables (all agencies): `visits` and the 11-column copies in `carer_client_details`, never `clients`. Each user receives only what their streams select.

## The window: how far back and ahead

**The owner's rule (2026-12-18):** a carer's phone shows visits for the **next 7 days and the last 2 days**. Older history (for example "my hours last month") is read **online** through the API, which already lets a carer read their own visits.

- **Task 16 sends every non-cancelled own visit**, past and future. Sync streams cannot read the clock, so a server-side window needs a stored day on each visit and a small nightly job that moves the window. That is its own small task.
- **Until then the app screens apply the rule** (Task 17).
- **The server-side window must come before the pilot.** PowerSync limits each user to 1,000 lookup results by default, and every non-cancelled visit counts, past ones included (our reading of the docs). A carer doing 8 visits a day would reach it in about 4 months, and their sync would stop with `PSYNC_S2305`. It also keeps old clients' details off phones.
- **A cancelled visit disappears from the phone;** it is not shown as "Cancelled". Task 17 decides whether a carer must see a cancellation.

## CHECKPOINT before real data

**Before any real data and before the pilot**, after the encrypted local database (block 3c) and the adviser sign-offs, review again, column by column:

- the columns of `carer_client_details` (in particular `date_of_birth`);
- every column of every published table, `memberships.full_name` included (an open item since Task 9);
- that the server-side window exists.

Whether any of this may be held on a phone is for the data-protection adviser, not this document.

**Client details are a separate task:** the owner wants contact details, next of kin, allergies and notes for each client. They need their own design (next of kin as its own table, allergies with the care plan and its audit, rules for notes), with a carer yes or no for every field. **Allergies must reach the carer.** Each new column or table is a publication decision.

## Erasure

`private.erase_client` deletes the client's visits, cancelled ones included (migration 23), and the client's copy in `carer_client_details` (migration 25), before it deletes the client. Visits hold only ids, times and codes, so nothing is kept. The `visit.added` and `visit.cancelled` events stay: they hold ids and codes only, like `client.erased`. See [clients.md](clients.md).

Task 16b must add visit events to `erase_client` (children before parents: events, then visits).

## Audit events

| Action | Subject | `details` (ids and codes only) | Written by |
|---|---|---|---|
| `visit.added` | visit | `client` (client id), `assigned` (membership id). No times. | `add_visit` |
| `visit.cancelled` | visit | `reason` (the code) | `cancel_visit` |

Details in [audit-events.md](audit-events.md).

## Running a function as someone (SQL editor)

There are no rota screens yet. Run `add_visit` and `cancel_visit` in the SQL editor as the scheduler's signed-in identity (their user id from Authentication > Users):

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

## Hosted setup (the owner does this, after the pull request is merged)

In this order. Deploying the streams first fails, because PowerSync cannot find the tables.

1. **Push.** `npx supabase migration list --remote`, then `npx supabase db push --dry-run --remote`, then `npx supabase db push --remote` (migrations 22 to 25).
2. **PowerSync's database login.** In the SQL editor:

   ```sql
   grant select on public.visits, public.carer_client_details to powersync_role;
   ```

   `powersync_role` never gets any right on `clients`. Check it:

   ```sql
   select has_table_privilege('powersync_role', 'public.clients',
            'select,insert,update,delete,truncate,references,trigger')
          or has_any_column_privilege('powersync_role', 'public.clients',
            'select,insert,update,references') as clients_any,
          has_table_privilege('powersync_role', 'public.visits', 'select') as visits,
          has_table_privilege('powersync_role', 'public.carer_client_details', 'select') as details;
   ```

   Expected: `false` (no right at all on `clients`, table or column), `true`, `true`.
3. **Streams.** Paste `backend/powersync/sync-rules.yaml` into the PowerSync dashboard (Sync Streams editor), validate, then deploy.

## Stream proof checklist (after the hosted setup)

pgTAP cannot test what PowerSync sends. This is checked by hand in the PowerSync dashboard. **Fake data only**, emails ending `@test.local`.

### Fake set-up on hosted

1. In Supabase Authentication > Users, create with auto-confirm: `carer2.a@test.local` and `carer.b@test.local`.
2. As **Owner A** (the block above): `add_member` Carer 2 A as `carer`; `add_client` one client, with Owner A's membership id as the responsible person; `add_visit` two visits for Carer A and one for Carer 2 A, all to that client.
3. As **Owner B**: `add_member` Carer B as `carer`; `add_client` one client; `add_visit` one visit for Carer B.

### The check

1. In the PowerSync dashboard, Client Auth: switch **Development tokens ON** (Development instance only; fake data only).
2. Open **Sync Test**, enter a user id (from Authentication > Users), and connect. It shows the synced tables and rows, and has a SQL console on that user's copy. Do this for each user below.
3. When finished, switch **Development tokens OFF** again and check that it shows off. Development tokens expire after 12 hours anyway.

| User | `visits` | `carer_client_details` | Never present |
|---|---|---|---|
| Carer A | exactly their 2 visits, with only `id, agency_id, client_id, assigned_member_id, planned_start, planned_end` | exactly 1 (Agency A's client), with only the 11 approved columns | `status`, `responsible_member_id`, `created_at`, `updated_at`; any `memberships` row; Carer 2 A's visit; anything of Agency B |
| Carer 2 A | exactly their 1 visit | the same 1 client | Carer A's visits; anything of Agency B |
| Carer B | exactly their 1 visit | only Agency B's client | anything of Agency A |

Useful queries in the Sync Test SQL console: `select * from visits;`, `select * from carer_client_details;`, and a check that no `memberships` or `clients` table holds rows.

### Live changes

1. As Owner A, `add_visit` a third visit for Carer A: it appears in Carer A's Sync Test.
2. As Owner A, `cancel_visit` one of Carer A's visits: it disappears.
3. Cancel all of Carer 2 A's visits: their client disappears from Carer 2 A's copy (Carer A still has it).
4. As Owner A, `add_visit` a new visit for Carer 2 A: check that **both** the visit and its client arrive in Carer 2 A's Sync Test.
5. Deactivate Carer 2 A (as Owner A, `deactivate_member`): check that **both** the visit and the client are gone. (Step 4 makes sure there was something to lose, so this proves the membership filter works.)

### What to do if it fails

**Only after the hosted setup, and only if the Sync Test shows a leak:** an excluded column, another user's row or another agency's row. (Before the push, these tables do not exist on hosted and the statements below fail harmlessly.) Then **stop** and contain it in this order:

1. **Stop the feed at the source, at once** (the owner, in the SQL editor):

   ```sql
   alter publication powersync drop table public.visits, public.carer_client_details;
   revoke select on public.visits, public.carer_client_details from powersync_role;
   ```

   Revoking alone is **not** enough: an established replication feed keeps carrying changes of every table in the publication. Removing the tables from the publication is what stops it. Verify with the publication query in [sync-probe.md](sync-probe.md): `powersync` must show only `memberships` and `sync_probe`. This is an emergency step: hosted now differs from the migrations until step 4.
2. **If everything must stop at once,** also stop the PowerSync instance in its dashboard.
3. **Stop the phones:** paste the previous `sync-rules.yaml` (without `my_visits` and `my_visit_clients`) into the dashboard and deploy it.
4. **Make it permanent:** a new migration, with the planner, that removes the two tables from the publication and applies cleanly whether or not step 1 already ran; it updates S04 and B01.
5. **What none of this proves:** that copies PowerSync already received were cleared. The data is fake; if it must be cleared from PowerSync's storage, ask PowerSync how.

### Expected answers recorded

**Run 1: 18 December 2026, hosted `kharis-care-dev` (migrations 1 to 25), streams version 5. Result: PASS.**

- Hosted setup: push of migrations 22 to 25 clean; `powersync_role` check `false`, `true`, `true`; publication = carer_client_details, memberships, sync_probe, visits; existing notes still sync (S9 note reached Saved).
- Carer A: exactly 2 visits, 6 columns; 1 client. The client columns end at `longitude`; empty fields (`preferred_name`, `address_line2`) are left out by PowerSync. No `status`, `responsible_member_id`, `created_at`, `updated_at`, no memberships or clients table.
- Carer 2 A: exactly 1 visit, the same client. A mistyped user id (one character short) received nothing.
- Carer B: only Agency B's visit and client.
- Live, without reconnecting: an added visit arrived (1); a cancelled visit left (2); cancelling Carer 2 A's only visit removed the client for them while Carer A kept it (3, seen on a fresh connection); a new visit brought the visit and the client back (4); deactivating Carer 2 A emptied their copy to 0 buckets (5).
- Development tokens switched ON for the run and OFF afterwards.
- Tool notes: the Sync Test SQL box runs only the first statement. Views for tables that arrive later may not appear in the list; then read the current rows with `select type, id, data from ps_untyped;` (or `ps_data__<table>` when it exists). `ps_oplog` is PowerSync's per-bucket record, not the current table: a row in two buckets appears twice, so do not count rows there. Live changes 4 and 5 were read from `ps_oplog`; each table was in one bucket, so those results stand.

## Not built yet

- Visit events (check-in, check-out), the upload door and the held-shelf extension: Task 16b.
- The mobile screens: Task 17.
- Rota screens, changing a visit's times or carer, geostamp and distance: Phase 2.
- The server-side window (day field and nightly job): before the pilot.
- Client details (contacts, next of kin, allergies, notes): a separate planner task.
- What happens to existing visits when a client goes on hold or is discharged: Phase 2.
- Cancelling a visit that already has check-in events: Task 16b.

## Tests

- `visits_test.sql` (50): the table's protection, links and checks, the guard, who sees what, and a deactivated member's visits.
- `visit_functions_test.sql` (57): `add_visit` and `cancel_visit` for each role, every refusal, the audit events (K05: the exact shape of every visit event; K06: no text), erasure with visits, and the grants.
- `visits_isolation_test.sql` (2): both functions refuse to run outside READ COMMITTED.
- `carer_client_details_test.sql` (24): the copy's protection, that it follows its client on every path, the guard, no API read for anyone, erasure, and the keys.
- `sync_guard_test.sql` S04, S07, S08, S09 and `sync_probe_test.sql` B01: the publication's exact tables, `clients` never published, and the copy's 11 columns.
- `carer_attack_test.sql`: the `visits` row (carer 1, coordinator 2, deactivated 0), the `carer_client_details` row (permission denied for everyone), the carer's `clients` count still 0, and F01 with `add_visit` and `cancel_visit`.
