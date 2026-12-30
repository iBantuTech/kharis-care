-- Task 19a: the managers' direct read of client and care data is closed
-- (migration 41). Everybody who signs in reads only their own rows straight from
-- the tables; clients and client_tasks give nobody anything. Managers get the
-- rest from the functions of migrations 39 and 40, which write the log.
-- Rules: backend/docs/manager-reads.md. Fake data only. Everything rolls back.
begin;
create extension if not exists pgtap with schema extensions;
select plan(61);

-- ===== Temporary helpers (they disappear when the test ends) =====
-- Fake, deterministic ids from a short name.
create function pg_temp.u(n text) returns uuid language sql immutable as $$
  select md5('kharis-direct-reads-' || n)::uuid
$$;

-- Membership id of a fake user.
create function pg_temp.mid(n text) returns uuid language sql stable as $$
  select m.id from public.memberships m where m.user_id = pg_temp.u(n)
$$;

-- Become a signed-in user; 'anon'; 'service_role'; or, with null, ourselves again.
create function pg_temp.become(who text) returns void language plpgsql as $$
declare r text := case when who in ('anon', 'service_role') then who else 'authenticated' end;
begin
  reset role;
  perform set_config('request.jwt.claims', '', true);
  if who is not null then
    perform set_config('request.jwt.claims', case when r = 'authenticated'
      then json_build_object('sub', pg_temp.u(who), 'role', r) else json_build_object('role', r) end::text, true);
    execute 'set local role ' || quote_ident(r);
  end if;
end $$;

-- Run a statement as a signed-in user and keep it. Fails loudly (for fixtures).
create function pg_temp.do_as(actor text, q text) returns void language plpgsql as $$
begin
  perform pg_temp.become(actor);
  execute q;
  perform pg_temp.become(null);
end $$;

-- What somebody gets straight from a table: the short names of the rows, in
-- alphabetical order; 'none'; or the words of the error.
create table pg_temp.names (n text primary key, id uuid not null);
create function pg_temp.sees(who text, tab text) returns text language plpgsql as $$
declare ids uuid[]; msg text;
begin
  begin
    perform pg_temp.become(who);
    execute format('select array_agg(x.%I) from public.%I x',
                   case tab when 'visit_event_extras' then 'event_id'
                            when 'carer_client_details' then 'client_id' else 'id' end, tab) into ids;
  exception when others then msg := sqlerrm;
  end;
  perform pg_temp.become(null);
  return coalesce(msg, (select string_agg(coalesce(s.n, i::text), ' ' order by s.n collate "C")
                          from unnest(ids) i left join pg_temp.names s on s.id = i), 'none');
end $$;

-- The answer of a read function, or the words of the error.
create function pg_temp.asks(who text, q text) returns jsonb language plpgsql as $$
declare v jsonb;
begin
  begin
    perform pg_temp.become(who);
    execute 'select ' || q into v;
  exception when others then v := to_jsonb(sqlerrm);
  end;
  perform pg_temp.become(null);
  return v;
end $$;

-- A short name with its id, which it also remembers.
create function pg_temp.new(n text) returns uuid language sql as $$
  insert into pg_temp.names values (n, pg_temp.u(n)) returning id
$$;

-- ===== Fake data =====
-- Agency A: owner a manages admin p and manager m; m manages coordinators k and
-- kd (deactivated at the end); k manages carers c1 and c2. Agency B: owner b.
-- ps is platform staff. Client A1 (usual task ct) and client B1.
insert into auth.users (id, email)
select pg_temp.u(n), n || '@test.local'
  from unnest(array['a', 'p', 'm', 'k', 'kd', 'c1', 'c2', 'b', 'ps']) n;
insert into private.platform_staff (user_id) values (pg_temp.u('ps'));
insert into public.agencies (id, name, country_code, time_zone) values
  (pg_temp.u('agencyA'), 'Agency A', 'GB', 'Europe/London'),
  (pg_temp.u('agencyB'), 'Agency B', 'GB', 'Europe/London');
