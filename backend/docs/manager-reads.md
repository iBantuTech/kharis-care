# Manager reads: how managers see client and care data, and what is logged

Status: designed by the owner and the planner in December 2026 (Task 19a; Spec 7.2, M11). Do not change a rule here without the owner's agreement.

## The rule

**Every view of client or care data by a manager is logged.** "Manager" here means an active coordinator, registered manager, admin or owner.

- Managers read this data only through the seven functions below. Reading the tables directly is closed for them (migration 41).
- Each successful call writes **exactly one** audit event, in the same transaction. **No log, no data:** if the event cannot be written, the caller gets an error.
- The event holds ids, codes, dates and counts only. Never a name, address, task label, note text or location.
- A refused call returns nothing and logs nothing.
- Looking at the same thing again is logged again.
- When a client is erased, the events of earlier views stay, with ids only, like every audit event.
- Phones are not affected. A phone reads its own copy, which cannot be logged and is not.

## The seven functions

All are in `public`, for signed-in users only. Each returns **one json document**.

| Function | Who | For which screen | Event |
|---|---|---|---|
| `list_visits(p_from, p_days)` | coordinator and above, whole agency | the day or week list | `visit_list.viewed` |
| `read_visit(p_visit_id)` | the same | one visit | `visit.viewed` |
| `list_clients()` | the same | the client list | `client_list.viewed` |
| `list_clients_to_schedule()` | the same; only clients in their branch | the client picker of the add-visit form | `client_list.viewed` |
| `read_client(p_client_id)` | coordinator and above, whole agency | one client | `client.viewed` |
| `list_held_records(p_status, p_after)` | people strictly above the author | records waiting for a decision | `held_record_list.viewed` |
| `read_held_record(p_held_id)` | the same | one of those records | `held_record.viewed` |

### `list_visits(p_from date default null, p_days integer default 1)`

Returns `{from, days, time_zone, visits: [...]}`. Each visit has 14 values: `visit_id`, `client_id`, `client_name`, `assigned_member_id`, `assigned_name`, `planned_start`, `planned_end`, `cancelled_at`, `check_in_at`, `check_out_at`, `tasks_done`, `tasks_not_done`, `tasks_unanswered`, `notes`.

- Days are counted in the agency's time zone. No date means today, there.
- A visit is on a day when it touches it. A visit over midnight is on both days. One that ends exactly at midnight is not on the next day.
- 1 to 7 days, dates from 2000 to 2100. Cancelled visits are included.
- More than 5,000 visits: refused ("Choose fewer days"), never cut.
- The counts use the current answers and the current notes. A withdrawn task without an answer is not counted.

### `read_visit(p_visit_id uuid)`

Returns `{time_zone, visit, client, events, tasks, notes}`.

- `visit`: the 11 columns, plus `assigned_name`, `created_by_name`, `cancelled_by_name`.
- `client`: `id`, `display_name`, `preferred_name` only. The address and date of birth are in `read_client`.
- `events`: check-in, then check-out: the 12 columns, plus `author_name` and the extras `device_id`, `location_reason`, `is_mock`.
- `tasks`: the 11 columns, withdrawn ones included, each with all its `answers` (11 columns, `author_name`, `is_current`).
- `notes`: newest first (9 columns, `author_name`, `is_current`).
- `is_current` is worked out by the database. Screens use it and do not work it out again.
- No size limit: it holds only what was recorded for one visit.

### `list_clients()`

Returns `{clients: [{client_id, display_name, status, responsible_member_id, responsible_name}]}`: every client of the agency, every status. More than 5,000: refused.

### `list_clients_to_schedule()`

Returns `{clients: [{client_id, display_name}]}`: active clients whose responsible person is the caller or somebody below them. That is the rule of `add_visit`, so the form offers no client that `add_visit` would refuse. More than 5,000: refused.

The people who can be assigned come from `my_team()`, keeping those with status `active`. Staff names are not client data, so that call is not logged.

### `read_client(p_client_id uuid)`

