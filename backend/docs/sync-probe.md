# Sync probe: the throwaway table that proves sync, and how sync is set up

Status: designed by the user and the planner for Task 9 (Phase 0). The table, the helper, the restricted publication and the Sync Streams config were approved by the user on 2026-12-11. Do not change a rule here without the user's agreement.

Built in migration 18 (`20261211103500_sync_probe.sql`) and migration 19 (`20261211134509_sync_probe_writer_fence.sql`), the writer fence. Since Task 13 the phone's way in is a function that files a note or holds it (migrations 20 and 21): see [held-records.md](held-records.md). Tests: `supabase/tests/database/sync_probe_test.sql`. Sync config: `backend/powersync/sync-rules.yaml`.

## Purpose

`public.sync_probe` exists **only** to prove that PowerSync can carry rows from the phone to Postgres and back, offline included, before any real care table is built. Each row is one short note a member typed on their phone. It holds fake data only and is **dropped after G1** (see "Removing it after G1").

## The table in brief

The full column list, keys, checks and index are in [schema-map.md](schema-map.md), section 8. In short:

- `id` is made **on the phone**, so uploading the same note twice can never create a second row.
- `agency_id` is the tenant wall; `membership_id` is the writer, linked with `agency_id` to a membership of the same agency.
- `note` is 1 to 200 characters, not blank.
- `corrects` lets a correction point at an earlier row of the same agency. Rows are never edited.
- `device_created_at` is when the phone made the note; `created_at` is when the server stored it (the phone cannot set it).
- **Append-only:** a trigger refuses update, delete and truncate on every path, `postgres` and the service role included. It does not block dropping the table.

## Who can read and write

| Who | Read | Add |
|---|---|---|
| An active member | their own rows | rows for their own agency and their own membership only |
| An active coordinator, manager or admin | all of their agency's rows | the same as above (only as themselves) |
| Deactivated members, other agencies, platform staff, `anon` | nothing | nothing |
| Service role | everything | nothing |
| Anyone | | no update or delete, ever |

Why signed-in users may insert directly here, unlike every other table: PowerSync uploads the phone's queued writes through the Supabase API **as the signed-in user**, so RLS is what checks them. Inserts are fenced like every other write (migration 19, after review). An active coordinator, manager or admin takes the agency lock. A carer does not. Then the writer's own membership is re-read and held until the insert commits, so a deactivation or containment at the same moment either comes first, and the insert is refused, or waits for it.

**The upload door (Task 13).** `public.submit_probe_note` files a note here, or puts it on the held shelf with a reason when it cannot be filed, so it is never lost. Rules and results are in [held-records.md](held-records.md).

- The direct insert above still works until the phone changes over (Task 13b). A note refused there is **not** held. A note that is already on the held shelf, undecided or dismissed, cannot be inserted directly by its author (migration 21). Whether to revoke that right afterwards is a later decision.
- The fence has one exception (migration 21): someone above the author may add the author's note when they accept it from the held shelf, in the same transaction. The insert policy still refuses this for a direct insert through the API.
- An accepted note keeps its author and its original times. Its `created_at` is when the server first received it, which can be days before it was filed here.

The helper `private.current_membership_id()` returns the caller's membership id only while that membership is active. The policies use it.

## The publication rule

The publication `powersync` lists `carer_client_details`, `memberships`, `sync_probe`, `visit_events`, `visit_notes`, `visit_task_results`, `visit_tasks` and `visits`, and nothing else (`carer_client_details` and `visits` since Task 16, `visit_events` since Task 16b, see [visits.md](visits.md); `visit_tasks` and `visit_task_results` since Task 18, see [care-tasks.md](care-tasks.md); `visit_notes` since Task 18b, see [visit-notes.md](visit-notes.md)). `clients`, `client_tasks` and `visit_event_extras` are never published.

- The PowerSync service reads **every row and every change** of every table in the publication, whether a sync stream uses it or not. Adding a table to it is a decision for the user, never a quiet change. Audit events, staff profiles, held records, government ID and similar tables must never be in it.
- `memberships` is in it only because the sync stream looks up the user's active membership. It is **never** sent to a phone. Because it is replicated, a deactivation stops that member's sync.
- Guarded by `sync_guard_test.sql` (Task 11): the test fails if the publication changes, becomes "all tables" or "whole schema", if any other publication carries a table, or if audit events, staff profiles or held records are published. Since Task 16, S07 also keeps `clients` out, and S08 and S09 guard the 11 columns of `carer_client_details`. Since Task 16b, S10 and S11 guard the exact columns of `visit_events` and `visits`, which are published whole. Since Task 18, S07 keeps `client_tasks` out too, and S12 and S13 guard the exact columns of `visit_tasks` and `visit_task_results`. Since Task 18b, S07 keeps `visit_event_extras` out too, and S14 guards the 9 columns of `visit_notes`. How to read and fix a failure: [ci.md](ci.md).
- Known trade-off (fake data only for now): PowerSync's service sees every `memberships` column, `full_name` included. Decide before real data whether to limit the publication's columns.
- Check it with:

  ```sql
  select pubname, puballtables,
         (select string_agg(schemaname || '.' || tablename, ', ' order by tablename)
            from pg_publication_tables t where t.pubname = p.pubname) as tables
    from pg_publication p order by pubname;
  ```

  Expected: `powersync`, `false`, `public.carer_client_details, public.memberships, public.sync_probe, public.visit_events, public.visit_notes, public.visit_task_results, public.visit_tasks, public.visits`; `supabase_realtime`, `false`, no tables.

