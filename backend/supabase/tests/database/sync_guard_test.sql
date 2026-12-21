-- Task 11: the sync guard. PowerSync reads EVERY row and EVERY change of every
-- table in the "powersync" publication, whether a sync stream sends it to a
-- phone or not. So the publication's contents are a decision for the owner,
-- never a quiet change. This test fails as soon as they change.
--
-- CHECKLIST: if you add a table to a sync stream (backend/powersync/sync-rules.yaml)
-- or to the publication, update this test AND backend/docs/sync-probe.md.
-- What a carer's phone may receive about a client is the narrow table
-- carer_client_details, guarded by S07 (clients never published), S08 and S09.
-- A client's usual tasks (client_tasks) stay out too: a phone gets the copy on
-- its visits, visit_tasks.
--
-- NAMED RULE (for the future): government ID, pay, family and audit tables must
-- NEVER be in any publication. When such a table exists, add it to S07.
--
-- Catalogue checks only; nothing is written. Everything rolls back.
begin;
create extension if not exists pgtap with schema extensions;
select plan(14);

select ok(exists (select 1 from pg_publication p
                   where p.pubname = 'powersync' and not p.puballtables),
  'S01 the powersync publication exists and is not FOR ALL TABLES');

select is(
  (select coalesce(string_agg(p.pubname::text, ', ' order by p.pubname::text collate "C"), '')
     from pg_publication p where p.puballtables),
  '',
  'S02 no publication is FOR ALL TABLES');

select is(
  (select coalesce(string_agg(p.pubname::text || ' (' || pn.pnnspid::regnamespace::text || ')', ', '
                              order by p.pubname::text collate "C"), '')
     from pg_publication_namespace pn
     join pg_publication p on p.oid = pn.pnpubid),
  '',
  'S03 no publication covers a whole schema (it would take in every future table)');

select is(
  (select coalesce(string_agg(t.schemaname::text || '.' || t.tablename::text, ', '
                              order by t.schemaname::text || '.' || t.tablename::text collate "C"), '')
     from pg_publication_tables t where t.pubname = 'powersync'),
  'public.carer_client_details, public.memberships, public.sync_probe, public.visit_events, '
  'public.visit_notes, public.visit_task_results, public.visit_tasks, public.visits',
  'S04 powersync holds exactly carer_client_details, memberships, sync_probe, visit_events, visit_notes, '
  'visit_task_results, visit_tasks and visits (a new table needs the owner''s decision)');

select is(
  (select coalesce(string_agg(t.pubname::text || ': ' || t.schemaname::text || '.' || t.tablename::text, ', '
                              order by t.pubname::text collate "C", t.tablename::text collate "C"), '')
     from pg_publication_tables t where t.pubname <> 'powersync'),
  '',
  'S05 no other publication (supabase_realtime included) carries any table');

select ok(exists (select 1 from pg_publication_tables t
                   where t.pubname = 'powersync'
                     and t.schemaname = 'public' and t.tablename = 'memberships'),
  'S06 memberships is in powersync ONLY so the sync stream can look up the signed-in user; '
  'it is never sent to a phone. If you add a table to a sync stream, update this test and the docs');

-- The never-publish list. Add government ID, pay, family and any other audit
-- tables here when they exist.
select is(
  (select coalesce(string_agg(t.pubname::text || ': ' || t.tablename::text, ', '
                              order by t.pubname::text collate "C", t.tablename::text collate "C"), '')
     from pg_publication_tables t
    where t.schemaname = 'public'
      and t.tablename in ('audit_events', 'staff_profiles', 'held_records', 'clients', 'client_tasks',
                          'visit_event_extras')),
  '',
  'S07 audit_events, staff_profiles, held_records, clients, client_tasks and visit_event_extras are in '
  'no publication, ever');

-- What a carer's phone may receive about a client (owner's decision,
-- 2026-12-18; reviewed again before real data). A change here needs the
-- owner's decision.
select is(
  (select string_agg(a.attname::text, ', ' order by a.attnum)
     from pg_attribute a
    where a.attrelid = 'public.carer_client_details'::regclass and a.attnum > 0 and not a.attisdropped),
  'client_id, agency_id, display_name, preferred_name, date_of_birth, address_line1, '
  'address_line2, town, postcode, latitude, longitude',
  'S08 carer_client_details holds exactly the 11 approved columns');

select is(
  (select array_to_string(t.attnames, ', ')
     from pg_publication_tables t
    where t.pubname = 'powersync' and t.schemaname = 'public' and t.tablename = 'carer_client_details'),
  'client_id, agency_id, display_name, preferred_name, date_of_birth, address_line1, '
  'address_line2, town, postcode, latitude, longitude',
  'S09 powersync publishes carer_client_details with exactly those 11 columns');

-- These five tables are published whole, so a new column would reach PowerSync at
-- once. A change here needs the owner's decision, and a look at
-- backend/powersync/sync-rules.yaml.
select is(
  (select array_to_string(t.attnames, ', ')
     from pg_publication_tables t
    where t.pubname = 'powersync' and t.schemaname = 'public' and t.tablename = 'visit_events'),
  'id, agency_id, visit_id, membership_id, kind, occurred_at, received_at, latitude, '
  'longitude, accuracy_m, location_unavailable, late_entry',
  'S10 powersync publishes visit_events with exactly its 12 columns');

select is(
  (select array_to_string(t.attnames, ', ')
     from pg_publication_tables t
    where t.pubname = 'powersync' and t.schemaname = 'public' and t.tablename = 'visits'),
  'id, agency_id, client_id, assigned_member_id, planned_start, planned_end, created_by, '
  'created_at, cancelled_at, cancelled_by, cancel_reason',
  'S11 powersync publishes visits with exactly its 11 columns');

select is(
  (select array_to_string(t.attnames, ', ')
     from pg_publication_tables t
    where t.pubname = 'powersync' and t.schemaname = 'public' and t.tablename = 'visit_tasks'),
  'id, agency_id, visit_id, source_task_id, label, area, sort_order, created_by, '
  'created_at, withdrawn_at, withdrawn_by',
  'S12 powersync publishes visit_tasks with exactly its 11 columns');

select is(
  (select array_to_string(t.attnames, ', ')
     from pg_publication_tables t
    where t.pubname = 'powersync' and t.schemaname = 'public' and t.tablename = 'visit_task_results'),
  'id, agency_id, visit_id, visit_task_id, membership_id, outcome, reason, corrects, '
  'occurred_at, received_at, late_entry',
  'S13 powersync publishes visit_task_results with exactly its 11 columns');

select is(
  (select array_to_string(t.attnames, ', ')
     from pg_publication_tables t
    where t.pubname = 'powersync' and t.schemaname = 'public' and t.tablename = 'visit_notes'),
  'id, agency_id, visit_id, membership_id, body, corrects, occurred_at, received_at, late_entry',
  'S14 powersync publishes visit_notes with exactly its 9 columns');

select * from finish();
rollback;