Returns `{client, tasks}`: the 15 columns of the client plus `responsible_name`, and every usual task (10 columns), stopped ones included.

### `list_held_records(p_status text default 'held', p_after jsonb default null)`

Returns `{total, records: [...], next}`. Each record has `held_id`, `author_member_id`, `author_name`, `target_table`, `reason_code`, `status`, `received_at`, `decided_at`. No content.

- Status: `held`, `accepted` or `dismissed`.
- 200 on a page. Waiting records: oldest first. Decided ones: newest first, by when they **arrived**, not by when they were decided.
- `next` is the place of the last record. Send it back **unchanged** as `p_after` for the next page. **When `next` is null, stop:** sending null gives the first page again.
- `total` counts the whole status, on every page. Each page is one event.

### `read_held_record(p_held_id uuid)`

Returns 13 columns (`id`, `agency_id`, `membership_id`, `target_table`, `record_id`, `payload`, `reason_code`, `status`, `received_at`, `decided_by`, `decided_at`, `dismiss_reason`, `dismiss_note`) plus `author_name` and `decided_by_name`. `client_id` is never returned.

Who can open a record is exactly who can decide it: someone strictly above the author. See [held-records.md](held-records.md).

## What is logged

| Event | About (subject) | Details |
|---|---|---|
| `client.viewed` | the client | none |
| `visit.viewed` | the client | `visit` (visit id) |
| `held_record.viewed` | the client, when known | `held_record` (its id), `target_table` |
| `held_record.viewed`, client not known | the held record | the same, plus `client: not_known`. Also after the client was erased. |
| `visit_list.viewed` | the agency | `from` (date), `days`, `rows` |
| `client_list.viewed` | the agency | `kind` (`all` or `schedule`), `rows` |
| `held_record_list.viewed` | the agency | `status`, `page` (`first` or `next`), `rows` |

Example, one row of `audit_events` after a manager opened a visit:

```
source               app
actor_membership_id  <the manager's membership id>
action               visit.viewed
subject_type         client
subject_id           <the client's id>
details              {"visit": "<the visit's id>"}
```

**Who opened this client's record?** All three "opened" events name the client as the subject, so it is one lookup (SQL editor):

```sql
select e.occurred_at, m.full_name, e.action, e.details
  from public.audit_events e
  join public.memberships m on m.agency_id = e.agency_id and m.id = e.actor_membership_id
 where e.subject_type = 'client'
   and e.subject_id = '<client id>'
   and e.action in ('client.viewed', 'visit.viewed', 'held_record.viewed')
 order by e.id desc;
```

Who can see the events in the app: the same rule as for every event, the person themselves and everyone above them. See [audit-events.md](audit-events.md).

## Refusals

| Words | When |
|---|---|
| You must be signed in to see care records | the call has no user |
| You are not a member of an agency | a login without a membership, platform staff included |
| Your role cannot see this | a carer |
| Your access changed while this request was running | the caller is deactivated or only invited, or their access changed during the call |
| You cannot see this visit / client / record | it does not exist, **or** it is not theirs to see. The same words on purpose, so nobody can test an id |
| Choose 1 to 7 days / Choose a real date / Choose fewer days | `list_visits` |
| Too many clients for one list | more than 5,000 |
| Unknown status / This page does not exist | `list_held_records` |

`anon` gets "permission denied for function ...".

## Rules for the web app (Task 19b)

How the web app keeps them, and the tests that hold them in place: [web/docs/manager-screens.md](../../web/docs/manager-screens.md), section 3. It uses three of the seven functions so far: `list_visits`, `read_visit` and `list_clients_to_schedule`.

1. **Never read client or care data with the service key.** It skips the log.
2. **Show a refusal as a refusal, never as an empty list.** "No visits today" when the truth is "you may not see this" is dangerous. An error is an error; only `visits: []` in a good answer means there are none.
3. Do not read the care tables directly. `clients` and `client_tasks` answer "permission denied"; **the other seven tables answer with only the caller's own rows and no error**, which looks like missing data.
4. Call the functions with the normal `supabase.rpc(...)`. Not with `{ get: true }`: that is a read-only request, the event cannot be written, and the call fails.
5. Call once for each view. Every call is a line in the log, so no automatic repeats in the background, and no loading of pages nobody opened.
6. Do not keep the answers in a cache that lives longer than the page: a view from a cache is not logged.
7. Show times in the `time_zone` that comes with the answer.