## Checklist: adding a table to a sync stream or the publication

1. The owner decides. PowerSync will see every row and every column of the table.
2. Never audit events, staff profiles, held records, government ID, pay or family tables.
3. A new migration adds it to the publication. On hosted, `powersync_role` also needs `select` on it, granted in the SQL editor by the owner. **Never rely on a publication column list:** PowerSync's first copy of a table runs `SELECT *`. To publish only some columns, copy them into a narrow table (as `carer_client_details` does).
4. Update `sync_guard_test.sql` S04 and `sync_probe_test.sql` B01 (both list the publication's exact tables), and add any new never-publish table to S07. A narrow table's columns are guarded too (S08 and S09 for `carer_client_details`), and so are those of a table published whole (S10 to S14).
5. A new table also needs its row in `pg_temp.carer_expected` in `carer_attack_test.sql`.
6. Change `backend/powersync/sync-rules.yaml`, then validate and deploy it in the PowerSync dashboard.
7. Update this file and [schema-map.md](schema-map.md).

Why there is no script checking `sync-rules.yaml` (decided in Task 11): PowerSync can only stream tables in the publication, and the publication is guarded by the test. A text check of SQL inside YAML would be fragile (aliases, subqueries) and give false comfort. The file is pasted into the dashboard by hand, so it does not prove what is deployed. Revisit when the real streams are designed.

## The sync stream

`backend/powersync/sync-rules.yaml` is the master copy. It uses **Sync Streams** (edition 3), which the PowerSync docs recommend for new projects; Sync Rules are deprecated. The file name keeps "sync-rules" from the task brief.

One stream, `my_sync_probe`, switched on for every signed-in user: it sends a user only their own `sync_probe` rows, and only while their membership is active. Change the file in the repo first, then paste it into the PowerSync dashboard, validate and deploy.

The phone receives only the signed-in member's **own** rows, owners and managers included. The database would let a coordinator or above read the agency's rows, but the stream does not send them. Decide what the real streams send to whom.

The file has six real streams as well: `my_visits` (the member's own visits, cancelled ones included since Task 16b), `my_visit_events` (the check-ins and check-outs they wrote, Task 16b) and `my_visit_clients` (the approved client columns, for the clients of their visits), all three described in [visits.md](visits.md); and, since Task 18, `my_visit_tasks` (the tasks of their visits) and `my_visit_task_results` (the answers they wrote), described in [care-tasks.md](care-tasks.md); and, since Task 18b, `my_visit_notes` (the notes they wrote), described in [visit-notes.md](visit-notes.md). Who receives what, and how it is proven, is in those three files.

## How the hosted side was set up (2026-12-11)

No secrets are recorded here or anywhere in the repo. Passwords were typed only into the dashboards.

1. **Push.** Migrations 1 to 18 were pushed to `kharis-care-dev` with `npx supabase db push --remote`, after `npx supabase migration list --remote` and `npx supabase db push --dry-run --remote` were checked. With CLI 3.5.0 the commands target the **local** stack unless `--remote` is given. The project had been paused; after a restore, PostgREST and Auth took a few minutes to become healthy.
2. **PowerSync's database login.** `powersync_role` was created in the Supabase SQL editor (not a migration, because it has a password): `replication`, `bypassrls`, `login`, and `select` on `public.sync_probe` and `public.memberships` only. The snippet holding the password was deleted afterwards. It exists only on the hosted project, not locally.
3. **PowerSync instance.** PowerSync project `kharis-care-dev`, with a **Development** instance only (no production database exists yet), region **EU**. Connected with "Connect Postgres Manually" (not the guided Supabase setup, which could create its own publication or role): the direct host `db.<project ref>.supabase.co`, port 5432, database `postgres`, user `powersync_role`, SSL `verify-full` (no certificate upload was needed).
4. **Client auth.** "Use Supabase Auth" on, "Development tokens" off, the legacy JWT secret left empty. The Supabase project signs tokens with an **ECC (P-256)** key, which PowerSync checks without any secret.
5. **Sync Streams.** The file above was validated and deployed.
6. **Test data.** Three logins created in Authentication > Users with auto-confirm: `owner.a@test.local`, `carer.a@test.local`, `owner.b@test.local`. "Allow new users to sign up" is off. A one-off script in `notes/` (gitignored) created "Test Agency A" (Owner A, Carer A under Owner A, added through `add_member`) and "Test Agency B" (Owner B).
7. **Task 16.** `powersync_role` also needs `select` on `visits` and `carer_client_details`, and since Task 16b on `visit_events`; never on `clients`, `client_tasks` or `held_records`. The steps and the order (push, grants, then deploy the streams) are in [visits.md](visits.md).
8. **Task 18 (not done yet).** It also needs `select` on `visit_tasks` and `visit_task_results`. Steps: [care-tasks.md](care-tasks.md).
9. **Task 18b (not done yet).** It also needs `select` on `visit_notes`; never on `visit_event_extras`. Steps: [visit-notes.md](visit-notes.md).

## Removing it after G1

In this order:

1. Remove the `my_sync_probe` stream from `backend/powersync/sync-rules.yaml`, then deploy the change in the PowerSync dashboard. Otherwise PowerSync errors on the missing table.
2. Decide what happens to the held records that came from the probe (`held_records.target_table = 'sync_probe'`). Rows there can never be deleted, so `sync_probe` must stay an allowed value in `held_records_target_table_check` for as long as any exist.
3. A new migration drops `public.sync_probe`, `private.sync_probe_immutable()` and `private.sync_probe_fence_writer()`. Dropping the table also removes it from the publication, which then holds `carer_client_details`, `memberships`, `visit_events`, `visit_notes`, `visit_task_results`, `visit_tasks` and `visits`. The same migration drops or replaces `public.submit_probe_note` and the probe part of `public.accept_held_record` (its `visit_events`, `visit_task_results` and `visit_notes` parts must stay): both use the table, and Postgres does not warn about that when the table is dropped.
4. Decide then whether `private.current_membership_id()` stays (the real visit tables may need it).
5. Remove the app code that uses the table.
6. Dropping `sync_probe` breaks six test files (some on purpose, the Task 11 guards); fix them in the same task:
   - `carer_attack_test.sql` stops at the fixture, because `pg_temp.build()` inserts `sync_probe` rows. Remove that insert, the `sync_probe` row in `pg_temp.carer_expected`, the `sync_probe:insert(…)` entry in W01's expected text, W11 to W14 and the `pg_temp.ins` helper, and lower `plan(56)` to `plan(52)`. If `submit_probe_note` is dropped, also remove it from F01, and remove F25 or rewrite it for the function that replaces it (F27, F28 and F29 already do the same for `submit_visit_event`, `submit_task_result` and `submit_visit_note`; removing F25 makes the plan 51). If `current_membership_id` is dropped too, remove it from F03.
   - `sync_guard_test.sql` S04: remove `public.sync_probe` from the expected list.
   - `sync_probe_test.sql`: drop the file with the table (its B01 to B02 publication checks are covered by the sync guard).
   - `held_records_test.sql`, `held_record_decisions_test.sql` and `held_records_isolation_test.sql`: they send and accept probe notes. Rewrite them for visit events, where `visit_event_upload_test.sql` does not already cover it.

## Status

- Done: the table, its tests, the hosted push, PowerSync's login, instance, client auth and sync stream, and the test agencies.
- Migrations 1 to 29 are on hosted (since 2026-12-18). Migrations 30 to 34 (Task 18) are applied locally only, until the pull request is merged and the Task 14 server checks are done; then the owner pushes them.
- Migrations 20 and 21 (held records, Task 13): the suite was 939 tests in 25 files.
- Task 16 (2026-12-18): `visits` and `carer_client_details` (the narrow copy of client details) added to the publication, with two new streams. The suite was 1,074 tests in 29 files.
- Task 16b (2026-12-18): `visit_events` added to the publication, with the stream `my_visit_events`; cancelled visits are now sent. The suite was 1,265 tests in 33 files.
- Task 18 (2026-12-21): `visit_tasks` and `visit_task_results` added to the publication, with two new streams. The suite was 1,528 tests in 38 files.
- Task 18b (2026-12-21): `visit_notes` added to the publication, with the stream `my_visit_notes`; `visit_event_extras` is never published. The suite is 1,722 tests in 43 files.
- Done (2026-12-12): the mobile part of Task 9 (sign-in, the notes screen with its sync status, the phone demo). How it works and the demo results: [mobile/docs/first-sync.md](../../mobile/docs/first-sync.md). The phone connects to PowerSync over WebSocket; the HTTP stream timed out on the demo phone.