do $$
begin
  perform private.create_owner(pg_temp.u('agencyA'), pg_temp.u('a'), 'Owner A');
  perform private.create_owner(pg_temp.u('agencyB'), pg_temp.u('b'), 'Owner B');
  perform pg_temp.do_as('a', format('select public.add_member(%L, %L, %L)', pg_temp.u('p'), 'admin', 'Admin A'));
  perform pg_temp.do_as('a', format('select public.add_member(%L, %L, %L)', pg_temp.u('m'), 'registered_manager', 'Manager A'));
  perform pg_temp.do_as('m', format('select public.add_member(%L, %L, %L)', pg_temp.u('k'), 'coordinator', 'Coord One'));
  perform pg_temp.do_as('m', format('select public.add_member(%L, %L, %L)', pg_temp.u('kd'), 'coordinator', 'Coord Gone'));
  perform pg_temp.do_as('k', format('select public.add_member(%L, %L, %L)', pg_temp.u('c1'), 'carer', 'Carer One'));
  perform pg_temp.do_as('k', format('select public.add_member(%L, %L, %L)', pg_temp.u('c2'), 'carer', 'Carer Two'));
end $$;
insert into public.clients (id, agency_id, display_name, date_of_birth, address_line1, town, postcode, responsible_member_id)
values (pg_temp.new('A1'), pg_temp.u('agencyA'), 'Zebrina One', '1933-03-03', '9 Quillfeather Lane', 'Quillfeather', 'ZZ9 9ZZ', pg_temp.mid('k')),
       (pg_temp.new('B1'), pg_temp.u('agencyB'), 'Zebrina Bee', '1933-03-03', '9 Quillfeather Lane', 'Quillfeather', 'ZZ9 9ZZ', pg_temp.mid('b'));
insert into public.client_tasks (id, agency_id, client_id, label, area, created_by)
values (pg_temp.new('ct'), pg_temp.u('agencyA'), pg_temp.u('A1'), 'Marmalade usual', 'other', pg_temp.mid('k'));

-- One complete visit: the visit v-, a task t-, a check-in i- with extras, an
-- answer r-, a note n- (all by the assigned person), and a held record h- by them.
create function pg_temp.own_visit(who text, p text) returns void language sql as $$
  insert into public.visits (id, agency_id, client_id, assigned_member_id, planned_start, planned_end, created_by)
  values (pg_temp.new('v-' || who), pg_temp.u('agency' || p), pg_temp.u(p || '1'), pg_temp.mid(who),
          '2027-01-12 09:00+00', '2027-01-12 10:00+00', pg_temp.mid(who));
  insert into public.visit_tasks (id, agency_id, visit_id, label, area, created_by)
  values (pg_temp.new('t-' || who), pg_temp.u('agency' || p), pg_temp.u('v-' || who), 'Marmalade', 'other', pg_temp.mid(who));
  insert into public.visit_events (id, agency_id, visit_id, membership_id, kind, occurred_at, location_unavailable)
  values (pg_temp.new('i-' || who), pg_temp.u('agency' || p), pg_temp.u('v-' || who), pg_temp.mid(who), 'check_in', '2027-01-12 09:01+00', true);
  insert into public.visit_event_extras (event_id, agency_id, location_reason)
  values (pg_temp.u('i-' || who), pg_temp.u('agency' || p), 'timed_out');
  insert into public.visit_task_results (id, agency_id, visit_id, visit_task_id, membership_id, outcome, occurred_at)
  values (pg_temp.new('r-' || who), pg_temp.u('agency' || p), pg_temp.u('v-' || who), pg_temp.u('t-' || who), pg_temp.mid(who), 'done', '2027-01-12 09:10+00');
  insert into public.visit_notes (id, agency_id, visit_id, membership_id, body, occurred_at)
  values (pg_temp.new('n-' || who), pg_temp.u('agency' || p), pg_temp.u('v-' || who), pg_temp.mid(who), 'Marmalade words', '2027-01-12 09:20+00');
  insert into public.held_records (id, agency_id, membership_id, target_table, record_id, payload, reason_code)
  values (pg_temp.new('h-' || who), pg_temp.u('agency' || p), pg_temp.mid(who), 'visit_notes', pg_temp.u('held ' || who), '{"body": "Marmalade"}', 'invalid_record');
