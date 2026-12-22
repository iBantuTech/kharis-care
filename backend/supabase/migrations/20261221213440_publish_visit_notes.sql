-- Kharis Care migration 38: visit notes go into the powersync publication
-- (Task 18b, Phase 1). Rules: backend/docs/visit-notes.md and sync-probe.md.
--
-- PowerSync reads every column of a published table (its first snapshot runs
-- SELECT *), so a table is published only when every column may reach the
-- phone that receives it. visit_notes qualifies: its 9 columns are the note
-- itself, its ids and its times, and the stream my_visit_notes sends a carer
-- only the notes they wrote.
-- visit_event_extras is deliberately NOT published: it is for managers.
-- PowerSync (a processor) will hold every agency's note text: on the
-- data-protection adviser list.
--
-- On hosted, powersync_role needs select on visit_notes BEFORE the sync rules
-- with my_visit_notes are deployed (steps in visit-notes.md).
--
-- The Supabase CLI does not wrap a migration in a transaction, so this file
-- opens and commits its own: it applies all-or-nothing.
begin;

alter publication powersync add table public.visit_notes;

commit;
