# Schema map: what is where in the backend, and why

One line or two per item: what it is, why it exists, and where it was made. The rules themselves live in [staff-hierarchy.md](staff-hierarchy.md); this map points to them instead of repeating them. Update this file at the end of every task.

Key: **M1** = migration 1 (tenancy core), **M2** = migration 2 (staff hierarchy), **M3** = migration 3 (hierarchy follow-ups), **M4** = migration 4 (member changes core), **M5** = migration 5 (deactivate and reactivate), **M6** = migration 6 (locked chain), **M7** = migration 7 (reassign), **M8** = migration 8 (role changes), **M9** = migration 9 (audit events), **M10** = migration 10 (audit wiring), **M11** = migration 11 (clients), **M12** = migration 12 (client functions), **M13** = migration 13 (clients follow their responsible person), **M14** = migration 14 (staff profiles), **M15** = migration 15 (staff profile functions), **M16** = migration 16 (cleanup: helpers, message, platform-staff guard), **M17** = migration 17 (operator discharge), **M18** = migration 18 (sync probe), **M19** = migration 19 (sync probe writer fence), **M20** = migration 20 (held records), **M21** = migration 21 (held record decisions), **M22** = migration 22 (visits), **M23** = migration 23 (visit functions), **M24** = migration 24 (publish visits), **M25** = migration 25 (carer client details), **M26** = migration 26 (visit events), **M27** = migration 27 (the upload door for visit events), **M28** = migration 28 (visit event rules), **M29** = migration 29 (publish visit events), **M30** = migration 30 (care tasks), **M31** = migration 31 (care task functions), **M32** = migration 32 (the upload door for task answers), **M33** = migration 33 (task answer rules), **M34** = migration 34 (publish care tasks), **M35** = migration 35 (visit notes and event extras), **M36** = migration 36 (the doors for visit notes and event extras), **M37** = migration 37 (visit note erasure), **M38** = migration 38 (publish visit notes), **M39** = migration 39 (manager reads), **M40** = migration 40 (held record reads), **M41** = migration 41 (direct reads closed).

## 1. Migrations

All in `backend/supabase/migrations/`. Merged migrations are never edited; a change goes in a new file.