$$;
select pg_temp.own_visit(w, 'A') from unnest(array['a', 'p', 'm', 'k', 'kd', 'c1']) w;
select pg_temp.own_visit('b', 'B');

-- Four visits of carer c2 (cv-): c2 checked in (ci-), then a manager took over:
-- the check-out co- with extras, the answer cr- and the note cn- are the manager's.
create function pg_temp.covered_visit(who text) returns void language sql as $$
  insert into public.visits (id, agency_id, client_id, assigned_member_id, planned_start, planned_end, created_by)
  values (pg_temp.new('cv-' || who), pg_temp.u('agencyA'), pg_temp.u('A1'), pg_temp.mid('c2'),
          '2027-01-12 11:00+00', '2027-01-12 12:00+00', pg_temp.mid('k'));
  insert into public.visit_tasks (id, agency_id, visit_id, label, area, created_by)
  values (pg_temp.new('ct-' || who), pg_temp.u('agencyA'), pg_temp.u('cv-' || who), 'Marmalade', 'other', pg_temp.mid('k'));
  insert into public.visit_events (id, agency_id, visit_id, membership_id, kind, occurred_at, location_unavailable)
  values (pg_temp.new('ci-' || who), pg_temp.u('agencyA'), pg_temp.u('cv-' || who), pg_temp.mid('c2'), 'check_in', '2027-01-12 11:01+00', true),
         (pg_temp.new('co-' || who), pg_temp.u('agencyA'), pg_temp.u('cv-' || who), pg_temp.mid(who), 'check_out', '2027-01-12 11:55+00', true);
  insert into public.visit_event_extras (event_id, agency_id, location_reason)
  values (pg_temp.u('co-' || who), pg_temp.u('agencyA'), 'timed_out');
  insert into public.visit_task_results (id, agency_id, visit_id, visit_task_id, membership_id, outcome, occurred_at)
  values (pg_temp.new('cr-' || who), pg_temp.u('agencyA'), pg_temp.u('cv-' || who), pg_temp.u('ct-' || who), pg_temp.mid(who), 'done', '2027-01-12 11:30+00');
  insert into public.visit_notes (id, agency_id, visit_id, membership_id, body, occurred_at)
  values (pg_temp.new('cn-' || who), pg_temp.u('agencyA'), pg_temp.u('cv-' || who), pg_temp.mid(who), 'Marmalade words', '2027-01-12 11:40+00');
$$;
select pg_temp.covered_visit(w) from unnest(array['a', 'p', 'm', 'k']) w;
-- A held record of c1 that coordinator k has already decided: that does not make
-- it k's own.
insert into public.held_records (id, agency_id, membership_id, target_table, record_id, payload, reason_code)
values (pg_temp.new('d-c1'), pg_temp.u('agencyA'), pg_temp.mid('c1'), 'visit_notes', pg_temp.u('held d-c1'),
        '{"body": "Marmalade"}', 'invalid_record');
select pg_temp.do_as('k', format('select public.dismiss_held_record(%L, %L, null)', pg_temp.u('d-c1'), 'not_care_record'));
select pg_temp.do_as('m', format('select public.deactivate_member(%L)', pg_temp.mid('kd')));