## Who can read what directly from the tables

| Table | Coordinator and above, before | Everyone signed in, since migration 41 |
|---|---|---|
| `clients`, `client_tasks` | the whole agency | nothing: permission denied |
| `visits` | the whole agency | the visits assigned to them |
| `visit_tasks` | the whole agency | the tasks of the visits assigned to them |
| `visit_events`, `visit_event_extras` | the whole agency | only the check-ins and check-outs they recorded |
| `visit_task_results`, `visit_notes` | the whole agency | only the answers and notes they wrote |
| `held_records` | their own, and those of everyone below them | only their own, never `client_id` |

For carers nothing changed. A deactivated member, another agency, platform staff and `anon` read nothing, as before. The service role and the SQL editor still read everything.

Not changed, because they hold no client data: `memberships`, `staff_profiles`, `audit_events`, `agencies`, `my_team()`.

## How it works inside

- `private.manager_reader()` finds the caller, or refuses.
- One SQL statement builds the whole answer, so it shows one moment, never a mix.
- `private.log_view(...)` checks the caller **again**, then writes the event through `private.record_audit`. Somebody deactivated while the answer was being built gets nothing.
- Two views hold the "what counts" rules in one place: `private.current_task_results` and `private.current_visit_notes`.
- The functions take **no agency lock**, so a slow read never holds up a check-in.
- One json document, because the API cuts a list of rows at its row limit (1,000 locally, `max_rows` in `backend/supabase/config.jsonc`) without telling anyone. Hosted has its own setting. A document is not cut.

**Adding a function that shows client data:** follow the same steps, add its event to [audit-events.md](audit-events.md), and give it a kind and a call in `carer_attack_test.sql` (K01 to K07). See [ci.md](ci.md), section 7.

## Known limits

- **A read can wait** for somebody's deactivation or role change that is still running. If that takes too long, the read ends in an error: no data and no event. Try again.
- **After a deactivation or a move, two answers are possible:** "Your access changed while this request was running" or "You cannot see this ...". Both give no data.
- **A list does not log each client in it.** The event says who saw which list and how many rows. Which clients were on it can only be worked out later, as far as the data has not changed since.
- **Not logged:** an operator's reads (service role, SQL editor), a manager's direct reads of their own rows, and phone copies.
- **How long the views are kept** is not decided: today forever, like every audit event. On the data-protection adviser list, together with what counts as a view.
- **`list_visits` relies on the 24-hour limit of a visit** to skip old visits quickly. If a visit may ever be longer, that line must change too.
- **Races are not in the permanent tests.** Checked by hand with two connections on 30 December 2026, an author who moves to another branch during a held read included. The two-connection script must add: the caller deactivated, made a carer or contained during a read; `erase_client` during a read; an upload during a read; two managers at once; an author who moves to another branch during a held read.

## Hosted setup (the owner does this, after the pull request is merged)

**Pick a moment when no phone test is running.** No new right for PowerSync, no change to the sync rules.

1. **Push,** from an up-to-date `main`, in `backend`, one command at a time:

   ```powershell
   npx supabase migration list --remote
   ```

   ```powershell
   npx supabase db push --dry-run --remote
   ```

   The dry run must list **exactly three** files: `20261230130150_manager_reads.sql`, `20261230134503_held_record_reads.sql`, `20261230143337_close_direct_reads.sql`. If it lists anything else, stop.

   ```powershell
   npx supabase db push --remote
   ```

   If the last one stops with "canceling statement due to lock timeout", a table was busy for 5 seconds. Migrations 39 and 40 are in, and 41 changed nothing. Run the push again.

