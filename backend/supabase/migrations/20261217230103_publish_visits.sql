-- Kharis Care migration 24: publish visits (Task 16, Phase 1).
-- Rules: backend/docs/visits.md and backend/docs/sync-probe.md.
--
-- The PowerSync service reads every row and every change of every table in
-- the "powersync" publication, whether a stream sends it to a phone or not.
-- This adds visits, with all columns (ids, times and codes only), by the
-- owner's decision of 2026-12-18. memberships and sync_probe stay as they were.
--
-- clients is NOT published. PowerSync's first copy of a table runs
-- SELECT * and ignores a publication column list (found in review), so the
-- client columns a carer's phone may receive are copied into their own narrow
-- table, carer_client_details, which migration 25 creates and publishes.
--
-- On hosted, powersync_role also needs select on visits (granted by the owner
-- in the SQL editor, not here: the role exists only on hosted).
--
-- The Supabase CLI does not wrap a migration in a transaction, so this file
-- opens and commits its own: it applies all-or-nothing.
begin;

alter publication powersync add table public.visits;

commit;
