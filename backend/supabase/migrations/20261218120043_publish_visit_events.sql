-- Kharis Care migration 29: publish visit events (Task 16b, Phase 1).
-- Rules: backend/docs/visits.md and backend/docs/sync-probe.md.
--
-- The PowerSync service reads every row and every change of every table in
-- the "powersync" publication, whether a stream sends it to a phone or not.
-- This adds visit_events whole, by the owner's decision of 2026-12-18: the
-- phone made these rows itself, and they hold ids, times, codes and the raw
-- location, never a name or free text. The stream sends each member only the
-- events they wrote. The location is personal data, so this table is on the
-- checkpoint list before real data.
--
-- The other tables stay as they were: carer_client_details, memberships,
-- sync_probe and visits. held_records and clients are never published.
--
-- On hosted, powersync_role also needs select on visit_events (granted by the
-- owner in the SQL editor, not here: the role exists only on hosted).
--
-- The Supabase CLI does not wrap a migration in a transaction, so this file
-- opens and commits its own: it applies all-or-nothing.
begin;

alter publication powersync add table public.visit_events;

commit;
