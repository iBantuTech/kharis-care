-- Kharis Care migration 24: publish visits and the carer's client columns
-- (Task 16, Phase 1).
-- Rules: backend/docs/visits.md and backend/docs/sync-probe.md.
--
-- The PowerSync service reads every row and every change of every table in
-- the "powersync" publication, whether a stream sends it to a phone or not.
-- This adds two tables, by the owner's decision of 2026-12-18:
--   visits:  all columns (ids, times and codes only).
--   clients: ONLY the columns a carer's phone may receive (a column list).
--            status, responsible_member_id, created_at and updated_at are
--            never published. A column added to clients later is NOT
--            published until a new migration adds it on purpose.
-- memberships and sync_probe stay as they were.
--
-- CHECKPOINT: the clients column list is reviewed again BEFORE any real data
-- and before the pilot (after the encrypted local database of block 3c and
-- the adviser sign-offs). See visits.md.
--
-- On hosted, powersync_role also needs select on visits and on these clients
-- columns only (granted by the owner in the SQL editor, not here: the role
-- exists only on hosted).
--
-- The Supabase CLI does not wrap a migration in a transaction, so this file
-- opens and commits its own: it applies all-or-nothing.
begin;

alter publication powersync
  add table public.visits,
            public.clients (id, agency_id, display_name, preferred_name, date_of_birth,
                            address_line1, address_line2, town, postcode, latitude, longitude);

commit;