2. **PowerSync's rights,** in the SQL editor. They must be the same as before:

   ```sql
   select t as table_name,
          has_table_privilege('powersync_role', 'public.' || t, 'select') as may_read,
          has_table_privilege('powersync_role', 'public.' || t,
            'insert,update,delete,truncate,references,trigger') as may_change
     from unnest(array['carer_client_details', 'memberships', 'sync_probe', 'visits',
                       'visit_events', 'visit_tasks', 'visit_task_results', 'visit_notes',
                       'clients', 'client_tasks', 'held_records', 'visit_event_extras']) t;
   ```

   Expected: `may_read` is `true` for the first eight and `false` for the last four. `may_change` is `false` for all twelve.

3. **The direct read is refused.** As the fake owner of Agency A. This block must **fail** with "permission denied for table clients":

   ```sql
   begin;
   select set_config('request.jwt.claims', json_build_object(
     'sub', (select id from auth.users where email = 'owner.a@test.local'),
     'role', 'authenticated')::text, true);
   set local role authenticated;
   select count(*) from public.clients;
   rollback;
   ```

4. **The other tables show only their own rows.** The first column counts all visits of Agency A, the second those assigned to the owner, the third what the owner reads directly. **The second and third must be equal:**

   ```sql
   begin;
   select
     set_config('test.all', (select count(*)::text from public.visits v
       join public.memberships m on m.agency_id = v.agency_id
       join auth.users u on u.id = m.user_id where u.email = 'owner.a@test.local'), true),
     set_config('test.own', (select count(*)::text from public.visits v
       join public.memberships m on m.agency_id = v.agency_id and m.id = v.assigned_member_id
       join auth.users u on u.id = m.user_id where u.email = 'owner.a@test.local'), true),
     set_config('request.jwt.claims', json_build_object(
       'sub', (select id from auth.users where email = 'owner.a@test.local'),
       'role', 'authenticated')::text, true);
   set local role authenticated;
   select current_setting('test.all') as all_visits,
          current_setting('test.own') as assigned_to_owner,
          (select count(*) from public.visits) as read_directly;
   rollback;
   ```

5. **The seven functions give data.** One line for each, with a count. It opens the newest visit of Agency A, its client, and the first waiting held record:

   ```sql
   begin;
   select
     set_config('test.visit', x.id::text, true),
     set_config('test.client', x.client_id::text, true),
     set_config('test.day', x.day::text, true),
     set_config('request.jwt.claims', json_build_object(
       'sub', x.user_id, 'role', 'authenticated')::text, true)
     from (select v.id, v.client_id, m.user_id,
                  (v.planned_start at time zone a.time_zone)::date as day
             from auth.users u
             join public.memberships m on m.user_id = u.id
             join public.agencies a on a.id = m.agency_id
             join public.visits v on v.agency_id = m.agency_id
            where u.email = 'owner.a@test.local'
            order by v.planned_start desc
            limit 1) x;
   set local role authenticated;
   select set_config('test.held', coalesce(
     public.list_held_records() -> 'records' -> 0 ->> 'held_id', ''), true);
   select 1 as step, 'list_visits' as called,
          jsonb_array_length(public.list_visits(current_setting('test.day')::date, 1) -> 'visits') as found
   union all select 2, 'read_visit',
          (public.read_visit(current_setting('test.visit')::uuid) ? 'visit')::int
   union all select 3, 'list_clients',
          jsonb_array_length(public.list_clients() -> 'clients')
   union all select 4, 'list_clients_to_schedule',
          jsonb_array_length(public.list_clients_to_schedule() -> 'clients')
   union all select 5, 'read_client',
          (public.read_client(current_setting('test.client')::uuid) ? 'client')::int
   union all select 6, 'list_held_records',
          (public.list_held_records() ->> 'total')::int
   union all select 7, 'read_held_record',
          case when current_setting('test.held') = '' then 0
               else (public.read_held_record(current_setting('test.held')::uuid) ? 'payload')::int end
   order by step;
   commit;
   ```

   Expected: at least 1 on lines 1 to 5. Lines 6 and 7 are 0 only when no record is waiting in Agency A.