- `20261206221445_tenancy_core.sql` (M1): the agencies, their settings, memberships, RLS, grants, write fencing and operator containment. Not wrapped in a transaction (predates the rule).
- `20261207210638_staff_hierarchy.sql` (M2): the staff tree (`managed_by`, `priority`), structure rules S1 to S7, `create_owner`, `add_member`, `my_team`; removes the direct update path on memberships. Not wrapped in a transaction (predates the rule).
- `20261209203753_hierarchy_followups.sql` (M3): the 50-level limit (S8) and a required name in `add_member`. The first migration with its own `begin;` / `commit;`.
- `20261210081804_member_changes_core.sql` (M4): the shared tree-move helpers (`assert_read_committed`, `place_under`, `nearest_active_ancestor`, `move_reports_up`; the last two dropped in M16) and `rename_member`.
- `20261210094331_deactivate_reactivate.sql` (M5): `deactivate_member` and `reactivate_member`.
- `20261210121657_locked_chain.sql` (M6): the locked upward walk (`lock_chain`) and `move_reports_to`. It replaces rename, deactivate and reactivate so their authority decisions come from locked rows, with no change in behaviour.
- `20261210123203_reassign_member.sql` (M7): `reassign_member`.
- `20261210141436_change_member_role.sql` (M8): `change_member_role`. No new tables, columns or helpers.
- `20261210152152_audit_events.sql` (M9): the audit table `audit_events`, its immutability triggers, `my_team_ids`, `record_audit`, the read policy and grants. Rules in [audit-events.md](audit-events.md).
- `20261210153720_audit_wiring.sql` (M10): exact copies of `add_member`, `rename_member`, `deactivate_member`, `reactivate_member`, `reassign_member`, `change_member_role`, `create_owner` and `contain_agency`, each with one `record_audit` call added and nothing else changed. Grants kept.
- `20261210192946_clients.sql` (M11): the `clients` table, its row checks and indexes, the commit-time responsible-person rule (a trigger on `clients` and one on `memberships`), the `updated_at` trigger, the permanent-id trigger, the read policy and grants. Rules in [clients.md](clients.md).
- `20261210194831_client_functions.sql` (M12): `assert_client_fields`, `add_client`, `update_client_details`, `set_client_status`, `change_client_responsible` and the operator's `erase_client`.
- `20261210200321_client_follow_responsible.sql` (M13): exact copies of `deactivate_member` and `change_member_role` (latest: M10), each with one variable and one block added that moves the member's clients to the receiver of their reports. Grants kept.
- `20261210221115_staff_profiles.sql` (M14): the `staff_profiles` table, its row checks and index, the `updated_at` trigger, the permanent-member trigger, the read policy and grants. Rules in [staff-profiles.md](staff-profiles.md).
- `20261210222113_staff_profile_functions.sql` (M15): `update_staff_phone` and `update_staff_hours`. No existing function changed.
- `20261211081244_cleanup_helpers_and_guard.sql` (M16): drops `nearest_active_ancestor` and `move_reports_up`; a generic `assert_read_committed` message; the platform-staff guard (two triggers). No table or column changed.
- `20261211082117_operator_discharge_client.sql` (M17): the operator's `discharge_client`. No existing function changed.
- `20261211103500_sync_probe.sql` (M18): the throwaway `sync_probe` table, `current_membership_id`, the append-only triggers, the policies and grants, and the `powersync` publication (only `sync_probe` and `memberships`). Rules in [sync-probe.md](sync-probe.md).
- `20261211134509_sync_probe_writer_fence.sql` (M19): the writer fence on `sync_probe` inserts (added after review). No table, column, policy or grant changed.
- `20261214215711_held_records.sql` (M20): the `held_records` table (the shelf), its row checks and indexes, the guard trigger, the read policy and grants, and the upload door `submit_probe_note`. No existing function changed. Rules in [held-records.md](held-records.md).
- `20261215051302_held_record_decisions.sql` (M21): `accept_held_record` and `dismiss_held_record`; and exact copies of `sync_probe_fence_writer` (latest: M19) and `erase_client` (latest: M12), with small additions (the fence: one exception and the held shelf check; `erase_client`: emptying held records). Grants kept. No table, column or policy changed.
- `20261217223255_visits.sql` (M22): the `visits` table, its row checks and indexes, the guard trigger, the read policy and grants. Rules in [visits.md](visits.md).
- `20261217224737_visit_functions.sql` (M23): `add_visit` and `cancel_visit`; and an exact copy of `erase_client` (latest: M21) with one step added that deletes the client's visits. Grants kept. No table, column or policy changed.
- `20261217230103_publish_visits.sql` (M24): adds `visits` (all columns) to the `powersync` publication. No table, column, function or grant changed.
- `20261217234846_carer_client_details.sql` (M25, added in review): the `carer_client_details` table (the 11 client columns a phone may receive), the copy trigger on `clients`, the backfill, the guard trigger, RLS and grants; an exact copy of `erase_client` (latest: M23) with one step added that deletes the copy; and adds the table to the `powersync` publication. Why: PowerSync's first copy of a table runs `SELECT *` and ignores a publication column list. Rules in [visits.md](visits.md).
- `20261218110607_visit_events.sql` (M26): the `visit_events` table (check-ins and check-outs), its row checks and index, the append-only guard, the read policy and grants. Rules in [visits.md](visits.md).
- `20261218111736_submit_visit_event.sql` (M27): `held_records` accepts `visit_events` and two more reason codes; signed-in users can no longer read `held_records.client_id`; the helper `visit_event_is_valid`; the upload door `submit_visit_event` (not callable until M28); and a copy of `accept_held_record` (latest: M21) with a branch for visit events, its grants kept.
- `20261218113949_visit_event_rules.sql` (M28): exact copies of `cancel_visit` (latest: M23) and `erase_client` (latest: M25), each with one step added: a started visit cannot be cancelled; visit events are deleted before their visits. Grants kept. Last, it lets signed-in users call `submit_visit_event`, so the door opens only once both rules exist. No table, column or policy changed.
- `20261218120043_publish_visit_events.sql` (M29): adds `visit_events` (all columns) to the `powersync` publication. No table, column, function or grant changed.
- `20261221121636_care_tasks.sql` (M30): the tables `client_tasks`, `visit_tasks` and `visit_task_results`, their guards, RLS and grants. Rules in [care-tasks.md](care-tasks.md).
- `20261221124015_care_task_functions.sql` (M31): three helpers, `add_client_task`, `retire_client_task`, `add_visit_task` and `withdraw_visit_task`; and an exact copy of `add_visit` (latest: M23) with one step added that copies the client's usual tasks. Grants kept. No table, column or policy changed.
- `20261221125856_submit_task_result.sql` (M32): the held shelf also takes `visit_task_results` (one check replaced); `task_result_is_valid` and the upload door `submit_task_result` (closed until M33); and exact copies of `submit_visit_event` (latest: M27; the limit goes from 100 to 500, and a `kind` that is not one of our codes is not kept when the visit is unknown) and `accept_held_record` (latest: M27; one branch added). Grants kept.
- `20261221133028_task_result_rules.sql` (M33): exact copies of `cancel_visit` and `erase_client` (latest: M28) with steps added: an answered visit cannot be cancelled; tasks and answers are deleted with their client. Grants kept. Last, it lets signed-in users call `submit_task_result`. No table, column or policy changed.
- `20261221133841_publish_care_tasks.sql` (M34): adds `visit_tasks` and `visit_task_results` (all columns) to the `powersync` publication, never `client_tasks`. No table, column, function or grant changed.
- `20261221205247_visit_notes.sql` (M35): a unique key `(agency_id, id)` on `visit_events`; the tables `visit_notes` and `visit_event_extras`, their row checks, indexes, guards, the location-reason check, RLS and grants. Rules in [visit-notes.md](visit-notes.md).
- `20261221210407_visit_note_doors.sql` (M36): the held shelf also takes `visit_notes` (one check replaced); `visit_note_is_valid` and the upload door `submit_visit_note` (closed until M37); and exact copies of `accept_held_record` (latest: M32; notes and event extras added) and `dismiss_held_record` (latest: M21; no note of why for a record linked to no client).
- `20261221210903_visit_note_erasure.sql` (M37): an exact copy of `erase_client` (latest: M33) with two steps added: event extras and notes are deleted with their client. Grants kept. Then `submit_visit_event` is dropped and made again with three optional values at the end (an older phone's 10-value call still works), in the same transaction as its grant, so the old door stays callable until the new one is open (review fix). Last, it lets signed-in users call `submit_visit_note` and the new `submit_visit_event`. `cancel_visit` is not changed: a note does not stop a cancellation.
- `20261221213440_publish_visit_notes.sql` (M38): adds `visit_notes` (all columns) to the `powersync` publication, never `visit_event_extras`. No table, column, function or grant changed.
- `20261230130150_manager_reads.sql` (M39): the logged reads for managers: two private views (which answer and which note count), two private helpers and five functions. No table or rule changed. Rules in [manager-reads.md](manager-reads.md).
- `20261230134503_held_record_reads.sql` (M40): two more, for held records.
- `20261230143337_close_direct_reads.sql` (M41): closes the direct reads. Two read policies dropped (`clients`, `client_tasks`) with all rights of `authenticated` on those tables; seven read policies narrowed to a person's own rows. Stops and changes nothing if a table is busy for 5 seconds.

## 2. Tenancy (who belongs where)

### Type

- `public.app_role` (M1): the four roles, `carer`, `coordinator`, `registered_manager`, `admin`. An enum because roles are fixed; statuses are text with a CHECK instead.

### Tables

- `public.country_settings` (M1): one row per country (time zone, currency, data region, regulator). Data, not code, so a new country is a row. Only `GB` is enabled.
- `public.agencies` (M1): the tenants. `name`, `country_code`, `time_zone`, `status`. `status` is informational in v1 and does NOT block access; to contain an agency, deactivate its memberships.
- `public.agency_settings` (M1): one row per agency of tunable safety settings (geostamp radius, unrecorded dose alert, photos on or off). Created automatically with the agency.
- `public.role_surface_settings` (M1): per agency and role, whether that role may use the app and/or the dashboard. At least one must stay on. Created automatically with the agency.
- `public.memberships` (M1, tree columns M2): one login in one agency with one role.
  - Identity: `id`, `user_id` (unique: one login, one agency), `agency_id`.
  - Role and status: `role` (`app_role`), `status` (`invited`, `active`, `deactivated`), `deactivated_at`.
  - Name: `full_name` (required by `add_member` since M3; the privileged path may still leave it null).
  - Tree (M2): `managed_by` (the manager; null only for the owner), `priority` (system-maintained depth; carers null).
  - Timestamps: `created_at`, `deactivated_at`.
- `private.platform_staff` (M1): our own support staff. Lives in `private`, so the API cannot reach it. Since M16 a platform-staff login can never also hold a membership (see "Platform-staff guard" below).

### Helpers (schema `private`, security definer)

- `current_agency_id()` (M1): the caller's agency, only if their membership is active. Used by every policy.
- `current_app_role()` (M1): the caller's role, only if active. The role always comes from `memberships`, never from the token.
- `is_platform_staff()` (M1): whether the caller is in `private.platform_staff`.
- `current_membership_id()` (M18): the caller's membership id, only if active. Used by the `sync_probe` policies.

### Housekeeping triggers

- `set_updated_at` (M1): stamps `updated_at` on `agencies` and `agency_settings`.
- `validate_time_zone` (M1): rejects an agency time zone Postgres does not know.
- `agencies_after_insert` (M1): creates the agency's settings row and its four role surface rows.

### Platform-staff guard (M16; every path, the privileged one included)

- `guard_membership_not_platform_staff()` with trigger `memberships_platform_staff_guard` (before insert, or a change of `user_id`, on `memberships`): "A platform staff login cannot be a member of an agency".
- `guard_platform_staff_not_member()` with trigger `platform_staff_member_guard` (the same events on `platform_staff`): "A member of an agency cannot be made platform staff". Any membership counts, deactivated ones too.
- Requires READ COMMITTED: the platform-staff side always, the membership side on a `user_id` change (inserts are refused at commit by the structure check). Migration 16 itself aborts if any login is already on both sides (added after review).
- Both take a lock on the login first (key `'platform-staff:' + login id`, never the same as an agency lock), so the two sides cannot both pass at once. Why: a platform-staff login that was also a member would see that agency's staff, audit events and clients as a member.

### Policies (row-level security is on for every table)

- `country_settings_read` (M1): any signed-in user can read countries.
- `agencies_read`, `agency_settings_read`, `surface_read` (M1): your own agency only; platform staff can read every agency's configuration.
- `agencies_admin_update`, `agency_settings_admin_update`, `surface_admin_update` (M1): only an active admin of that agency can update.
- `memberships_read` (M1): a carer sees only their own row; coordinators and above see the whole agency. Platform staff see none.
- `memberships_admin_update` (M1): REMOVED in M2. Memberships change only through functions.

### Grant rules

- Default privileges are revoked from `anon` and `authenticated` (M1): nothing new is exposed by accident.
- `authenticated` may read all five public tables, and update only named columns: agency `name`, `time_zone`; the three `agency_settings` values; the two `role_surface_settings` flags (M1).
- No insert, update or delete on `memberships` through the API (the update grant was revoked in M2). No insert or delete on `agencies`; its only API update is the `name`/`time_zone` grant above.
- `authenticated` has usage on schema `private` only so policies can call the helpers; each private function is revoked from `public` and granted only where needed.
- Exception found in Task 11: six private trigger functions from M1 (`agencies_after_insert`, `lock_actor_agency`, `lock_agency_on_membership_insert`, `recheck_admin_authority`, `set_updated_at`, `validate_time_zone`) still carry the default `PUBLIC` execute right. Harmless: a trigger function cannot be called directly, and `anon` cannot use `private`. Recorded in `carer_attack_test.sql` F04; revoking it is a later decision.

## 3. Staff tree (who manages whom)

Rules S1 to S8 are in [staff-hierarchy.md](staff-hierarchy.md).

### Row rules on `memberships` (M2)

- `memberships_manager_same_agency_fkey`: S1, the manager is in the same agency (composite foreign key on `(agency_id, managed_by)`).
- `memberships_owner_is_root_check`: S2, no manager if and only if admin with priority 1.
- `memberships_one_owner_per_agency` (unique partial index): S2, one owner per agency.
- `memberships_carer_priority_check`: S5 (row part), carers have no priority, everyone else does.
- `memberships_priority_positive_check`: priority is 1 or more.
- `memberships_not_own_manager_check`: nobody manages themselves.
- `memberships_managed_by_idx`: index for walking down the tree.

### Helpers (schema `private`)

- `role_rank(role)` (M2): role as a number, higher is higher.
- `priority_rank(priority)` (M2): priority for comparing, with NULL (carers) as the lowest rank. Never compare raw priorities.
- `role_can_manage(manager, member)` (M2): S4, may this role manage that role.
- `role_can_add(actor, new)` (M2): the "who can add" table (same answer as `role_can_manage`).
- `subtree(root)` (M2): a member and everyone beneath them, with depth and a name path. Counts through deactivated people; capped at 50 levels and guarded against cycles. The downward walker: reuse it. Since M6 it is no longer used for authority decisions, only for listing a team and counting depth.
- `assert_read_committed()` (M4): refuses anything but READ COMMITTED, with the generic message "This request must run under READ COMMITTED, not …" (M16; it said "the staff tree" before). Every member-change function calls it first, because their fresh re-read of the actor only works under READ COMMITTED.
- `place_under(member, manager)` (M4): first sets the member's manager, then recomputes the priorities of the member and everyone beneath them in a second update (manager + 1 + depth; carers NULL). Both run in the calling function's transaction. No permission checks: callers do them. Used by `reassign_member` (M7) and `change_member_role` (M8); `deactivate_member` uses it through `move_reports_to`.
- `nearest_active_ancestor`, `move_reports_up` (M4): DROPPED in M16, unused since M6.
- `lock_chain(member)` (M6): walks up from a member to the owner, locking each row `FOR SHARE` before reading it. Returns depth, id, role, status, priority and manager, from the member (depth 0) to the owner. An unknown id gives no rows; a loop, or no owner within 50 steps, raises "The staff tree above this member is broken". The only source for authority decisions in member changes.
- `move_reports_to(member, receiver)` (M6): moves every direct report of a member, whatever their status, to a receiver the caller chose from its locked chain, through `place_under`. Locks the reports in id order and returns how many moved. No permission checks. Used by `deactivate_member`. `change_member_role` does not use it, because a demotion moves only some reports; it runs its own short filtered loop over direct reports and calls `place_under` for each (the user's choice, Task 4).

### Structure check (applies to every path, the privileged one included)

- `assert_member_fits(member)` (M2, replaced in M3): checks one member against their manager: S3 (manager not a carer), S4 (manager outranks), S8 (not below level 50), S5 (priority = manager + 1). Takes `FOR SHARE` on the manager.
- `check_membership_structure()` (M2): the trigger function. Refuses anything but READ COMMITTED, then checks the changed row and its direct reports.
- `memberships_structure` (M2): the constraint trigger, DEFERRABLE INITIALLY DEFERRED (S7), so a whole subtree can be rewritten in one transaction and is checked at commit.

### Functions

- `private.create_owner(agency, user, name)` (M2): makes an agency's owner (root of the tree). Operators and tests only: granted to `service_role`, not to signed-in users.
- `public.add_member(user, role, name)` (M2, replaced in M3): the only way a signed-in user adds someone. The new member lands under the actor, priority actor + 1 (carers null), active. Needs a real name (M3) and refuses to go below level 50 (M3). Follows the fencing pattern (section 4).
- `public.my_team()` (M2): the caller and everyone beneath them, with depth and path. Siblings and other branches are invisible. An inactive caller gets nothing.
- `public.rename_member(member, name)` (M4, replaced in M6: authority from the locked chain): an ancestor renames a member of any status, or an active member renames themselves. A name is required. A carer renaming themselves takes no lock (one guarded update).
- `public.deactivate_member(member)` (M5, replaced in M6: authority from the locked chain): active staff strictly above the member deactivate them. Their whole team moves up first, to the nearest active person above them (normally their manager), so none of the moved reports is left under a deactivated manager. The deactivated member keeps their own manager for history; after a privileged change, that manager may already be deactivated. Returns how many reports moved. Nobody can deactivate themselves or the owner.
- `public.reactivate_member(member)` (M5, replaced in M6: authority from the locked chain): active staff strictly above a deactivated member make them active again, under the nearest active person above them. Refuses anything that would go below level 50 (a safety net). Old reports are not moved back.
- `public.reassign_member(member, new manager)` (M7): active staff strictly above a member move them under a new manager who is the actor or below them, active, and outside the member's team. S4 applies, and for admin under admin the new manager's priority number must also be lower. The member's reports move with them and priorities are recomputed; the 50-level limit applies. Full rules and messages are in staff-hierarchy.md.
- `public.change_member_role(member, new role)` (M8): active admins and managers strictly above a member promote or demote them. The new role must be one the actor may add, and the actor must outrank the current role; coordinators get "Coordinators cannot change roles". A promoted member stays if their manager can manage the new role, otherwise they move to the nearest active person above who can. A demoted member stays, and their direct reports the new role cannot manage move to the nearest active person above the member. Returns how many members changed manager. Full rules and messages are in staff-hierarchy.md.
- All five member changes give the same "You cannot change this member" error for an unknown id, another agency, or anyone the actor is not above, so existence is not leaked.
- Since M13, `deactivate_member`, and `change_member_role` when demoting to carer, also move the member's clients to the person who receives their reports, with one `client.responsible_changed` event per client. Nothing else about them changed (section 6).
- Since M10, `add_member`, `create_owner` and every member change write one audit event in the same transaction (section 5). The `TODO(audit)` comments left in M4 and M5 belong to function versions replaced in M6; those files are merged, so the stale comments stay.

### Removed in M2 (so nobody looks for them)

- The `update (role, status, full_name)` grant on memberships and the `memberships_admin_update` policy.
- Triggers `memberships_00_lock_agency`, `memberships_check_actor_authority`, `memberships_keep_one_active_admin`, and the function `private.keep_one_active_admin()`. M1's comments still describe them; M1 is merged, so the comments stay.

## 4. Fencing and containment

- **The agency lock**: `pg_advisory_xact_lock(hashtextextended(agency_id::text, 0))`. Every write by a signed-in user takes it before any row lock, so writes in one agency and operator containment queue in the same order and cannot deadlock. Only active non-carer staff take it, so a carer or deactivated member cannot stall an agency.
- **The author lock** (M20): `pg_advisory_xact_lock(hashtextextended('held_records:' || <author membership id>, 0))`. Taken by `submit_probe_note`, since M27 by `submit_visit_event`, since M32 by `submit_task_result`, since M36 by `submit_visit_note`, and, since M21, by the `sync_probe` fence for an author's own direct insert, always first, so one author's uploads run one at a time: a note sent twice can never be both filed and held, and the limits on held records are exact. It comes before the agency lock; that cannot deadlock, because all of them take it before the agency lock, and it only ever delays that author's own uploads.
- **The fencing pattern** (in `add_member`, `rename_member`, `deactivate_member`, `reactivate_member`, `reassign_member`, `change_member_role`, and since M12 `add_client`, `update_client_details`, `set_client_status`, `change_client_responsible`, which lock the client `FOR UPDATE` instead of a member, and since M15 `update_staff_phone` and `update_staff_hours`, which hold the member `FOR SHARE` and lock the profile row `FOR UPDATE`, since M19 inserts into `sync_probe` (a trigger, not a function), since M20 `submit_probe_note` (an author who no longer qualifies gets their record held instead of an error), and since M21 `accept_held_record` and `dismiss_held_record`, which lock the held record `FOR UPDATE`, and since M27 `submit_visit_event`, which holds instead of failing like `submit_probe_note`, and since M31 the four care task functions, and since M32 `submit_task_result`, which holds like `submit_visit_event`, and since M36 `submit_visit_note`, which holds the same way): check the actor, take the lock, re-read the actor with a fresh snapshot `FOR SHARE`, and fail with "Your access changed while this request was running" if they no longer qualify; then lock the target `FOR UPDATE`. Two exceptions, both carers acting on themselves: a carer renaming themselves (no lock, a single update that only matches while they are still active), and since M15 a carer setting their own phone (no agency lock; their own membership row is held `FOR SHARE` only while they are still active, then the profile is written).
- **The lock order of `submit_visit_event`** (M27), `submit_task_result` (M32) and `submit_visit_note` (M36): the author lock, the agency lock (active non-carers only), the author's row `FOR SHARE`, the visit's client `FOR KEY SHARE`, then the visit `FOR SHARE`. The client comes before the visit because `erase_client` locks them in that order.
- **The locked chain** (M6): every member change takes its authority decisions from `lock_chain`, so an operator's hand edit to a row in the chain either finishes first and is seen, or waits. Reassign locks the member's chain, then the new manager's. The new manager is locked with the agency filter before their chain is walked, so no row of another agency is ever locked.
- `private.lock_actor_agency()` (M1): statement trigger on `agencies`, `agency_settings`, `role_surface_settings`. Takes the agency lock for an active **admin** (only admins can write these tables). Skipped on the privileged path.
- `private.recheck_admin_authority()` (M1): row trigger on the same three tables. After the row lock, rechecks the actor is still an active admin; fails with "Your admin access changed while this request was running".
- `private.lock_agency_on_membership_insert()` (M1): takes the agency lock on every membership insert, so containment either sees a new member or runs first.
- `private.contain_agency(agency)` (M1): the operator's containment tool. Takes the agency lock, then deactivates every member, the owner included. Service role and SQL editor only. Since M10 it records `agency.contained` (operator), only when the agency exists; an unknown id still returns 0.
- **READ COMMITTED is enforced in four places**: `contain_agency` (otherwise it could miss a member added while it waited for the lock), `check_membership_structure` (otherwise the tree would be checked against an old snapshot), the member-change, client and (M15) staff profile functions, (M16) the platform-staff guard, (M17) `discharge_client`, (M20, M21) the three held record functions (M27) `submit_visit_event`, (M31) the four care task functions (M32) `submit_task_result` and (M36) `submit_visit_note` through `assert_read_committed` (otherwise the re-read of the actor after the lock would see old data), and `erase_client` (M12; it re-reads the client after taking the agency lock). All raise a clear error.
- **The privileged path**: `auth.uid()` is null (service role, SQL editor, migrations). Authorisation checks step aside so an operator can always repair an agency; the structure rules still apply. Hand edits to the staff tree must take the agency lock first (see above), so they queue behind member changes instead of racing them. Since M6, the locked chain also fences such edits in code.

## 5. Audit events (who did what to whom)

Rules, visibility and the action catalogue are in [audit-events.md](audit-events.md).

### Table

- `public.audit_events` (M9): append-only record of every change and, since M39, of every view of client or care data by a manager, written in the same transaction.
  - `id` (bigint identity, primary key): the exact order of events; events in one transaction share a time.
  - `agency_id`: the tenant wall. Every read filters on it. An agency with events cannot be deleted.
  - `occurred_at`: when.
  - `source` (`app`, `operator`, `system`): separates what a person did in the app from what an operator did. `system` is reserved.
  - `actor_membership_id`: who did it; null for operator and system.
  - `action`: a short code such as `member.deactivated`.
  - `subject_type`, `subject_id`: what kind of thing it was done to (`member`, `agency`, since M12 `client`, since M15 `staff_profile`, and since M20 `held_record`), and which one. No foreign key on `subject_id`, because it can point at different tables.
  - `details`: extra facts as ids and codes only, never names.

### Row rules

- `audit_events_actor_same_agency_fkey`: the actor is a membership of the same agency (composite foreign key; a null actor is allowed).
- `audit_events_source_check`: one of the three sources.
- `audit_events_actor_matches_source_check`: an `app` event names its actor; operator and system events never do.
- `audit_events_action_check`, `audit_events_subject_type_check`: lower-case codes (`word.word`, `word`).
- `audit_events_details_object_check`, `audit_events_details_size_check`: `details` is a JSON object of at most 2,048 bytes.

### Indexes

- `audit_events_feed_idx` (agency, newest first): the agency's activity feed.
- `audit_events_actor_idx` (agency, actor, newest first): what one person did; also serves the actor foreign key.
- `audit_events_subject_idx` (agency, subject type, subject id): the history of one member or agency.

### Protection

- `audit_events_immutable()` with triggers `audit_events_no_update_delete` (row) and `audit_events_no_truncate` (statement): any update, delete or truncate fails with "Audit events cannot be changed or deleted", on every path, `postgres` included.
- Grants: `authenticated` may only select. `anon` has nothing. `service_role` may select but not insert, update, delete or truncate (the user's decision, 2026-12-10).
- `audit_events_read` (policy): an active member of the agency sees events whose actor is them or anyone beneath them; events with no actor only if they are an admin. Platform staff, `anon`, other agencies and deactivated callers see nothing.

### Helpers (schema `private`)

- `my_team_ids()` (M9): the caller's membership id and everyone beneath them, built on `subtree`. An inactive caller gets none. Callable by `authenticated` so the policy can use it.
- `record_audit(agency, source, actor, action, subject type, subject id, details)` (M9): the only writer, one insert. Called from inside the functions that make a change, and by `log_view` for a view (section 13). No API role can call it.

## 6. Clients (the people the agency cares for)

Rules, statuses, who can do what and the erasure procedure are in [clients.md](clients.md).

### Table

- `public.clients` (M11): the minimum needed to schedule visits and geostamp them.
  - `id`: permanent client id; later client records point at it.
  - `agency_id`: the tenant wall. An agency with clients cannot be deleted.
  - `display_name`, `preferred_name`: what staff see, and what the client likes to be called.
  - `date_of_birth`: identification; age rules later.
  - `address_line1`, `address_line2`, `town`, `postcode`: where visits happen.
  - `latitude`, `longitude`: the geostamp point (both or neither).
  - `status` (`active`, `on_hold`, `discharged`): whether visits can be scheduled.
  - `responsible_member_id`: the coordinator or manager answerable for the client's care overall (not who visits on a day).
  - `created_at`, `updated_at`: housekeeping.

### Row rules

- `clients_agency_id_id_key` (unique `(agency_id, id)`): lets later client tables link with `(agency_id, client_id)`, so they cannot point at another agency's client.
- `clients_responsible_same_agency_fkey`: the responsible person is a member of the same agency (composite foreign key).
- `clients_display_name_check`, `clients_preferred_name_check`, `clients_address_line1_check`, `clients_address_line2_check`, `clients_town_check`, `clients_postcode_check`: a real character, at most 200 (postcode 12); optional ones may be empty.
- `clients_date_of_birth_check`: not in the future.
- `clients_location_pair_check`, `clients_latitude_check`, `clients_longitude_check`: both or neither, and on the globe.
- `clients_status_check`: one of the three statuses.

### Indexes

- `clients_status_idx` (agency, status): the dashboard's lists by status.
- `clients_responsible_idx` (agency, responsible person): "my clients", moving clients when someone is deactivated or demoted, and the membership-side rule check; also serves the foreign key.
- `clients_postcode_idx` (agency, postcode): grouping clients by area for rotas.

### Triggers

- `clients_set_updated_at` (M11): stamps `updated_at`, reusing `set_updated_at` (M1).
- `client_id_immutable()` with trigger `clients_id_immutable` (M11, added after review): a client's id can never be changed, on any path, the service role and the SQL editor included, because the audit history and erasure requests identify the client by it.
- `copy_carer_client_details()` with trigger `clients_copy_carer_details` (M25): when a client is added or one of the 11 copied columns changes, writes its copy in `carer_client_details`, on every path. Status and responsible-person changes do not fire it.
- `check_client_responsible()` (M11): the commit-time rule, a client's responsible person is active and not a carer. Holds the member's row `FOR SHARE`.
  - `clients_responsible`: deferred constraint trigger on `clients`, when a client is added or its responsible person or agency changes. Not on detail or status edits.
  - `memberships_client_responsible`: deferred constraint trigger on `memberships`, when a status or role changes. A member deactivated on the operator path (no signed-in user) may keep their clients, so `contain_agency` still works (the user's decision, 2026-12-10); becoming a carer is refused on every path.

### Protection

- No policy and no rights for signed-in users or `anon`: nobody reads the table through the API. `clients_read` was dropped in M41; managers use the functions in section 13.
- Grants: `authenticated` has nothing (since M41). `anon` has nothing. `service_role` keeps select, insert and update but cannot delete or truncate (the user's decision, 2026-12-10), so a client is deleted only through `erase_client`.
- **Never published** (`sync_guard_test.sql` S07): PowerSync's first copy of a table reads every column. The 11 columns a phone may receive are copied to `carer_client_details` (M25, section 10). Carers still have no API read of `clients`. See [visits.md](visits.md).

### Helper (schema `private`)

- `assert_client_fields(...)` (M12): the field checks shared by `add_client` and `update_client_details`, with plain messages. Not callable from the API.

### Functions

- `public.add_client(...)` (M12): an active coordinator or above adds a client whose responsible person is the caller or below them, active, not a carer. Starts `active`. Records `client.added`.
- `public.update_client_details(client, ...)` (M12): the responsible person or anyone above them replaces the nine detail fields. Blank optional fields are saved as empty; a call that changes nothing writes no event. Records `client.updated` with the changed column names.
- `public.set_client_status(client, status)` (M12): same authority; any move between the three statuses. Records `client.status_changed`.
- `public.change_client_responsible(client, new person)` (M12): the current and the new responsible person must both be in the caller's branch; the new one active and not a carer. Records `client.responsible_changed`.
- `private.erase_client(client, request ref)` (M12): the operator's one way to delete a client. Service role only, discharged clients only, with a reference such as `ERASE-2027-001`. Deletes everything that points at the client (later tasks add their tables at its `-- ERASE:` marker), then the client, and records `client.erased` (operator). Since M21 the client's held records are emptied (content, client and dismiss note), not deleted. Since M23 it first deletes the client's visits, cancelled ones included, and since M25 the client's copy in `carer_client_details`. Since M28 the events of those visits go first, and since M33 the answers and tasks of the visits before them, and the client's usual tasks after the visits. Refuses an id that was already erased (added after review), so a reused id cannot be erased by a retry.
- `private.discharge_client(client, request ref)` (M17): the operator's discharge for when nobody in the agency can act (for example after containment). Service role only, any agency (the user's decision, 2026-12-11), with a reference such as `DISCH-2027-001`. Takes the agency lock, refuses unknown and already-discharged clients, changes only the status, and records `client.operator_discharged` (operator). Does not trip the responsible-person rule, which fires only when the responsible person or agency changes.
- Unknown clients, other agencies' clients and clients outside the caller's branch all get "You cannot change this client".

## 7. Staff profiles (working details about each staff member)

Rules, who can do what and the messages are in [staff-profiles.md](staff-profiles.md).

### Table

- `public.staff_profiles` (M14): at most one row per member, created the first time something is set; no row means nothing recorded yet.
  - `membership_id` (primary key): the member; permanent.
  - `agency_id`: the tenant wall. An agency with profiles cannot be deleted.
  - `phone`: a contact number (optional).
  - `contracted_hours_per_week`: the contracted hours, 0 to 168 (optional).
  - `weekly_hour_limit`: the weekly hours at which the system warns, never blocks; empty means the agency default (a later task).
  - `created_at`, `updated_at`: housekeeping.

### Row rules

- `staff_profiles_membership_same_agency_fkey`: the member belongs to the same agency (composite foreign key on `(agency_id, membership_id)`, on delete restrict).
- `staff_profiles_phone_check`: empty, or 7 to 20 characters of digits, spaces, `+ ( ) -`, at least 7 digits, no space at either end.
- `staff_profiles_contracted_hours_check`: 0 to 168.
- `staff_profiles_weekly_hour_limit_check`: more than 0, at most 168. Not tied to the contracted hours.

### Index

- `staff_profiles_agency_idx` (agency): the agency-wide list coordinators and above read, and the link to `agencies`. The primary key already serves one member's profile and the link back to `memberships`.

### Triggers

- `staff_profiles_set_updated_at` (M14): stamps `updated_at`, reusing `set_updated_at` (M1).
- `staff_profile_id_immutable()` with trigger `staff_profiles_membership_id_immutable` (M14): a profile's member can never be changed, on any path, the service role and the SQL editor included.

### Protection

- `staff_profiles_read` (policy): an active coordinator, manager or admin sees all of the agency's profiles; every active member sees their own. Deactivated members, other agencies, platform staff and `anon` see nothing.
- Grants: `authenticated` may only select (column grants). `anon` has nothing. `service_role` keeps select, insert and update but cannot delete or truncate (the same pattern as `clients`).

### Functions

- `public.update_staff_phone(member, phone)` (M15): yourself (any role) or someone strictly below you in the locked chain; the member must be active. Blank clears; spaces at either end are trimmed. A carer setting their own phone takes no agency lock. Records `staff_profile.phone_updated` (`by_self`, `cleared`).
- `public.update_staff_hours(member, contracted, limit)` (M15): an active manager or admin, for someone strictly below them in the locked chain; the owner alone may also set their own (the user's decision, 2026-12-11). Coordinators and carers never. The member must be active. Both values replaced together; null clears. Records `staff_profile.hours_updated` (`fields`).
- Both create the profile row the first time something is set, write no event when nothing changes, and never delete a profile. Unknown members, other agencies and anyone outside the caller's branch get "You cannot change this member".

## 8. Sync probe (throwaway, Task 9)

Purpose, the publication rule, the hosted PowerSync setup and how to remove it after G1 are in [sync-probe.md](sync-probe.md).

### Table

- `public.sync_probe` (M18): one short note a member typed on their phone. Exists only to prove sync; dropped after G1.
  - `id` (primary key): made on the phone, so a repeated upload can never create a second row.
  - `agency_id`: the tenant wall. An agency with notes cannot be deleted.
  - `membership_id`: who wrote it.
  - `note`: the note itself.
  - `corrects`: a correction points at the row it corrects (append-only; rows are never edited).
  - `device_created_at`: when the phone made it (may be long before upload).
  - `created_at`: when the server stored it; the phone cannot set it.

### Row rules

- `sync_probe_agency_id_id_key` (unique `(agency_id, id)`): lets a correction point only inside the same agency.
- `sync_probe_membership_same_agency_fkey`: the writer is a member of the same agency (composite foreign key).
- `sync_probe_corrects_same_agency_fkey`: a correction points at a row of the same agency (composite foreign key).
- `sync_probe_note_check`: at least one character that is not a space, at most 200.
- `sync_probe_not_own_correction_check`: a row cannot correct itself.

### Index

- `sync_probe_membership_idx` (agency, membership): "my notes", the sync stream's lookup, and the membership link.

### Triggers

- `sync_probe_immutable()` with triggers `sync_probe_no_update_delete` (row) and `sync_probe_no_truncate` (statement): any update, delete or truncate fails with "Sync probe rows cannot be changed or deleted", on every path, `postgres` and the service role included. Does not block `drop table`.
- `sync_probe_fence_writer()` with trigger `sync_probe_fence_writer` (M19, before each insert): fences a signed-in writer adding a row as themselves. Non-carers take the agency lock, carers don't. Then their own membership is re-read and held `FOR SHARE`, failing with "Your access changed while this request was running". It refuses anyone else itself: no membership ("You are not a member of an agency"), not active ("Your access changed while this request was running"), or a row that is not their own ("You can only add notes as yourself, in your own agency"); the policy stays as a second wall. One exception (M21): a row for another member goes through when the signed-in person accepted exactly that held record in the same transaction, so that `accept_held_record` can file it as the original author. Also since M21, an author's own insert takes the author lock first and is refused while that record is held or after it was dismissed ("This record is on the held shelf; it cannot be filed directly"; added after review). The privileged path is not fenced.

### Protection

- `sync_probe_read` (policy): an active member sees their own rows; an active coordinator, manager or admin sees all of the agency's rows. Deactivated members, other agencies, platform staff and `anon` see nothing.
- `sync_probe_insert` (policy): an active member adds rows only for their own agency and their own membership.
- Grants: `authenticated` may read and add (column grants; not `created_at`), never update or delete. `anon` has nothing. `service_role` may read only.
- Since M20 the phone's intended way in is `submit_probe_note` (section 9), which holds what cannot be filed. The app has used it since Task 13b. The direct insert stays open until the table is dropped.
- The one table signed-in users may insert into directly: PowerSync uploads the phone's queued writes through the API as the signed-in user, so RLS checks them. Inserts are fenced by `sync_probe_fence_writer` (M19).

### Publication

- `powersync` (M18, M24, M25, M29, M34, M38): `carer_client_details` (M25), `memberships`, `sync_probe`, `visit_events` (M29), `visit_notes` (M38), `visit_task_results` and `visit_tasks` (M34) and `visits` (M24). `clients`, `client_tasks`, `held_records` and `visit_event_extras` are never in it. PowerSync reads every change of every table in it, so adding a table is a decision for the user. `memberships` is there for the sync stream's lookup and is never sent to a phone. Rule in [sync-probe.md](sync-probe.md). Guarded by `sync_guard_test.sql` (Task 11).

## 9. Held records (what could not be filed)

The golden rule, the results and messages the phone gets, who can decide, the known gaps and how to add a real table are in [held-records.md](held-records.md).

### Table

- `public.held_records` (M20): one row per record a phone sent that could not be filed, kept until someone above the author decides. Rows are never deleted.
  - `id` (primary key): the held record's own id; people decide by it.
  - `agency_id`: the tenant wall. An agency with held records cannot be deleted.
  - `membership_id`: the author, whose phone sent it.
  - `target_table`: which kind of record it is, `sync_probe`, `visit_events` (since M27), `visit_task_results` (since M32) or `visit_notes` (since M36).
  - `record_id`: the record's own id, made on the phone.
  - `payload`: the record exactly as sent (when the visit is not known, without a location and, since M32, without any text that is not one of our codes; since M36 a note's words are removed and `text_removed` is set). Emptied only by erasure.
  - `client_id`: the client it is about, so erasure can find it. Always empty for the probe; for a visit event or a task answer, the visit's client whenever the visit is known. Signed-in users cannot read it (M27). Empty when the visit is not known.
  - `reason_code`: why it was held (`author_not_active`, `access_changed`, `agency_contained`, `invalid_record`, and since M27 `visit_not_assigned`, `already_recorded`).
  - `status`: `held`, `accepted` or `dismissed`.
  - `received_at`: when the server first received it; an accepted record keeps this time.
  - `decided_by`, `decided_at`: who decided, and when.
  - `dismiss_reason`: why it was dismissed (`entered_elsewhere`, `not_care_record`, `cannot_use_as_sent`, `other`).
  - `dismiss_note`: optional words from the person who dismissed it. Never in the audit log; emptied by erasure.

### Row rules

- `held_records_record_key` (unique `(agency_id, target_table, record_id)`): a repeated upload is recognised.
- `held_records_author_same_agency_fkey`, `held_records_decider_same_agency_fkey`, `held_records_client_same_agency_fkey`: the author, the decider and the client belong to the same agency (composite foreign keys).
- `held_records_target_table_check`, `held_records_reason_code_check`, `held_records_status_check`, `held_records_dismiss_reason_check`: only the values listed above.
- `held_records_payload_check`: a JSON object of at most 4,096 bytes, or empty.
- `held_records_dismiss_note_check`: at least one character that is not a space, at most 500.
- `held_records_decision_check`: the decision columns match the status.

### Indexes

- `held_records_author_idx` (agency, author, status): "my held records" and the limit per author; also serves the author foreign key.
- `held_records_client_idx` (agency, client; only rows with a client): erasure; also serves the client foreign key.

### Trigger

- `held_records_guard()` with triggers `held_records_guard_update_delete` (row) and `held_records_no_truncate` (statement) (M20): on every path, `postgres` included, refuses every delete and truncate, and every update except one decision or an erasure. Does not block `drop table`.

### Protection

- `held_records_read` (policy, narrowed in M41): an active member sees only the held records they sent. People strictly above the author use `list_held_records` and `read_held_record` (section 13). Everybody else sees nothing.
- Grants: `authenticated` may only select, and since M27 every column but `client_id`. `anon` has nothing. `service_role` may only select.
- Never in the `powersync` publication. Guarded by `sync_guard_test.sql` (S07).

### Functions

- `public.submit_probe_note(id, agency, member, note, corrects, device time)` (M20): the upload door for `sync_probe`. Returns `stored`, `duplicate`, `held` or `already_held`, with the reason code. Raises an error only when the record can be neither filed nor held (tampering, no membership, no id, too large, 100 already held). Records `held_record.created`.
- `public.accept_held_record(held record)` (M21): an active person strictly above the author files the record as the original author, with its original id and times. Refuses one that breaks a rule, was erased, or corrects a note not filed yet. Since M27 it also files visit events, marked `late_entry`; it refuses one whose visit does not exist or already has an event of that kind, and, when the visit is not the author's own, anyone who is not also the client's responsible person or above them. Since M32 it also files task answers, marked `late_entry`, with the same rule for another branch's visit; a correction waits for the answer it corrects. Since M36 it also files visit notes, marked `late_entry`, with the same rules (a correction waits for the note it corrects; a note whose words were removed can only be dismissed), and the event extras a held event carries. Records `held_record.accepted`.
- `public.submit_visit_event(...)` (M27): the upload door for `visit_events`, see section 10. Since M32 its limit is 500 held records per author, all kinds counted together (`submit_probe_note` stays at 100).
- `public.submit_task_result(...)` (M32): the upload door for `visit_task_results`, see section 11. Limit 500.
- `public.submit_visit_note(...)` (M36): the upload door for `visit_notes`, see section 12. Limit 500, counted with the others.
- `public.dismiss_held_record(held record, reason, note)` (M21): same authority; keeps the row with who, when and why. Since M36 a record linked to no client can only be dismissed without a note ("This record is not linked to a client; dismiss it without a note"), because erasure could never find the words. Records `held_record.dismissed`.
- Unknown records, other agencies' records and those outside the caller's branch all get "You cannot decide this record".

## 10. Visits (the plan, and what happened)

Rules, who can do what, what a phone receives, the window, the pre-real-data checkpoint and the stream proof are in [visits.md](visits.md).

### Table

- `public.visits` (M22): the PLAN of a visit (which client, who goes, when). What happened (check-in, check-out) is in `visit_events` (below). No status column; ids, times and codes only.
  - `id`: permanent visit id; visit events point at it.
  - `agency_id`: the tenant wall.
  - `client_id`: who the visit is for.
  - `assigned_member_id`: who does the visit (any active member in the scheduler's branch, themselves included).
  - `planned_start`, `planned_end`: when it is planned.
  - `created_by`, `created_at`: who scheduled it, and when.
  - `cancelled_at`, `cancelled_by`, `cancel_reason`: empty until cancelled; then when, who and a reason code.

### Row rules

- `visits_agency_id_id_key` (unique `(agency_id, id)`): lets visit events link with `(agency_id, visit_id)`, so they cannot point at another agency's visit.
- `visits_client_same_agency_fkey`, `visits_assigned_same_agency_fkey`, `visits_created_by_same_agency_fkey`, `visits_cancelled_by_same_agency_fkey`: the client and the three members belong to the same agency (composite foreign keys).
- `visits_planned_order_check`: the end is after the start.
- `visits_planned_length_check`: at most 24 hours (the user's decision, 2026-12-18).
- `visits_cancel_complete_check`: the three cancel fields are all empty or all set.
- `visits_cancel_reason_check`: `client_cancelled`, `client_unavailable`, `staff_unavailable`, `created_in_error` or `other`.

### Indexes

- `visits_assigned_idx` (agency, assignee): "my visits", the carer's read policy and the sync stream; also serves the assignee foreign key.
- `visits_client_idx` (agency, client): a client's visits and erasure; also serves the client foreign key.
- `visits_start_idx` (agency, planned start): the agency's visits by time (dashboard lists, later).

### Trigger

- `visits_guard()` with trigger `visits_guard` (M22): on every path, `postgres` included, the only change allowed is a first cancellation. The plan never changes and a cancelled visit never changes again. Does not block a delete, so `erase_client` can remove a client's visits. Phase 2 relaxes it for rota changes.

### Protection

- `visits_read` (policy, narrowed in M41): any active member sees only the visits assigned to them (cancelled ones included). Managers get the rest from section 13. Deactivated members, other agencies, platform staff and `anon` see nothing.
- Grants: `authenticated` may only select (column grants). `anon` has nothing. `service_role` may only select.
- A deactivated member's visits stay assigned (not cancelled or moved); a coordinator finds them with the query in [visits.md](visits.md).

### Functions

- `public.add_visit(client, assignee, planned start, planned end)` (M23): an active coordinator or above schedules a visit for an active client in their branch, for an active member in their branch (themselves included). At most 24 hours; past times allowed. Returns the new id. Since M31 it also copies the client's active usual tasks to the visit (section 11). Records `visit.added`.
- `public.cancel_visit(visit, reason)` (M23): the client's responsible person or anyone above them cancels a visit once, with a reason code, whatever the assignee's status. Since M28 it refuses a visit that has any event, and since M33 one with any answer to a task ("This visit has already started"). Records `visit.cancelled`.
- Unknown clients or visits, other agencies' and those outside the caller's branch get the same message ("You cannot schedule visits for this client", "You cannot change this visit").
- `private.erase_client` (new version in M23): deletes the client's visits before the client. Since M28 it deletes their events first, and since M33 their answers and tasks before those.

### Sync

- Published to `powersync` with all columns (M24).
- Streams in `backend/powersync/sync-rules.yaml`, all only while the membership is active: `my_visits` (own visits, 7 columns; cancelled ones included with `cancelled_at` since Task 16b), `my_visit_events` (the events the member wrote, 12 columns, Task 16b) and `my_visit_clients` (the 11 approved client columns from `carer_client_details`, for the clients of their visits).

### `visit_events` (what happened)

- `public.visit_events` (M26): one check-in or check-out, made on a phone. Append-only.
  - `id` (primary key): made on the phone, so a repeated upload is recognised.
  - `agency_id`: the tenant wall.
  - `visit_id`: which visit.
  - `membership_id`: the author, whose phone made it.
  - `kind`: `check_in` or `check_out`.
  - `occurred_at`: when it happened, by the phone's clock.
  - `received_at`: when the server first received it; a late entry keeps the time it was held. Trust it for ordering.
  - `latitude`, `longitude`: the raw location, same type as on `clients`. Distance comes in Phase 2.
  - `accuracy_m`: how exact the location is, in metres; empty when the phone does not say.
  - `location_unavailable`: true exactly when there is no location, so "none" is said out loud.
  - `late_entry`: true only when filed from the held shelf.
- `visit_events_visit_kind_key` (unique `(agency_id, visit_id, kind)`): one check-in and one check-out per visit; also serves the visit link.
- `visit_events_agency_id_key` (unique `(agency_id, id)`, M35): lets an event's extras link to it inside the same agency.
- `visit_events_visit_same_agency_fkey`, `visit_events_author_same_agency_fkey`: the visit and the author belong to the same agency (composite foreign keys).
- `visit_events_kind_check`, `visit_events_occurred_at_check` (a real moment, not "infinity"), `visit_events_location_check` (both coordinates or none, the flag says which, no accuracy without a location), `visit_events_latitude_check`, `visit_events_longitude_check`, `visit_events_accuracy_check` (0 or more).
- `visit_events_author_idx` (agency, author): "my events", the read policy and the sync stream; also serves the author foreign key.
- `visit_events_guard()` with triggers `visit_events_no_update_delete` (row) and `visit_events_no_truncate` (statement): refuses every change on every path, `postgres` included. One exception: while `erase_client` names a client in the transaction-only setting `kharis.erasing_client`, the events of that client's visits can be deleted. Does not block `drop table`.
- `visit_events_read` (policy, narrowed in M41): any active member sees only the events they wrote. Managers get the rest from section 13. Deactivated members, other agencies, platform staff and `anon` see nothing.
- Grants: `authenticated` may only select (column grants). `anon` has nothing. `service_role` may only select.
- **No writer-fence trigger**, unlike `sync_probe`: nobody may insert directly, so the door does the fencing.
- `private.visit_event_is_valid(kind, time, latitude, longitude, accuracy, unavailable)` (M27): the content rules in one place, for the door and for accept. Not callable from the API.
- `public.submit_visit_event(id, agency, member, visit, kind, time, latitude, longitude, accuracy, unavailable)` (M27; since M37 with three optional values at the end, see section 12): the one upload door. Returns `stored`, `duplicate`, `held` or `already_held`, with the reason code. An event for a cancelled visit is stored. Raises an error only in the cases listed in [held-records.md](held-records.md). Records `held_record.created` when it holds; storing writes no audit event.
- Published to `powersync` with all 12 columns (M29). Guarded by `sync_guard_test.sql` (S04, S10).

### `carer_client_details` (the phone's copy of client details)

- `public.carer_client_details` (M25, added in review): a copy of exactly the 11 client columns a carer's phone may receive, so PowerSync never reads `clients`. Why: PowerSync's first copy of a published table runs `SELECT *` and ignores a publication column list.
  - `client_id` (primary key): which client the copy belongs to; the stream sends it as `id`.
  - `agency_id`: the tenant wall.
  - `display_name`, `preferred_name`, `date_of_birth`: who the carer visits.
  - `address_line1`, `address_line2`, `town`, `postcode`: where to go.
  - `latitude`, `longitude`: the geostamp point.
- `carer_client_details_client_same_agency_fkey`: `(agency_id, client_id)` to `clients (agency_id, id)`, no cascade, so a client cannot be deleted directly while its copy exists.
- `copy_carer_client_details()` (trigger `clients_copy_carer_details` on `clients`): writes the copy, on every path (section 6).
- `carer_client_details_guard()` with trigger `carer_client_details_guard`: on every path, `postgres` included, refuses any insert or update that does not come from the copy trigger ("Carer client details are written only by the copy from clients"). A delete is allowed, for erasure.
- Protection: RLS on with no policy; `anon` and `authenticated` hold no rights at all (nobody reads it through the API); `service_role` may only select.
- Erasure: `erase_client` deletes the copy before the client (M25).
- Published to `powersync` with all 11 columns (M25). Guarded by `sync_guard_test.sql` (S04, S08, S09).

## 11. Care tasks (what is planned on a visit, and what the carer did)

Rules, who can do what, the messages, the upload door, the current answer, what a phone receives and the stream proof are in [care-tasks.md](care-tasks.md).

### Tables

- `public.client_tasks` (M30): a client's usual tasks. Never edited: retire one and add a new one.
  - `id`: the task's id.
  - `agency_id`: the tenant wall.
  - `client_id`: whose task.
  - `label`: the task in plain words. Free text about care, so never in the audit log.
  - `area`: the care area (nine from the old paper plan, plus `other`).
  - `sort_order`: the order on the list.
  - `created_by`, `created_at`: who added it, and when.
  - `retired_at`, `retired_by`: empty while active; then when, and who stopped it.
- `public.visit_tasks` (M30): the tasks of one visit, copied so the visit always shows what was planned. No `client_id`: the visit gives it.
  - `id`: what an answer points at.
  - `agency_id`: the tenant wall.
  - `visit_id`: which visit.
  - `source_task_id`: the usual task it was copied from; empty for a task of this visit only.
  - `label`, `area`, `sort_order`: copied, so they never change.
  - `created_by`, `created_at`: who put it on the visit, and when.
  - `withdrawn_at`, `withdrawn_by`: empty while it stands; then when, and who took it off.
- `public.visit_task_results` (M30): one answer to one task, made on a phone. Append-only.
  - `id` (primary key): made on the phone, so a repeated upload is recognised.
  - `agency_id`: the tenant wall.
  - `visit_id`, `visit_task_id`: which task of which visit.
  - `membership_id`: the author, whose phone made it.
  - `outcome`: `done` or `not_done`.
  - `reason`: a code for why it was not done; empty when done.
  - `corrects`: the author's own earlier answer that this one replaces.
  - `occurred_at`: when it happened, by the phone's clock.
  - `received_at`: when the server first received it; a late entry keeps the time it was held.
  - `late_entry`: true only when filed from the held shelf.

### Row rules

- `client_tasks_agency_id_id_key` (unique `(agency_id, id)`): lets a visit's task link to its usual task inside the same agency.
- `client_tasks_client_same_agency_fkey`, `client_tasks_created_by_same_agency_fkey`, `client_tasks_retired_by_same_agency_fkey`: the client and both members belong to the same agency (composite foreign keys).
- `visit_tasks_agency_visit_id_key` (unique `(agency_id, visit_id, id)`): lets an answer prove that the task is on that visit; also serves "this visit's tasks".
- `visit_tasks_source_once_key` (unique `(agency_id, source_task_id, visit_id)`): a usual task is on a visit at most once.
- `visit_tasks_visit_same_agency_fkey`, `visit_tasks_source_same_agency_fkey`, `visit_tasks_created_by_same_agency_fkey`, `visit_tasks_withdrawn_by_same_agency_fkey`: the visit, the usual task and both members belong to the same agency.
- `client_tasks_label_check`, `visit_tasks_label_check`: not blank, at most 200 characters.
- `client_tasks_area_check`, `visit_tasks_area_check`: only the ten areas.
- `client_tasks_sort_order_check`, `visit_tasks_sort_order_check`: 0 or more.
- `client_tasks_retired_complete_check`, `visit_tasks_withdrawn_complete_check`: when and who are both empty or both set.
- `visit_task_results_task_same_visit_fkey`: the task is on that visit, in that agency.
- `visit_task_results_author_same_agency_fkey`: the author belongs to the same agency.
- `visit_task_results_correction_key` (unique) with `visit_task_results_corrects_own_result_fkey`: a correction points only at the same author's answer to the same task. `visit_task_results_corrects_not_self_check`: never at itself.
- `visit_task_results_outcome_check`, `visit_task_results_reason_check` (a known reason exactly when not done), `visit_task_results_occurred_at_check` (a real moment, not "infinity").

### Indexes

- `client_tasks_client_idx`: "this client's tasks", erasure, and the client foreign key.
- `visit_task_results_task_idx`: "this task's answers", "has this visit any answer?", and the task foreign key.
- `visit_task_results_author_idx`: "my answers" (the read policy and the sync stream), and the author foreign key.
- `visit_task_results_corrects_idx`: "was this answer corrected?", and the correction foreign key.

### Triggers

All hold on every path, `postgres` included, and none blocks `drop table`. The one exception for deletes is `erase_client`, through the setting `kharis.erasing_client`, and only for that client's rows.

- `client_tasks_guard()` with triggers `client_tasks_guard_update_delete` (row) and `client_tasks_no_truncate` (statement): the only change allowed is retiring, once.
- `visit_tasks_guard()` with triggers `visit_tasks_guard_update_delete` and `visit_tasks_no_truncate`: the only change allowed is withdrawing, once.
- `visit_task_results_guard()` with triggers `visit_task_results_no_update_delete` and `visit_task_results_no_truncate`: nothing ever changes.

### Protection

- `client_tasks`: no policy and no rights for signed-in users. `client_tasks_read` was dropped in M41; managers use `read_client` (section 13).
- `visit_tasks_read` (policy, narrowed in M41): any active member, the tasks of the visits assigned to them.
- `visit_task_results_read` (policy, narrowed in M41): any active member, only the answers they wrote.
- Deactivated members, other agencies, platform staff and `anon` see nothing.
- Grants: `authenticated` may only select on `visit_tasks` and `visit_task_results` (column grants), and has nothing on `client_tasks` (since M41). `anon` has nothing. `service_role` may only select.

### Helpers (schema `private`, not callable from the API)

- `lock_task_manager()` (M31): checks the caller and does the fencing for the four task functions: an active coordinator or above, holding the agency lock.
- `lock_client_in_branch(client, actor)` (M31): locks the client and says whether their responsible person is the caller or below them.
- `assert_task_fields(label, area, order)` (M31): the field rules with plain messages.
- `task_result_is_valid(outcome, reason, time)` (M32): the content rules in one place, for the door and for accept.

### Functions

- `public.add_client_task(client, label, area, order)` (M31): adds a usual task and puts it on the client's open visits (not cancelled, not checked out, planned end in the future). Records `client_task.added`.
- `public.retire_client_task(task)` (M31): stops a usual task and withdraws it from the client's open visits where it has no answer yet. Records `client_task.retired`.
- `public.add_visit_task(visit, label, area, order)` (M31): adds a task to one visit, until it is cancelled or checked out. Records `visit_task.added`.
- `public.withdraw_visit_task(visit task)` (M31): withdraws one unanswered task from one visit, with the same time limit. Records `visit_task.withdrawn`.
- `public.submit_task_result(id, agency, member, visit, visit task, outcome, reason, corrects, time)` (M32, opened in M33): the one upload door. Returns `stored`, `duplicate`, `held` or `already_held`, with the reason code. An answer for a cancelled visit or a withdrawn task is stored. Storing writes no audit event; holding records `held_record.created`.

### Sync

- `visit_tasks` and `visit_task_results` are published to `powersync` with all their columns (M34). Guarded by `sync_guard_test.sql` (S04, S12, S13). `client_tasks` is never published (S07).
- Streams: `my_visit_tasks` (the tasks of the member's own visits, 8 columns) and `my_visit_task_results` (the answers the member wrote, 11 columns).

## 12. Visit notes and event extras (what the carer wrote, and more about a check-in)

Rules, the messages, the upload door, the current notes, what a phone receives and the stream proof are in [visit-notes.md](visit-notes.md).

### Tables

- `public.visit_notes` (M35): one free-text note about a visit, made on a phone. Append-only; a mistake is put right by a correction.
  - `id` (primary key): made on the phone, so a repeated upload is recognised.
  - `agency_id`: the tenant wall.
  - `visit_id`: which visit. No `client_id`: the visit gives it.
  - `membership_id`: the author, whose phone made it.
  - `body`: the words. Free text about care, so never in the audit log.
  - `corrects`: the author's own earlier note on the same visit that this one replaces.
  - `occurred_at`: when it was written, by the phone's clock.
  - `received_at`: when the server first received it; a late entry keeps the time it was held.
  - `late_entry`: true only when filed from the held shelf.
- `public.visit_event_extras` (M35): three more facts about a check-in or check-out. A separate table so `visit_events` keeps its 12 published columns; never published.
  - `event_id` (primary key): the event it belongs to; at most one row per event.
  - `agency_id`: the tenant wall.
  - `device_id`: the app's install id (not a hardware id), so a manager can see when check-in and check-out came from different phones (flag in Phase 2).
  - `location_reason`: why there is no location (`permission_denied`, `location_off`, `timed_out`, `no_provider`, `other`); may be empty.
  - `is_mock`: the phone said the location came from a mock-location app.

### Row rules

- `visit_notes_correction_key` (unique `(agency_id, visit_id, membership_id, id)`) with `visit_notes_corrects_own_note_fkey`: a correction points only at the same author's note on the same visit. `visit_notes_corrects_not_self_check`: never at itself.
- `visit_notes_visit_same_agency_fkey`, `visit_notes_author_same_agency_fkey`: the visit and the author belong to the same agency (composite foreign keys).
- `visit_notes_body_check`: at least one character that is not a space, at most 1,500 characters and 3,000 bytes counted as sent (UTF-8, written as JSON, without the surrounding quotes), so any valid note fits the 4,096-byte upload cap (review fix).
- `visit_notes_occurred_at_check`: a real moment, not "infinity".
- `visit_event_extras_event_same_agency_fkey`: the event belongs to the same agency.
- `visit_event_extras_location_reason_check`: only the five codes.
- `visit_event_extras_not_empty_check`: a row holds at least one fact.

### Indexes

- `visit_notes_author_idx` (agency, author): "my notes", the read policy and the sync stream; also serves the author foreign key.
- `visit_notes_corrects_idx`: "was this note corrected?", and the correction foreign key.
- The correction key also serves "this visit's notes" and the visit foreign key.

### Triggers

All hold on every path, `postgres` included, and none blocks `drop table`. The one exception for deletes is `erase_client`, through the setting `kharis.erasing_client`, and only for that client's rows.

- `visit_notes_guard()` with triggers `visit_notes_no_update_delete` (row) and `visit_notes_no_truncate` (statement): nothing ever changes ("Visit notes cannot be changed or deleted").
- `visit_event_extras_guard()` with triggers `visit_event_extras_no_update_delete` and `visit_event_extras_no_truncate`: the same ("Visit event extras cannot be changed or deleted").
- `visit_event_extras_check_reason()` with trigger `visit_event_extras_reason_on_insert`: refuses a reason for no location on an event that has a location.

### Protection

- `visit_notes_read` (policy, narrowed in M41): any active member, only the notes they wrote. Managers get the rest from `read_visit` (section 13).
- `visit_event_extras_read` (policy, narrowed in M41): any active member, only the extras of events they wrote.
- Deactivated members, other agencies, platform staff and `anon` see nothing.
- Grants: `authenticated` may only select (column grants). `anon` has nothing. `service_role` may only select.

### Helper (schema `private`, not callable from the API)

- `visit_note_is_valid(body, time)` (M36): the content rules in one place, for the door and for accept.

### Functions

- `public.submit_visit_note(id, agency, member, visit, body, corrects, time)` (M36, opened in M37): the one upload door. Returns `stored`, `duplicate`, `held` or `already_held`, with the reason code. A note for a cancelled visit is stored. When the visit is not known the note is held without its words (`text_removed`). Storing writes no audit event; holding records `held_record.created`.
- `public.submit_visit_event(..., device id, location reason, is mock)` (M37): the event door with three optional values at the end, so an older phone's 10-value call still works. The extras never make an event held: an unknown reason becomes `other`, a reason sent with a location is dropped, and the event is always filed. A held event keeps its cleaned extras in its content, and accept files them.
- A note does NOT stop `cancel_visit`; only events and task answers do (owner decision; on the Phase 2 list).
- `erase_client` (M37) deletes the client's event extras before their events and notes before their visits.

### Sync

- `visit_notes` is published to `powersync` with all 9 columns (M38). Guarded by `sync_guard_test.sql` (S04, S14). `visit_event_extras` is never published (S07).
- Stream: `my_visit_notes` (the notes the member wrote, 9 columns).

## 13. Manager reads (how managers see client and care data)

What each function returns, its limits, its words and what is logged are in [manager-reads.md](manager-reads.md).

### Views (schema `private`, no API role can read them)

- `current_task_results` (M39): the one answer to each visit task that counts (corrected answers left out, then the newest). One place for the rule.
- `current_visit_notes` (M39): the notes that count: every note no other note corrects.

### Helpers (schema `private`, not callable from the API)

- `manager_reader()` (M39): the caller's membership when they are an active coordinator or above; otherwise a refusal in plain words. The first step of every read.
- `log_view(reader, action, subject type, subject id, details)` (M39): the last step. Checks the caller again and holds their row, then writes one event through `record_audit`. If it fails, the caller gets no data.

### Functions

All answer with one json document, write exactly one audit event for each call, and take no agency lock.

- `public.list_visits(from, days)` (M39): the agency's visits on 1 to 7 days, with names, times and counts. Records `visit_list.viewed`.
- `public.read_visit(visit)` (M39): one visit in full. Records `visit.viewed`, about the client.
- `public.read_client(client)` (M39): one client's details and usual tasks. Records `client.viewed`.
- `public.list_clients()` (M39): every client of the agency, name and status only. Records `client_list.viewed`.
- `public.list_clients_to_schedule()` (M39): the clients the caller may add a visit for. Records `client_list.viewed`.
- `public.list_held_records(status, after)` (M40): held records of people below the caller, without content, 200 a page. Records `held_record_list.viewed`.
- `public.read_held_record(held record)` (M40): one of them with its content. Records `held_record.viewed`.

## 14. Tests

All in `backend/supabase/tests/database/`, pgTAP. Each file runs in a transaction and rolls back. Fake `@test.local` data only.

2,026 tests in 48 files (Task 19a).

- `tenancy_isolation_test.sql` (41): two agencies and a platform staff member.
  - 01–03 setup: default settings rows, carers app-only, bad time zone rejected.
  - 04–15 reads cannot cross agencies; carers see only themselves; anon sees nothing.
  - 16–28 writes and escalation: no cross-agency edits, no self-promotion, no direct membership writes, platform staff table unreachable.
  - 29–31 platform staff: read configuration, not memberships, no edits.
  - 32–41 recovery, settings fencing (as `postgres`, RLS bypassed), containment.
- `staff_hierarchy_test.sql` (72): several agencies built through `create_owner` and `add_member`.
  - S01–S17 structure rules on the privileged path, including no cycles.
  - A01–A32 `add_member`: who can add whom, stale actors, wrong users, anon, required names.
  - T01–T11 `my_team`: ordering, branches invisible, paths, inactive callers.
  - L01–L07 the 50-level limit (S8).
  - D01–D03 no direct update, insert or delete on memberships.
- `isolation_level_test.sql` (2): containment and staff-tree changes refuse REPEATABLE READ. Separate file because the isolation level is fixed when the transaction starts.
- `member_changes_test.sql` (74): the tree A > B > C > carer, A > D > E, plus a carer directly under B, a second agency, an admin-under-admin agency, an agency with a privileged-deactivated manager, a 50-level chain, and an agency where an operator moves a coordinator to another branch.
  - R01–R22 `rename_member`: who may rename whom, self-renames (carer and owner included), the generic error, blank names, deactivated actors and targets, anon.
  - V01–V22 `deactivate_member`: who may deactivate whom, the team moving up (deactivated reports too), priorities, admin under admin, no deactivated managers left, the structure rules still hold.
  - W01–W12 `reactivate_member`: who may reactivate whom, back under the recorded manager, up to the nearest active ancestor after a privileged change, and the S8 safety net (planted by switching the structure trigger off inside the rolled-back test, because such a tree cannot be built legitimately).
  - X01–X02 anon cannot call deactivate or reactivate.
  - Y01–Y03 when the target's manager was deactivated through the privileged path, the team moves to the nearest active person above, never to a deactivated manager.
  - N01–N13 authority comes from current rows: after an operator's move, the old manager is refused and the new one allowed (rename, deactivate, reactivate); `lock_chain` order and unknown ids; the new helpers are not callable from the API.
- `reassign_test.sql` (46): Agency A as in the brief (A > B, C; C > D; B > C1, C2; carers), plus an admin branch, a second agency and a 48-level chain.
  - H01–H25 every refusal and its message, anon, the 50-level refusal, and that refused moves change nothing.
  - G01–G21 the user's example (D to B, then to A), carer moves, an invited carer, admin under admin, priority recompute, the exact level-50 boundary, structure checks after each batch, and no deactivated managers.
- `role_change_test.sql` (53): Agency A as in the brief (A > B, C, E, G, P1; B > C1, C2, C3; C > D; P1 > P2, M, M2; carers), with invited and deactivated members, a second agency, and two planted shapes (a carer at level 51, a manager under a manager) for the safety nets.
  - R01–R19 every refusal and its message, anon, the 50-level and "outrank" safety nets, and that refused changes change nothing.
  - D01–D15 demotions: to carer (all reports move, deactivated ones too), manager to coordinator (coordinators move, carers stay), admin to manager (admins and managers move), a manager with no reports, plus an admin promoting a manager to admin.
  - P01–P18 promotions: a carer moves to the nearest person who can manage them (not the owner), stays when their manager can manage the new role, an invited carer, coordinator to manager, manager to admin. A structure check after every change.
  - F01 no member has a deactivated manager.
- `member_changes_isolation_test.sql` (4): the four member-change functions refuse REPEATABLE READ. Message strings updated in Task 8 to the generic text (approved by the user).
- `role_change_isolation_test.sql` (1): `change_member_role` refuses REPEATABLE READ. A new file because the existing isolation files are not edited. Message string updated in Task 8 to the generic text (approved by the user).
- `audit_events_test.sql` (35): Agency A (owner, an admin, two manager branches, coordinators, carers, a deactivated coordinator), Agency X and a platform staff user, with planted `test.planted` events so later wiring does not change the results.
  - P01–P14 no API writes, `anon` and the service role cannot call `record_audit`, the service role can read but not insert, update, delete and truncate refused for `postgres`, RLS on.
  - C01–C09 every row rule: bad codes, source and actor mismatches, non-object and oversized `details`, an actor from another agency.
  - V01–V12 who sees what: owner, admin, each manager's branch, coordinators, carer, deactivated caller, another agency, platform staff, and `my_team_ids`.
- `audit_wiring_test.sql` (27): Agency A and Agency Y (created and contained by an operator).
  - W01–W13 each function writes exactly one event with the catalogue's details and an unchanged return value; containment of an unknown agency writes none.
  - F01–F06 refused calls (not allowed, generic error, stale actor, refused after the locks) write no event.
  - K01–K03 every event has exactly its catalogue keys, all eight actions occur, and no `details` contain a name.
  - G01–G04 the functions' grants are unchanged.
  - S01 a carer sees exactly their own event through the API.
- `clients_test.sql` (61): Agency A (owner, admin, two manager branches with coordinators and carers, a deactivated coordinator), Agency X and a platform staff user; fixture clients inserted on the operator path.
  - P01–P11 protection: no direct writes for signed-in users, nothing for `anon`, the service role can read but not delete or truncate, RLS on, and nobody can change a client's id.
  - C01–C17 every row check, and a complete valid client.
  - R01–R09 the commit-time rule: carers and deactivated members refused as responsible, a responsible coordinator made a carer refused on every path, a signed-in deactivation refused, the operator-path deactivation allowed (and the client still editable).
  - U01 `updated_at` is set by the trigger.
  - V01–V12 nobody reads the table directly (since M41). V13–V23 who gets what from the functions: owner, admin, managers and coordinators all of the agency's clients; carers, deactivated members, other agencies and platform staff do not.
- `client_functions_test.sql` (82): Agency A as above plus a second deactivated coordinator, Agency X, and a login with no membership. Each call's result and events are stored, then checked.
  - A01–A18 `add_client`: who may add, the branch, inactive and carer refusals, plain field messages, blank optional fields saved as empty.
  - U01–U15 `update_client_details`: only changed columns listed, no event and no row change when nothing changed (resent coordinates included), the generic error.
  - S01–S07 `set_client_status`: every move, discharged back to active included; same and unknown statuses refused.
  - R01–R13 `change_client_responsible`: the both-sides branch rule and its refusals; authority follows the new responsible person.
  - F01–F05 stale (deactivated) callers and a login with no membership.
  - E01–E14 `erase_client`: service role only, every refusal, the operator event with only `request_ref`, the row gone, no audit row holding the client's name, address or date of birth, other clients untouched, and an erased id never erased again.
  - K01–K04 every client event has exactly its catalogue keys; all five actions occur; no names or addresses in details.
  - G01–G05 the grants.
- `client_follow_test.sql` (19): Agency A with clients on several coordinators and managers (one manager deactivated on the operator path), and Agency Y.
  - N01–N02 the safety net: copies of the two functions with the client move cut out are refused at commit.
  - D01–D07 deactivation moves the clients to the receiver of the reports (the nearest active person), one event each; no change for a member with no clients; reactivation does not move them back.
  - R01–R06 demotion to carer moves clients; promotions and other demotions do not; `moved` still counts members only.
  - C01–C02 containment of an agency with clients still works.
  - G01–G02 the replaced functions' grants are unchanged.
- `staff_profiles_test.sql` (40): Agency A (owner, admin, two manager branches with coordinators and carers, a deactivated coordinator with a profile, a carer with none), Agency X and a platform staff user; fixture profiles inserted on the operator path.
  - P01–P11 protection: no direct writes for signed-in users, nothing for `anon`, the service role can read but not delete or truncate, RLS on, and nobody can change a profile's member.
  - C01–C15 every row check (phone characters, length, digits, spaces at the ends; hours and limit bounds; another agency's member) and valid profiles, a limit below the contracted hours included.
  - U01 `updated_at` is set by the trigger.
  - V01–V13 who sees what: owner, admin, managers and coordinators see all of the agency's profiles; a carer sees only their own; a carer with none, deactivated members, other agencies, `anon` and platform staff see nothing.
- `staff_profile_functions_test.sql` (57): Agency A (owner, admin, three managers, one deactivated; coordinators and carers, one coordinator deactivated with a profile), Agency X, and a login with no membership. Each call's result and events are stored, then checked.
  - N01–N21 `update_staff_phone`: carers set and clear their own, trimming, coordinators and managers below them only, no siblings or anyone above, deactivated and other-agency targets, bad phones, stale callers, no row created by a clear, `anon`.
  - H01–H28 `update_staff_hours`: managers and the owner below them only, only changed columns listed, values compared as stored, coordinators and carers refused, nobody sets their own except the owner, deactivated and other-agency targets, bad values, stale callers, `anon`.
  - D01–D02 a deactivated member's profile stays readable and unchanged.
  - K01–K04 every staff_profile event has exactly its catalogue keys; both actions occur; no digit in any event's details; `fields` holds only column codes.
  - G01–G02 the grants.
- `cleanup_test.sql` (25): 01–04 the dropped helpers are gone and nothing mentions them, `move_reports_to` stays; 05–07 the generic message; 08–25 the platform-staff guard both ways on every path, normal changes still work, and the guards' grants.
- `client_isolation_test.sql` (1): `set_client_status` refuses REPEATABLE READ with the generic message.
- `platform_staff_isolation_test.sql` (2): a membership's login change and a platform-staff write refuse REPEATABLE READ with the generic message (added after review).
- `operator_discharge_test.sql` (24): Agencies A, X and a contained Agency C. 01–04 grants; 05–11 refusals and no event; 12–19 a valid call changes only the status and writes exactly one event, other clients untouched; 20–21 from on hold; 22 a contained agency; 23–24 the responsible-person rule still holds.
- `sync_probe_test.sql` (60): Agency A (owner, manager, coordinator, two carers, a carer deactivated on the operator path), Agency B (owner, carer) and a platform staff user; fixture rows inserted on the operator path.
  - H01–H05 `current_membership_id`: own id while active, nothing for a deactivated member or platform staff, the grants.
  - P01–P15 protection: RLS on, the column grants, no update, delete or truncate for anyone (the trigger stops `postgres`), the service role reads only, `anon` cannot add.
  - V01–V10 who sees what: owner, manager and coordinator see the whole agency; carers only their own; deactivated members, the other agency's rows, platform staff and `anon` nothing.
  - I01–I22 adding rows: own rows accepted; another member's id, another agency, a coordinator writing for a carer, deactivated members and platform staff refused; blank and 201-character notes refused, 200 accepted; `created_at` not settable; a repeated id fails with `23505` and makes no second row; corrections only within the agency, never to a missing row or itself.
  - F01–F06 the writer fence: before each insert, security definer, not callable, coordinator and owner still add, the privileged path not fenced. The race itself needs two connections and is not covered by any test in the repository yet; the planned two-connection concurrency check script (a later task) should cover it.
  - B01–B02 the publication lists only `carer_client_details`, `memberships`, `sync_probe`, `visit_events` (since Task 16b), `visit_notes` (since Task 18b), `visit_task_results`, `visit_tasks` (since Task 18) and `visits` (since Task 16) and is not "all tables".
- `carer_attack_test.sql` (63): two identical agencies built through the real functions (owner, manager, two coordinators of whom one is deactivated, two carers; profiles, a client, events, `sync_probe` rows, one held record and, since Task 16, one visit each for the two carers, with one check-in each since Task 16b and one usual task, its copies and an answer each since Task 18, and one note per visit and extras per event since Task 18b; the `carer_client_details` decision row expects permission denied for everyone). Every attempt is undone straight after it runs. The rule itself is in [ci.md](ci.md).
  - D01–D03 the decision guard: a new table needs a row in `pg_temp.carer_expected`; no stale rows; RLS on.
  - R01–R05 what Carer 1, a coordinator and a deactivated member see in every table; `anon` sees nothing.
  - W01–W16 the exact write rights, and every delete, update and insert refused; `sync_probe` own-row only.
  - F01–F29 the RPCs and private helpers that may be called (F01: 32 RPCs since Task 19a, the seven logged reads added), the operator functions refused, and the carer's refusals and self-service; F24–F26 nobody decides their own or another agency's held record, or sends a note as someone else; F27 nor a visit event; F28 nor a task answer; F29 nor a visit note.
  - P01–P03 no privilege on private tables or public sequences.
  - K01–K07 (since Task 19a) the kind of every function: logged read, staff read, upload door or write. K02, K03 what it may return; K04–K07 every logged read goes through `log_view`, leaves exactly one event with the decided details, and gives no data when the log cannot be written.
- `sync_guard_test.sql` (14): S01–S03 no "all tables" or whole-schema publication; S04 `powersync` holds exactly `carer_client_details`, `memberships`, `sync_probe`, `visit_events`, `visit_notes` (since Task 18b), `visit_task_results`, `visit_tasks` and `visits`; S10, S11 the exact columns of `visit_events` and `visits` (since Task 16b); S12, S13 those of `visit_tasks` and `visit_task_results` (since Task 18); S05 no other publication carries a table; S06 why `memberships` is there; S07 audit events, staff profiles, held records (since Task 16) `clients` and (since Task 18) `client_tasks` and (since Task 18b) `visit_event_extras` are never published; S08 `carer_client_details` holds exactly the 11 approved columns; S09 it is published with exactly those 11 (S08 and S09 added in Task 16); S14 the exact 9 columns of `visit_notes` (since Task 18b).
- `held_records_test.sql` (94): Agency A (owner, manager, two peer coordinators, four carers, one deactivated by their coordinator), Agency B, a contained Agency C and a platform staff user.
  - P01–P22 protection: read only for signed-in users and the service role, nothing for `anon`, no delete or truncate for `postgres`, only a decision or an erasure may change a row, in no publication, the grants.
  - C01–C14 every row check, an author from another agency, and the same record twice.
  - S01–S33 `submit_probe_note`: stored, duplicate, held and already held; tampering stores nothing; a contained agency; every kind of invalid record is held; an oversized one is refused.
  - M01–M05 the limit of 100 held records; valid notes are still filed at the limit.
  - V01–V13 who reads the table directly: only the author (since M41). V14–V20 who opens a record with `read_held_record`: everyone above the author; not peers, people lower down, deactivated members, other agencies or the author.
  - The race behind `access_changed` needs two connections and is not covered; the planned two-connection script should cover it.
- `held_record_decisions_test.sql` (75): Agency A (owner, two managers, three coordinators and three carers, some deactivated), Agency B, a platform staff user and two discharged clients.
  - G01–G04 the grants.
  - A01–A14 accept: filed as the original author with the original times, one event with exactly its keys, a correction waits for its original, invalid notes refused.
  - D01–D12 dismiss: the row and content stay, the reasons and the note, and no event holds text from a note; since Task 18b D01 dismisses without a note and D12 proves a record linked to no client refuses a note.
  - K01–K05 a record is decided once.
  - W01–W17 who can decide: everyone strictly above the author, and nobody else.
  - F01–F06 the fence's one exception, and that a direct insert cannot use it. F07–F13 (added after review) a reactivated author cannot file a held or dismissed note directly, an accepted one gives the duplicate error, and a direct insert takes the author lock.
  - E01–E10 erasure empties a client's held records and keeps the rows and events; an erased record can only be dismissed, without a note.
- `held_records_isolation_test.sql` (3): the three held record functions refuse REPEATABLE READ with the generic message.
- `visits_test.sql` (55): Agency A (owner, manager, coordinator, two carers; two clients; three visits, one cancelled), Agency B and a platform staff user; fixture visits inserted on the operator path.
  - P01–P06 protection: RLS on, select only on the 11 columns, nothing for `anon`, the service role reads only.
  - K01–K11 every link and check: another agency's client, assignee, scheduler or canceller; end not after start; more than 24 hours (exactly 24 accepted); bad and half-filled cancellations.
  - G01–G10 the guard on every path: the plan never changes, one cancellation allowed, a cancelled visit never changes, a delete still works.
  - R01–R12 who reads directly: everybody only the visits assigned to them (cancelled included); another agency, platform staff and `anon` nothing. R13–R16 owner, manager and coordinator get all from `list_visits`, another agency only its own.
  - D01–D06 a deactivated carer's visits are unchanged and not cancelled, the coordinator still gets them from `list_visits` (D06), the carer sees none, and sees them again after reactivation.
  - W01–W06 no direct insert, update or delete through the API.
- `visit_functions_test.sql` (57): Agency A (owner, admin, manager, three coordinators of whom one is deactivated, four carers of whom one is deactivated; clients active, on hold, discharged and one to erase), Agency B and a platform staff user.
  - A01–A08 `add_visit` by coordinator, manager, admin and owner; assigning yourself; past times; exactly 24 hours; the saved row.
  - B01–B20 every refusal and its message; refusals make no visit.
  - C01–C14 `cancel_visit`: who may cancel, twice refused, bad reasons, carers, other agencies and branches, deactivated callers, a deactivated assignee's visit.
  - K01–K06 the events' exact details, one per accepted call, the exact shape of every visit event (K05, added in review), no text.
  - E01–E05 erasure deletes the client's visits, leaves others alone, keeps the events.
  - G01–G04 the grants.
- `visits_isolation_test.sql` (2): `add_visit` and `cancel_visit` refuse REPEATABLE READ with the generic message.
- `carer_client_details_test.sql` (24, added in review): Agency A (owner, two coordinators, a carer; two clients added through `add_client`) and Agency B (owner, one client).
  - P01–P06 protection: RLS on, no rights for `authenticated` or `anon`, the service role reads only, exactly the 11 columns.
  - C01–C06 the copy follows its client: `add_client`, `update_client_details` and a direct operator update write it; `set_client_status` and `change_client_responsible` do not touch it; one equal copy per client.
  - G01–G03 the guard on every path: direct insert and update refused, a delete allowed.
  - R01–R04 no API read for a coordinator, a carer, the owner or `anon`.
  - E01–E03 erasure removes the copy and leaves other copies alone.
  - F01–F02 the composite key without cascade; a client cannot be deleted directly while its copy exists.
- `visit_events_test.sql` (57): Agency A (owner, manager, coordinator, two carers; two clients; four visits; three events), Agency B and a platform staff user; fixture events inserted on the operator path.
  - P01–P07 protection: RLS on, select only on the 12 columns, nothing for `anon`, the service role reads only, the guard not callable.
  - K01–K18 every link and check, a second check-in refused, a check-out without a check-in accepted, a repeated id refused.
  - G01–G08 the guard on every path, and exactly what the erase marker opens (G03 truncates with `cascade` since Task 18b, so the guard, not the extras' foreign key, refuses it).
  - R01–R14 who reads directly (only the author), a deactivated and reactivated author included. R15–R19 managers get them from `read_visit`.
  - W01–W05 no direct insert, update or delete through the API.
- `visit_event_upload_test.sql` (108): Agency A (owner, manager, three coordinators and four carers, two of them deactivated; visits for each), Agency B, a contained Agency C and a platform staff user.
  - P01–P04 protection and grants (P01 names the 13-value door since Task 18b).
  - S01–S12 what is stored, a cancelled visit's event included, with no audit event.
  - D01–D05 the same event sent twice.
  - H01–H26 every reason code, what the shelf keeps, the client link, and the location and unknown words left out when the visit is not known.
  - T01–T13 every error stores and holds nothing; the limit (500 since Task 18).
  - A01–A18 accept: the original author, id and times, marked late; every refusal changes nothing.
  - X01–X06 dismiss. W01–W10 who may decide. B01–B06 a visit of another branch: someone above both accepts. R01–R03 the client link is hidden; the content reaches those above through `read_held_record` only. V01–V05 who sees an accepted event.
- `visit_events_isolation_test.sql` (1): `submit_visit_event` refuses REPEATABLE READ with the generic message.
- `visit_event_rules_test.sql` (30): one agency, a client that stays and a client that is erased, whose events carry one unusual latitude so any trace can be counted.
  - C01–C10 a started visit cannot be cancelled; one whose event is only held can.
  - E01–E12 erasure: events and visits gone, held events emptied, no location left, the other client untouched, the guard closed again.
  - L01–L05 a phone that sends after the erasure brings no location back.
  - G01–G03 the replaced functions' grants are unchanged.
- `care_tasks_test.sql` (103): Agency A (owner, manager, coordinator, two carers; two clients, two visits, usual tasks, visit tasks and answers), Agency B and a platform staff user; fixture rows inserted on the operator path.
  - P01–P09 protection: RLS on, select only, nothing for `anon`, the service role reads only, the guards not callable.
  - K01–K40 every link and check of the three tables.
  - G01–G24 the three guards on every path, and exactly what the erase marker opens.
  - W01–W06 no direct writes through the API. R01–R15 who reads directly (`client_tasks` nobody). R16–R24 who gets them from `read_client` and `read_visit`.
- `care_task_functions_test.sql` (62): Agency A (owner, manager, three coordinators, one deactivated, and a carer; visits that are future, running, cancelled, checked out, past and late), Agency B and a platform staff user.
  - G01–G05 the grants. A01–A12 `add_client_task` and the visits it reaches. C01–C16 the tasks of one visit.
  - E01–E13 every refusal, which changes nothing. B01–B08 `retire_client_task`. D01–D05 `add_visit` copies the usual tasks.
  - K01–K03 the events' exact keys, who did it, and never a label.
- `task_result_upload_test.sql` (69): Agency A (owner, manager, two coordinators, four carers, one deactivated), Agency B, a contained Agency C and a platform staff user.
  - P01–P03 rights. S01–S10 what is stored. C01–C06 corrections and the current answer, a phone clock set back included.
  - H01–H18 every reason code and what the shelf keeps, unknown words left out when the visit is not known. T01–T13 every error stores and holds nothing; the limit of 500, all kinds counted together.
  - A01–A15 accept. D01–D04 who may decide, and dismiss.
- `task_result_rules_test.sql` (29): one agency, a client that stays and a client that is erased, whose labels and notes hold one unusual word so any trace can be counted.
  - C01–C10 an answered visit cannot be cancelled; one whose answer is only held can.
  - E01–E11 erasure: tasks and answers gone, held ones emptied, no words left, the other client untouched, the guards closed again.
  - L01–L04 a phone that sends after the erasure. G01–G04 the grants.
- `care_tasks_isolation_test.sql` (5): the four task functions and `submit_task_result` refuse REPEATABLE READ with the generic message.
- `visit_notes_test.sql` (82): Agency A (owner, manager, coordinator, two carers; a client, visits, notes and events with extras), Agency B and a platform staff user; fixture rows inserted on the operator path.
  - P01–P12 protection: RLS on, select only, nothing for `anon`, the service role reads only, the guards not callable.
  - K01–K16 every link and check of `visit_notes` (K15, K16 control characters counted as sent). X01–X09 those of `visit_event_extras`.
  - G01–G14 the two guards on every path, and exactly what the erase marker opens.
  - R01–R18 who reads directly (only the author). R19–R25 managers get them from `read_visit`. W01–W06 no direct writes through the API.
- `visit_note_upload_test.sql` (71): Agency A (owner, manager, two coordinators, carers, one deactivated), Agency B, a contained Agency C and a platform staff user.
  - P01–P03 rights. S01–S10 what is stored (S10: 1,500 quote marks fit). C01–C06 corrections and the current notes, a phone clock set back included.
  - H01–H18 every reason code and what the shelf keeps (H18: too many bytes as sent is held, not refused); the words removed when the visit is not known. T01–T13 every error stores and holds nothing; the limit of 500, all kinds counted together.
  - A01–A15 accept. D01–D06 who may decide, and dismiss.
- `visit_event_extras_test.sql` (30): one agency with carers, a client and visits.
  - P01–P03 the door. O01–O04 an older phone's 10-value call still works. N01–N04 newer builds store the extras.
  - K01–K05 the extras are cleaned, never a reason to hold. D01–D02 duplicates. H01–H02 held events carry their cleaned extras. A01–A03 accept files them.
  - R01–R04 who reads extras through the API (R04: the coordinator through `read_visit`). U01–U03 never published, never audited.
- `visit_note_rules_test.sql` (19): one agency, a client that stays and a client that is erased, whose notes hold one unusual word so any trace can be counted.
  - X01–X05 a note does not stop a visit being cancelled, and a manager still reads it (X05).
  - E01–E08 erasure: notes and extras gone, held notes emptied, no words left, the other client untouched, the guards closed again.
  - K01–K06 no note of why when dismissing an event or answer linked to no client.
- `visit_notes_isolation_test.sql` (2): `submit_visit_note` and the new `submit_visit_event` refuse REPEATABLE READ with the generic message.
- `manager_read_lists_test.sql` (72): Agency A (owner, admin, manager, coordinators, carers; visits around midnight and the clock changes, tasks, answers, notes) and Agency B.
  - S01 the fake data. L01–L08 the visit list. D01–D10, D17 which day a visit belongs to. D11–D16 the refused periods.
  - C01–C08 the two client lists; C08 the picker offers exactly the clients `add_visit` accepts.
  - B01–B05 5,000 rows arrive whole, 5,001 are refused. F01, F02 how the functions are made.
  - X, Y, Z (1 to 8 each) the refusals of the three functions. G01–G07 the log rows, and no names or words in any.
- `read_visit_test.sql` (33): R01–R18 what one visit holds and what counts. W01, W02 who may open it. X1–X8 the refusals. G01–G04 the log.
- `read_client_test.sql` (24): R02–R05 what one client holds. W01, W02 who may open it. N01, N02 somebody deactivated or made a carer during the read. E01, E02 an erased client. X1–X8, G01–G04 as above.
- `held_record_reads_test.sql` (55): L01–L11 the list and R01–R09 one record: only people strictly above the author, the same people who can decide. P01–P10 the pages. F01, F02, X, Y, G01–G06 as above.
- `direct_reads_closed_test.sql` (61): two agencies with one complete set of rows for each person.
  - O01–O28 each role reads exactly its own rows, table by table. K08–K11 a carer, a deactivated coordinator, another agency and platform staff.
  - C01–C06 the rights and rules that are left. C07 a new table that leads to a client or a visit needs a decision. C08 the phones' client copy gives nobody anything.
  - F01–F11 the functions still give managers the rest. P01, P02 phones and PowerSync are not affected.
- The races (a check-in against a cancellation, an erasure or an accept) need two connections and are not covered; see "Known gaps" in [visits.md](visits.md).