-- The nine tables, and how many rows each one holds now.
create table pg_temp.care (o int, tab text, many bigint);
insert into pg_temp.care values
  (1, 'clients', 2), (2, 'client_tasks', 1), (3, 'visits', 11), (4, 'visit_events', 15), (5, 'visit_event_extras', 11),
  (6, 'visit_tasks', 11), (7, 'visit_task_results', 11), (8, 'visit_notes', 11), (9, 'held_records', 8);
-- How many of the fake rows a table holds, for a role that reads everything.
create function pg_temp.counts(who text) returns text language plpgsql as $$
declare c record; ids uuid[]; done text[] := '{}';
begin
  for c in select * from pg_temp.care order by o loop
    perform pg_temp.become(who);
    execute format('select array_agg(x.%I) from public.%I x',
                   case when c.tab = 'visit_event_extras' then 'event_id' else 'id' end, c.tab) into ids;
    perform pg_temp.become(null);
    done := done || (c.tab || ' ' || (select count(*) from pg_temp.names s where s.id = any (ids)));
  end loop;
  return array_to_string(done, ', ');
end $$;

select is(pg_temp.counts(null), (select string_agg(tab || ' ' || many, ', ' order by o) from pg_temp.care),
  'S01 (setup) the fake data is there: this must pass even before migration 41');

-- ===== O01-O28: a manager reads only their own rows (must FAIL before migration 41) =====
-- Own: the visits assigned to them, the tasks on those, and what they recorded
-- themselves, also on a visit they took over from a carer (the c- names).
select is(pg_temp.sees(x.w, x.tab), replace(x.want, '?', x.w),
  'O' || lpad(x.o::text, 2, '0') || ' ' || x.role || ', directly from ' || x.tab || ': only their own')
  from (select r.w, r.role, t.tab, t.want, row_number() over (order by r.o, t.o) as o
          from (values (1, 'k', 'the coordinator'), (2, 'm', 'the manager'), (3, 'p', 'the admin'), (4, 'a', 'the owner')) r(o, w, role),
               (values (1, 'visits', 'v-?'), (2, 'visit_events', 'co-? i-?'), (3, 'visit_event_extras', 'co-? i-?'),
                       (4, 'visit_tasks', 't-?'), (5, 'visit_task_results', 'cr-? r-?'), (6, 'visit_notes', 'cn-? n-?'),
                       (7, 'held_records', 'h-?')) t(o, tab, want)
         order by 5) x;

-- ===== C01-C08: clients and client_tasks give nobody anything, and the guard =====
-- C01 to C04 must FAIL before migration 41.
select is(
  (select string_agg(distinct pg_temp.sees(w, tab), ', ')
     from unnest(array['k', 'm', 'p', 'a', 'c1', 'kd', 'b', 'ps']) w),
  'permission denied for table ' || tab,
  'C0' || o || ' ' || tab || ': permission denied for every signed-in person, not an empty list')
  from pg_temp.care where o <= 2 order by o;
select is(
  (select string_agg(c.relname || '.' || a.attname || ' ' || priv, ', ' order by c.relname, a.attnum, priv)
     from pg_class c join pg_attribute a on a.attrelid = c.oid and a.attnum > 0 and not a.attisdropped
    cross join unnest(array['select', 'insert', 'update', 'references']) priv
    where c.oid in ('public.clients'::regclass, 'public.client_tasks'::regclass)
      and has_column_privilege('authenticated', c.oid, a.attnum, priv)),
  null,
  'C03 signed-in users have no right on any column of clients or client_tasks');
select is(
  (select string_agg(p.tablename || '.' || p.policyname, ', ' order by p.tablename, p.policyname)
     from pg_policies p join pg_temp.care c on c.tab = p.tablename
    where p.schemaname = 'public'
      and (c.o <= 2 or coalesce(p.qual, '') ~ 'current_app_role|my_team_ids')),
  null,
  'C04 no read rule is left on those two, and no rule on the other seven looks at the role or the team');
