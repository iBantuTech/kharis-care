-- Kharis Care migration 34: publish care tasks (Task 18, Phase 1).
-- Rules: backend/docs/care-tasks.md and backend/docs/sync-probe.md.
--
-- The PowerSync service reads every row, every column and every change of every
-- table in the "powersync" publication, whether a stream sends it to a phone or
-- not. This adds two tables whole, by the owner's decision of 2026-12-21:
--   visit_tasks         the tasks planned for a visit. The label is free text
--     about someone's care, so this table is on the checkpoint list before
--     real data. The carer needs it.
--   visit_task_results  what the carer did: ids, times and codes, made on the
--     phone.
-- The streams send each member only the tasks of their own visits and the
-- results they wrote.
--
-- client_tasks, a client's usual tasks, is never published: a phone gets the
-- copy on its visits. clients and held_records stay out too.
--
-- On hosted, powersync_role also needs select on both tables (granted by the
-- owner in the SQL editor, not here: the role exists only on hosted).
--
-- The Supabase CLI does not wrap a migration in a transaction, so this file
-- opens and commits its own: it applies all-or-nothing.
begin;

alter publication powersync add table public.visit_tasks, public.visit_task_results;

commit;
