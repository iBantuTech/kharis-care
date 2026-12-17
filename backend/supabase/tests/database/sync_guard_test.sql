-- Task 11: the sync guard. PowerSync reads EVERY row and EVERY change of every
-- table in the "powersync" publication, whether a sync stream sends it to a
-- phone or not. So the publication's contents are a decision for the owner,
-- never a quiet change. This test fails as soon as they change.
--
-- CHECKLIST: if you add a table to a sync stream (backend/powersync/sync-rules.yaml)
-- or to the publication, update this test AND backend/docs/sync-probe.md.
-- The clients column list (what a carer's phone may receive) is guarded by
-- S08 and S09.
--
-- NAMED RULE (for the future): government ID, pay, family and audit tables must
-- NEVER be in any publication. When such a table exists, add it to S07.
--
-- Catalogue checks only; nothing is written. Everything rolls back.
begin;
create extension if not exists pgtap with schema extensions;
select plan(9);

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
  'public.clients, public.memberships, public.sync_probe, public.visits',
  'S04 powersync holds exactly clients, memberships, sync_probe and visits (a new table needs the owner''s decision)');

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
      and t.tablename in ('audit_events', 'staff_profiles', 'held_records')),
  '',
  'S07 audit_events, staff_profiles and held_records are in no publication, ever');

-- The carer's client columns (owner's decision, 2026-12-18; reviewed again
-- before real data). A change here needs the owner's decision.
select is(
  (select array_to_string(t.attnames, ', ')
     from pg_publication_tables t
    where t.pubname = 'powersync' and t.schemaname = 'public' and t.tablename = 'clients'),
  'id, agency_id, display_name, preferred_name, date_of_birth, address_line1, '
  'address_line2, town, postcode, latitude, longitude',
  'S08 powersync publishes exactly the 11 approved clients columns');

select is(
  (select coalesce(string_agg(c.col, ', ' order by c.col collate "C"), '')
     from pg_publication_tables t
     cross join unnest(t.attnames::text[]) c(col)
    where t.pubname = 'powersync' and t.tablename = 'clients'
      and c.col in ('status', 'responsible_member_id', 'created_at', 'updated_at')),
  '',
  'S09 the clients management columns (status, responsible_member_id, created_at, updated_at) are never published');

select * from finish();
rollback;