select is(
  (select string_agg(distinct pg_temp.sees('anon', tab), ', ' order by pg_temp.sees('anon', tab)) from pg_temp.care),
  (select string_agg('permission denied for table ' || tab, ', ' order by 'permission denied for table ' || tab) from pg_temp.care),
  'C05 anon is refused on all nine tables');
select is(
  (select count(*) from pg_temp.care c where not (select k.relrowsecurity from pg_class k where k.oid = ('public.' || c.tab)::regclass)),
  0::bigint,
  'C06 row level security stays on for all nine tables');
-- THE GUARD for a new table. It follows the foreign keys from clients and visits
-- to every public table that leads there, directly or through another table. When
-- C07 fails on a new one: decide with the owner who may read it; managers read
-- other people's rows only through a logged function. Then add it to pg_temp.care
-- (with fake rows, and an O check for each role) and to the two carer lists in
-- carer_attack_test.sql. A table with client data but no such link is not found
-- here; D01 in carer_attack_test.sql stops on every new table.
select is(
  (with recursive leads (oid) as (
     select 'public.clients'::regclass::oid
     union select 'public.visits'::regclass::oid
     union select k.conrelid from pg_constraint k join leads l on k.confrelid = l.oid where k.contype = 'f')
   select string_agg(c.relname::text, ', ' order by c.relname::text collate "C")
     from leads l join pg_class c on c.oid = l.oid),
  (select string_agg(x.tab, ', ' order by x.tab collate "C")
     from (select tab from pg_temp.care union all values ('carer_client_details')) x),
  'C07 the tables that lead to a client or a visit are the nine above and carer_client_details (a new one needs a decision)');
select is(
  (select string_agg(distinct pg_temp.sees(w, 'carer_client_details'), ', ')
     from unnest(array['k', 'm', 'p', 'a', 'c1', 'kd', 'b', 'ps', 'anon']) w),
  'permission denied for table carer_client_details',
  'C08 carer_client_details, the copy for the phones, gives nobody anything through the API');

-- ===== K01-K11: nobody else changes (must pass before and after) =====
select is(pg_temp.sees('c1', x.tab), x.want, 'K0' || x.o || ' a carer still reads their own ' || x.tab)
  from (values (1, 'visits', 'v-c1'), (2, 'visit_events', 'i-c1'), (3, 'visit_event_extras', 'i-c1'), (4, 'visit_tasks', 't-c1'),
               (5, 'visit_task_results', 'r-c1'), (6, 'visit_notes', 'n-c1'), (7, 'held_records', 'd-c1 h-c1')) x(o, tab, want)
 order by x.o;
select is(
  (select string_agg(pg_temp.sees('c2', tab), ' / ' order by o) from pg_temp.care where o > 2),
  'cv-a cv-k cv-m cv-p / ci-a ci-k ci-m ci-p / none / ct-a ct-k ct-m ct-p / none / none / none',
  'K08 a carer reads their visits, tasks and check-ins, but not what a manager recorded on them');
select is(
  (select string_agg(pg_temp.sees('kd', tab), ' ' order by o) from pg_temp.care where o > 2),
  'none none none none none none none',
  'K09 a deactivated coordinator reads nothing, not even their own rows');
select is(
  (select string_agg(pg_temp.sees('b', tab), ' ' order by o) from pg_temp.care where o > 2),
  'v-b i-b i-b t-b r-b n-b h-b',
  'K10 another agency''s owner reads nothing of Agency A');
select is(
  (select string_agg(pg_temp.sees('ps', tab), ' ' order by o) from pg_temp.care where o > 2),
  'none none none none none none none',
  'K11 platform staff read nothing');