6. **The log shows the views.** Straight after step 5:

   ```sql
   select e.id, e.action, e.subject_type, e.details
     from public.audit_events e
    where e.action like '%.viewed'
    order by e.id desc
    limit 8;
   ```

   Expected: 8 rows, one for each call (`list_held_records` was called twice). Without a waiting record: 7. Only ids, codes, dates and counts.

7. **The phone still works.** On the S9 as Carer B, check in to a coming visit and wait for **Saved**.

**If managers must read directly again:** never edit migration 41. The text below, in a **new** migration, puts back the old rules. The functions stay.

```sql
begin;
set local lock_timeout = '5s';
grant select (id, agency_id, display_name, preferred_name, date_of_birth, address_line1, address_line2,
              town, postcode, latitude, longitude, status, responsible_member_id, created_at, updated_at)
  on public.clients to authenticated;
create policy clients_read on public.clients for select to authenticated
  using (agency_id = (select private.current_agency_id())
         and (select private.current_app_role()) in ('coordinator', 'registered_manager', 'admin'));
grant select (id, agency_id, client_id, label, area, sort_order, created_by, created_at, retired_at, retired_by)
  on public.client_tasks to authenticated;
create policy client_tasks_read on public.client_tasks for select to authenticated
  using (agency_id = (select private.current_agency_id())
         and (select private.current_app_role()) in ('coordinator', 'registered_manager', 'admin'));
alter policy visits_read on public.visits
  using (agency_id = (select private.current_agency_id())
         and ((select private.current_app_role()) in ('coordinator', 'registered_manager', 'admin')
              or assigned_member_id = (select private.current_membership_id())));
alter policy visit_tasks_read on public.visit_tasks
  using (agency_id = (select private.current_agency_id())
         and ((select private.current_app_role()) in ('coordinator', 'registered_manager', 'admin')
              or visit_id in (select v.id from public.visits v
                               where v.agency_id = (select private.current_agency_id())
                                 and v.assigned_member_id = (select private.current_membership_id()))));
alter policy visit_events_read on public.visit_events
  using (agency_id = (select private.current_agency_id())
         and ((select private.current_app_role()) in ('coordinator', 'registered_manager', 'admin')
              or membership_id = (select private.current_membership_id())));
alter policy visit_event_extras_read on public.visit_event_extras
  using (agency_id = (select private.current_agency_id())
         and ((select private.current_app_role()) in ('coordinator', 'registered_manager', 'admin')
              or event_id in (select e.id from public.visit_events e
                               where e.agency_id = (select private.current_agency_id())
                                 and e.membership_id = (select private.current_membership_id()))));
alter policy visit_task_results_read on public.visit_task_results
  using (agency_id = (select private.current_agency_id())
         and ((select private.current_app_role()) in ('coordinator', 'registered_manager', 'admin')
              or membership_id = (select private.current_membership_id())));
alter policy visit_notes_read on public.visit_notes
  using (agency_id = (select private.current_agency_id())
         and ((select private.current_app_role()) in ('coordinator', 'registered_manager', 'admin')
              or membership_id = (select private.current_membership_id())));
alter policy held_records_read on public.held_records
  using (agency_id = (select private.current_agency_id())
         and membership_id in (select private.my_team_ids()));
commit;
```

The tests that say the direct reads are closed must then change too.

## Tests

- `manager_read_lists_test.sql` (72): the visit list and both client lists: the right rows, the days of the agency (midnight, clock changes, 24-hour visits), 5,000 rows arrive and 5,001 are refused, the refusals and the log.
- `read_visit_test.sql` (33): one visit in full, what counts, the refusals and the log.
- `read_client_test.sql` (24): one client, someone deactivated during the read, an erased client, the refusals and the log.
- `held_record_reads_test.sql` (55): both held record functions, who is above whom, the pages, the refusals and the log.
- `direct_reads_closed_test.sql` (61): nobody reads more than their own rows directly; phones and PowerSync are not affected.
- `carer_attack_test.sql` K01 to K07: every function has a decided kind, and every logged read is called and leaves exactly one event.
