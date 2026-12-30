-- Kharis Care migration 41: close the managers' direct read of client and care
-- data (Task 19a, Phase 1). Rules: backend/docs/manager-reads.md.
--
-- Until now a coordinator or above read nine tables straight through the API, and
-- a direct read leaves no trace. From here on everybody who signs in reads only
-- their own rows directly. Managers get the rest from the functions of migrations
-- 39 and 40, which write one audit event for each view.
--
-- Only read rules and the rights of signed-in users change. No data, table,
-- column or function changes. The phones do not notice: PowerSync's login passes
-- the read rules, and the upload doors write as the owner of the tables.
--
-- To undo: a new migration with the old rules and rights, never an edit here.
--
-- The Supabase CLI does not wrap a migration in a transaction, so this file
-- opens and commits its own: it applies all-or-nothing. A drop or alter of a rule
-- that is not there is an error, and then nothing changes.
begin;

-- A changed rule needs the table to itself for a moment. If a table is busy for
-- more than 5 seconds (counted per table), stop and change nothing, so that no
-- check-in queues behind this migration. Then simply push again.
set local lock_timeout = '5s';

-- 1. clients and client_tasks: no direct read for anyone who signs in. Replaced by
--    list_clients, list_clients_to_schedule and read_client. The rights go too, so
--    the answer is "permission denied": an empty list would look like "no clients".
--    Taking a right back on the table also takes it back on each of its columns.
drop policy clients_read on public.clients;
revoke all on public.clients from authenticated;

drop policy client_tasks_read on public.client_tasks;
revoke all on public.client_tasks from authenticated;

-- 2. The other seven: an active member reads their own rows, whatever their role.
--    For the first six this is what a carer already had; the part that let a
--    coordinator or above read the whole agency goes. The rights stay.

-- The visits assigned to them. The rest: list_visits and read_visit.
alter policy visits_read on public.visits
  using (agency_id = (select private.current_agency_id())
         and assigned_member_id = (select private.current_membership_id()));

-- The tasks of the visits assigned to them. The rest: read_visit.
alter policy visit_tasks_read on public.visit_tasks
  using (agency_id = (select private.current_agency_id())
         and visit_id in (select v.id from public.visits v
                           where v.agency_id = (select private.current_agency_id())
                             and v.assigned_member_id = (select private.current_membership_id())));

-- The check-ins and check-outs they recorded. The rest: read_visit.
alter policy visit_events_read on public.visit_events
  using (agency_id = (select private.current_agency_id())
         and membership_id = (select private.current_membership_id()));

-- The extras of the events they recorded. The rest: read_visit.
alter policy visit_event_extras_read on public.visit_event_extras
  using (agency_id = (select private.current_agency_id())
         and event_id in (select e.id from public.visit_events e
                           where e.agency_id = (select private.current_agency_id())
                             and e.membership_id = (select private.current_membership_id())));

-- The answers they gave. The rest: read_visit.
alter policy visit_task_results_read on public.visit_task_results
  using (agency_id = (select private.current_agency_id())
         and membership_id = (select private.current_membership_id()));

-- The notes they wrote. The rest: read_visit.
alter policy visit_notes_read on public.visit_notes
  using (agency_id = (select private.current_agency_id())
         and membership_id = (select private.current_membership_id()));

-- The held records they sent. The old rule also let everybody read those of their
-- whole team; people above the author now use list_held_records and
-- read_held_record.
alter policy held_records_read on public.held_records
  using (agency_id = (select private.current_agency_id())
         and membership_id = (select private.current_membership_id()));

commit;