-- ===== F01-F11: managers lose nothing (must pass before and after) =====
-- What read_visit gives of Carer One's visit: the ids by short name.
create function pg_temp.visit_through(who text) returns text language sql as $$
  with d as materialized (select pg_temp.asks(who, format('public.read_visit(%L)', pg_temp.u('v-c1'))) as j)
  select concat_ws(' ', d.j #>> '{client,display_name}',
           (select s.n from pg_temp.names s where s.id::text = d.j #>> '{visit,id}'),
           (select s.n from pg_temp.names s where s.id::text = d.j #>> '{events,0,id}'), d.j #>> '{events,0,location_reason}',
           (select s.n from pg_temp.names s where s.id::text = d.j #>> '{tasks,0,id}'),
           (select s.n from pg_temp.names s where s.id::text = d.j #>> '{tasks,0,answers,0,id}'),
           (select s.n from pg_temp.names s where s.id::text = d.j #>> '{notes,0,id}'))
    from d
$$;
select is(pg_temp.visit_through(x.w), 'Zebrina One v-c1 i-c1 timed_out t-c1 r-c1 n-c1',
  'F0' || x.o || ' ' || x.role || ' still gets a carer''s whole visit through read_visit')
  from (values (1, 'k', 'the coordinator'), (2, 'm', 'the manager'), (3, 'p', 'the admin'), (4, 'a', 'the owner')) x(o, w, role)
 order by x.o;
select is(
  (select concat_ws(' ', j #>> '{client,display_name}', j #>> '{client,postcode}', j #>> '{tasks,0,label}')
     from (select pg_temp.asks(x.w, format('public.read_client(%L)', pg_temp.u('A1'))) as j) d),
  'Zebrina One ZZ9 9ZZ Marmalade usual',
  'F0' || x.o || ' ' || x.role || ' still gets a client and the usual tasks through read_client')
  from (values (5, 'k', 'the coordinator'), (6, 'm', 'the manager'), (7, 'p', 'the admin'), (8, 'a', 'the owner')) x(o, w, role)
 order by x.o;
select is(
  (select string_agg(jsonb_array_length(pg_temp.asks(w, 'public.list_visits(''2027-01-12'', 1)') -> 'visits')::text, ' ' order by o)
     from unnest(array['k', 'm', 'p', 'a']) with ordinality x(w, o)),
  '10 10 10 10',
  'F09 all four still get all 10 of the agency''s visits through list_visits, a deactivated person''s included');
select is(
  (select string_agg(coalesce(pg_temp.asks(w, format('public.read_held_record(%L)', pg_temp.u('h-c1'))) #>> '{payload,body}',
                              pg_temp.asks(w, format('public.read_held_record(%L)', pg_temp.u('h-c1'))) #>> '{}'), ' / ' order by o)
     from unnest(array['k', 'm', 'a', 'p']) with ordinality x(w, o)),
  'Marmalade / Marmalade / Marmalade / You cannot see this record',
  'F10 everyone above the carer still opens their held record; the admin, who has nobody below them, does not');
select is(
  (select string_agg(pg_temp.asks('b', q) #>> '{}', ' / ' order by o)
     from unnest(array[format('public.read_visit(%L)', pg_temp.u('v-c1')), format('public.read_client(%L)', pg_temp.u('A1')),
                       format('public.read_held_record(%L)', pg_temp.u('h-c1'))]) with ordinality x(q, o)),
  'You cannot see this visit / You cannot see this client / You cannot see this record',
  'F11 another agency''s owner gets none of it through the functions either');

-- ===== P01-P02: the phones and the service role (must pass before and after) =====
select is(
  (select string_agg(t.tablename::text, ', ' order by t.tablename::text collate "C")
     from pg_publication_tables t where t.pubname = 'powersync'),
  'carer_client_details, memberships, sync_probe, visit_events, visit_notes, visit_task_results, visit_tasks, visits',
  'P01 the tables that go to the phones are the same eight');
select is(pg_temp.counts('service_role'), (select string_agg(tab || ' ' || many, ', ' order by o) from pg_temp.care),
  'P02 a login that passes the read rules, as PowerSync''s does, still reads every row');

select * from finish();
rollback;
