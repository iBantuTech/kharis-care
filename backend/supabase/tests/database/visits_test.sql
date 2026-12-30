-- Task 16: the visits table (migration 22): protection, links and checks, the
-- guard (only a first cancellation may change a visit), who sees what, and
-- what happens to a deactivated member's visits.
-- Rules: backend/docs/visits.md. Fake data only. Everything rolls back.
begin;
create extension if not exists pgtap with schema extensions;
select plan(55);

-- ===== Temporary helpers (they disappear when the test ends) =====
-- Fake, deterministic ids from a short name.
create function pg_temp.u(n text) returns uuid language sql immutable as $$
  select md5('kharis-visit-' || n)::uuid
$$;

-- Membership id of a fake user.
create function pg_temp.mid(n text) returns uuid language sql stable as $$
  select m.id from public.memberships m where m.user_id = pg_temp.u(n)
$$;

-- Run a statement as a role and user; returns 'ok:<rows>' or 'error:<message>'.
create function pg_temp.exec_as(r text, uid uuid, q text) returns text
language plpgsql as $$
declare cnt bigint; msg text;
begin
  perform set_config('request.jwt.claims',
    case when uid is null then json_build_object('role', r)::text
         else json_build_object('sub', uid, 'role', r)::text end, true);
  begin
    execute 'set local role ' || quote_ident(r);
    execute q;
    get diagnostics cnt = row_count;
    msg := 'ok:' || cnt;
  exception when others then
    msg := 'error:' || sqlerrm;
  end;
  reset role;
  perform set_config('request.jwt.claims', '', true);
  return msg;
end $$;

-- Run a query as a role and user; returns 'ok:<first value>' or 'error:<message>'.
create function pg_temp.q_as(r text, uid uuid, q text) returns text
language plpgsql as $$
declare v text; msg text;
begin
  perform set_config('request.jwt.claims',
    case when uid is null then json_build_object('role', r)::text
         else json_build_object('sub', uid, 'role', r)::text end, true);
  begin
    execute 'set local role ' || quote_ident(r);
    execute q into v;
    msg := 'ok:' || coalesce(v, '');
  exception when others then
    msg := 'error:' || sqlerrm;
  end;
  reset role;
  perform set_config('request.jwt.claims', '', true);
  return msg;
end $$;

-- Run a statement as a signed-in user and keep it. Fails loudly (for fixtures).
create function pg_temp.do_as(actor text, q text) returns void
language plpgsql as $$
begin
  perform set_config('request.jwt.claims',
    json_build_object('sub', pg_temp.u(actor), 'role', 'authenticated')::text, true);
  set local role authenticated;
  execute q;
  reset role;
  perform set_config('request.jwt.claims', '', true);
end $$;

-- Run statements as postgres, force the deferred checks to run now, then undo
-- everything. Returns 'ok' or 'error:<message>'.
create function pg_temp.try(q text) returns text
language plpgsql as $$
declare msg text;
begin
  begin
    execute q;
    set constraints all immediate;
    raise exception 'kharis-test-undo';
  exception when others then
    msg := case when sqlerrm = 'kharis-test-undo' then 'ok' else 'error:' || sqlerrm end;
  end;
  set constraints all deferred;
  return msg;
end $$;

-- A valid fake visit in Agency A: client clA, assigned to carer c1, one hour,
-- scheduled by coordinator k.
create function pg_temp.base() returns jsonb language sql stable as $$
  select jsonb_build_object(
    'id', gen_random_uuid(), 'agency_id', pg_temp.u('agencyA'),
    'client_id', pg_temp.u('clA'), 'assigned_member_id', pg_temp.mid('c1'),
    'planned_start', '2027-01-10 09:00:00+00', 'planned_end', '2027-01-10 10:00:00+00',
    'created_by', pg_temp.mid('k'), 'created_at', now())
$$;

-- The insert statement for the base visit with some fields changed.
create function pg_temp.ins(changes jsonb) returns text language sql stable as $$
  select format(
    'insert into public.visits select * from jsonb_populate_record(null::public.visits, %L::jsonb)',
    pg_temp.base() || changes)
$$;

-- How many visits a signed-in user sees through the API.
create function pg_temp.seen(n text) returns text language sql as $$
  select pg_temp.q_as('authenticated', pg_temp.u(n), 'select count(*)::text from public.visits')
$$;

-- What a signed-in user gets from list_visits (migration 39) for 10 and 11 January:
-- the visits in the list's order, a cancelled one marked.
create function pg_temp.listed(n text) returns text language sql as $$
  select pg_temp.q_as('authenticated', pg_temp.u(n),
    'select string_agg((x.v ->> ''visit_id'') || case when x.v ->> ''cancelled_at'' is not null '
    'then ''(cancelled)'' else '''' end, '' '' order by x.o) '
    'from jsonb_array_elements(public.list_visits(''2027-01-10'', 2) -> ''visits'') with ordinality x(v, o)')
$$;

-- ===== Fake data =====
-- Agency A: owner a > manager m > coordinator k > carers c1 and c2.
--   Clients clA and clA2 (responsible k).
--   Visits: vA1 (c1), vA2 (c1, cancelled), vA3 (c2).
-- Agency B: owner bo > coordinator bk > carer bc. Client clB (responsible bk).
--   Visit: vB1 (bc).
-- ps is platform staff (no membership).
insert into auth.users (id, email)
select pg_temp.u(n), 'visit.' || n || '@test.local'
  from unnest(array['a', 'm', 'k', 'c1', 'c2', 'bo', 'bk', 'bc', 'ps']) n;

insert into public.agencies (id, name, country_code, time_zone) values
  (pg_temp.u('agencyA'), 'Agency A', 'GB', 'Europe/London'),
  (pg_temp.u('agencyB'), 'Agency B', 'GB', 'Europe/London');

insert into private.platform_staff (user_id) values (pg_temp.u('ps'));

do $$
begin
  perform private.create_owner(pg_temp.u('agencyA'), pg_temp.u('a'), 'Owner A');
  perform pg_temp.do_as('a', format('select public.add_member(%L, %L, %L)',
    pg_temp.u('m'), 'registered_manager', 'Manager A'));
  perform pg_temp.do_as('m', format('select public.add_member(%L, %L, %L)',
    pg_temp.u('k'), 'coordinator', 'Coord A'));
  perform pg_temp.do_as('k', format('select public.add_member(%L, %L, %L)',
    pg_temp.u('c1'), 'carer', 'Carer One A'));
  perform pg_temp.do_as('k', format('select public.add_member(%L, %L, %L)',
    pg_temp.u('c2'), 'carer', 'Carer Two A'));
  perform private.create_owner(pg_temp.u('agencyB'), pg_temp.u('bo'), 'Owner B');
  perform pg_temp.do_as('bo', format('select public.add_member(%L, %L, %L)',
    pg_temp.u('bk'), 'coordinator', 'Coord B'));
  perform pg_temp.do_as('bk', format('select public.add_member(%L, %L, %L)',
    pg_temp.u('bc'), 'carer', 'Carer B'));
end $$;

insert into public.clients
  (id, agency_id, display_name, date_of_birth, address_line1, town, postcode, responsible_member_id)
values
  (pg_temp.u('clA'),  pg_temp.u('agencyA'), 'Visit Testclient A',  '1940-01-01', '1 Fake Street', 'Faketown', 'ZZ1 1ZZ', pg_temp.mid('k')),
  (pg_temp.u('clA2'), pg_temp.u('agencyA'), 'Visit Testclient A2', '1941-02-02', '2 Fake Street', 'Faketown', 'ZZ1 1ZZ', pg_temp.mid('k')),
  (pg_temp.u('clB'),  pg_temp.u('agencyB'), 'Visit Testclient B',  '1942-03-03', '3 Fake Street', 'Faketown', 'ZZ2 2ZZ', pg_temp.mid('bk'));

insert into public.visits
  (id, agency_id, client_id, assigned_member_id, planned_start, planned_end, created_by,
   cancelled_at, cancelled_by, cancel_reason)
values
  (pg_temp.u('vA1'), pg_temp.u('agencyA'), pg_temp.u('clA'), pg_temp.mid('c1'),
   '2027-01-10 09:00+00', '2027-01-10 10:00+00', pg_temp.mid('k'), null, null, null),
  (pg_temp.u('vA2'), pg_temp.u('agencyA'), pg_temp.u('clA'), pg_temp.mid('c1'),
   '2027-01-11 09:00+00', '2027-01-11 10:00+00', pg_temp.mid('k'), now(), pg_temp.mid('k'), 'client_cancelled'),
  (pg_temp.u('vA3'), pg_temp.u('agencyA'), pg_temp.u('clA2'), pg_temp.mid('c2'),
   '2027-01-10 11:00+00', '2027-01-10 12:00+00', pg_temp.mid('k'), null, null, null),
  (pg_temp.u('vB1'), pg_temp.u('agencyB'), pg_temp.u('clB'), pg_temp.mid('bc'),
   '2027-01-10 09:00+00', '2027-01-10 10:00+00', pg_temp.mid('bk'), null, null, null);

-- Run every pending deferred check once now, so the tests below start clean.
set constraints all immediate;
set constraints all deferred;

-- ===== P01-P06: protection =====
select ok((select c.relrowsecurity from pg_class c where c.oid = 'public.visits'::regclass),
  'P01 row-level security is on for visits');
select is(
  (select string_agg(a.attname::text, ', ' order by a.attname::text collate "C")
     from pg_attribute a
    where a.attrelid = 'public.visits'::regclass and a.attnum > 0 and not a.attisdropped
      and has_column_privilege('authenticated', 'public.visits'::regclass, a.attnum, 'select')),
  'agency_id, assigned_member_id, cancel_reason, cancelled_at, cancelled_by, client_id, '
  'created_at, created_by, id, planned_end, planned_start',
  'P02 signed-in users may select exactly the 11 visit columns');
select ok(not has_table_privilege('authenticated', 'public.visits', 'insert,update,delete,truncate')
          and not has_any_column_privilege('authenticated', 'public.visits', 'insert,update'),
  'P03 signed-in users may not insert, update, delete or truncate visits');
select ok(not has_table_privilege('anon', 'public.visits',
                                  'select,insert,update,delete,truncate,references,trigger')
          and not has_any_column_privilege('anon', 'public.visits', 'select,insert,update,references'),
  'P04 anon holds no privilege on visits');
select ok(has_table_privilege('service_role', 'public.visits', 'select'),
  'P05 the service role may read visits');
select ok(not has_table_privilege('service_role', 'public.visits', 'insert,update,delete,truncate')
          and not has_any_column_privilege('service_role', 'public.visits', 'insert,update'),
  'P06 the service role may not insert, update, delete or truncate visits');

-- ===== K01-K11: links and checks (as postgres, so the table itself refuses) =====
select matches(pg_temp.try(pg_temp.ins(jsonb_build_object('client_id', pg_temp.u('clB')))),
  'visits_client_same_agency_fkey',
  'K01 a visit cannot point at another agency''s client');
select matches(pg_temp.try(pg_temp.ins(jsonb_build_object('assigned_member_id', pg_temp.mid('bc')))),
  'visits_assigned_same_agency_fkey',
  'K02 a visit cannot be assigned to a member of another agency');
select matches(pg_temp.try(pg_temp.ins(jsonb_build_object('created_by', pg_temp.mid('bk')))),
  'visits_created_by_same_agency_fkey',
  'K03 a visit cannot be created by a member of another agency');
select matches(pg_temp.try(pg_temp.ins(jsonb_build_object(
    'cancelled_at', now(), 'cancelled_by', pg_temp.mid('bk'), 'cancel_reason', 'other'))),
  'visits_cancelled_by_same_agency_fkey',
  'K04 a visit cannot be cancelled by a member of another agency');
select matches(pg_temp.try(pg_temp.ins(jsonb_build_object(
    'planned_start', '2027-01-10 09:00:00+00', 'planned_end', '2027-01-10 09:00:00+00'))),
  'visits_planned_order_check',
  'K05 a visit cannot end when it starts');
select matches(pg_temp.try(pg_temp.ins(jsonb_build_object(
    'planned_start', '2027-01-10 09:00:00+00', 'planned_end', '2027-01-10 08:00:00+00'))),
  'visits_planned_order_check',
  'K06 a visit cannot end before it starts');
select matches(pg_temp.try(pg_temp.ins(jsonb_build_object(
    'planned_start', '2027-01-10 09:00:00+00', 'planned_end', '2027-01-11 09:01:00+00'))),
  'visits_planned_length_check',
  'K07 a visit cannot be longer than 24 hours');
select is(pg_temp.try(pg_temp.ins(jsonb_build_object(
    'planned_start', '2027-01-10 09:00:00+00', 'planned_end', '2027-01-11 09:00:00+00'))),
  'ok',
  'K08 a visit of exactly 24 hours is accepted');
select matches(pg_temp.try(pg_temp.ins(jsonb_build_object(
    'cancelled_at', now(), 'cancelled_by', pg_temp.mid('k'), 'cancel_reason', 'sick'))),
  'visits_cancel_reason_check',
  'K09 an unknown cancel reason is refused');
select matches(pg_temp.try(pg_temp.ins(jsonb_build_object('cancelled_at', now()))),
  'visits_cancel_complete_check',
  'K10 a cancellation without who and why is refused');
select matches(pg_temp.try(pg_temp.ins(jsonb_build_object('cancel_reason', 'other'))),
  'visits_cancel_complete_check',
  'K11 a cancel reason on a visit that is not cancelled is refused');

-- ===== G01-G10: the guard (as postgres, so it holds on every path) =====
select is(pg_temp.try(format(
    'update public.visits set planned_start = planned_start - interval ''1 hour'' where id = %L',
    pg_temp.u('vA1'))),
  'error:A visit''s plan cannot be changed',
  'G01 the planned times cannot be changed');
select is(pg_temp.try(format(
    'update public.visits set assigned_member_id = %L where id = %L',
    pg_temp.mid('c2'), pg_temp.u('vA1'))),
  'error:A visit''s plan cannot be changed',
  'G02 the assignee cannot be changed');
select is(pg_temp.try(format(
    'update public.visits set client_id = %L where id = %L',
    pg_temp.u('clA2'), pg_temp.u('vA1'))),
  'error:A visit''s plan cannot be changed',
  'G03 the client cannot be changed');
select is(pg_temp.try(format(
    'update public.visits set id = gen_random_uuid() where id = %L', pg_temp.u('vA1'))),
  'error:A visit''s plan cannot be changed',
  'G04 the id cannot be changed');
select is(pg_temp.try(format(
    'update public.visits set planned_start = planned_start where id = %L', pg_temp.u('vA1'))),
  'ok',
  'G05 an update that changes nothing is allowed');
select is(pg_temp.try(format(
    'update public.visits set cancelled_at = now(), cancelled_by = %L, cancel_reason = %L where id = %L',
    pg_temp.mid('k'), 'staff_unavailable', pg_temp.u('vA1'))),
  'ok',
  'G06 a visit can be cancelled once');
select is(pg_temp.try(format(
    'update public.visits set cancel_reason = %L where id = %L', 'other', pg_temp.u('vA2'))),
  'error:A cancelled visit cannot be changed',
  'G07 a cancelled visit''s reason cannot be changed');
select is(pg_temp.try(format(
    'update public.visits set cancelled_at = null, cancelled_by = null, cancel_reason = null where id = %L',
    pg_temp.u('vA2'))),
  'error:A cancelled visit cannot be changed',
  'G08 a cancelled visit cannot be un-cancelled');
select is(pg_temp.try(format(
    'update public.visits set planned_end = planned_end + interval ''1 hour'' where id = %L',
    pg_temp.u('vA2'))),
  'error:A cancelled visit cannot be changed',
  'G09 a cancelled visit''s plan cannot be changed');
select is(pg_temp.try(format('delete from public.visits where id = %L', pg_temp.u('vA1'))),
  'ok',
  'G10 a delete is not blocked by the guard (erase_client removes a client''s visits)');

-- ===== R01-R16: who sees what =====
-- Directly from the table everybody sees only the visits assigned to them (since
-- migration 41). Managers get the agency's visits from list_visits, which is logged.
select is(pg_temp.seen('a'), 'ok:0', 'R01 the owner, with no visit of their own, reads none directly');
select is(pg_temp.listed('a'), 'ok:' || concat_ws(' ', pg_temp.u('vA1'), pg_temp.u('vA3'), pg_temp.u('vA2') || '(cancelled)'),
  'R13 the owner gets all 3 of the agency''s visits from list_visits, the cancelled one included');
select is(pg_temp.seen('m'), 'ok:0', 'R02 the manager, with no visit of their own, reads none directly');
select is(pg_temp.listed('m'), 'ok:' || concat_ws(' ', pg_temp.u('vA1'), pg_temp.u('vA3'), pg_temp.u('vA2') || '(cancelled)'),
  'R14 the manager gets all 3 of the agency''s visits from list_visits, the cancelled one included');
select is(pg_temp.seen('k'), 'ok:0', 'R03 the coordinator, with no visit of their own, reads none directly');
select is(pg_temp.listed('k'), 'ok:' || concat_ws(' ', pg_temp.u('vA1'), pg_temp.u('vA3'), pg_temp.u('vA2') || '(cancelled)'),
  'R15 the coordinator gets all 3 of the agency''s visits from list_visits, the cancelled one included');
select is(pg_temp.seen('c1'), 'ok:2', 'R04 Carer 1 sees exactly their own 2 visits');
select is(pg_temp.q_as('authenticated', pg_temp.u('c1'),
    format('select count(*)::text from public.visits where id = %L', pg_temp.u('vA2'))),
  'ok:1',
  'R05 Carer 1 sees their own cancelled visit');
select is(pg_temp.seen('c2'), 'ok:1', 'R06 Carer 2 sees exactly their own 1 visit');
select is(pg_temp.q_as('authenticated', pg_temp.u('c2'),
    format('select count(*)::text from public.visits where assigned_member_id = %L', pg_temp.mid('c1'))),
  'ok:0',
  'R07 Carer 2 sees none of Carer 1''s visits');
select is(pg_temp.seen('bc'), 'ok:1', 'R08 Agency B''s carer sees only their own visit');
select is(pg_temp.q_as('authenticated', pg_temp.u('bc'),
    format('select count(*)::text from public.visits where agency_id = %L', pg_temp.u('agencyA'))),
  'ok:0',
  'R09 Agency B''s carer sees none of Agency A''s visits');
select is(pg_temp.seen('bk'), 'ok:0', 'R10 Agency B''s coordinator, with no visit of their own, reads none directly');
select is(pg_temp.listed('bk'), 'ok:' || pg_temp.u('vB1'),
  'R16 Agency B''s coordinator gets only Agency B''s visit from list_visits');
select is(pg_temp.seen('ps'), 'ok:0', 'R11 platform staff see no visits through the API');
select matches(pg_temp.q_as('anon', null, 'select count(*)::text from public.visits'),
  '^error:permission denied',
  'R12 anon cannot read visits');

-- ===== D01-D06: a deactivated member's visits stay assigned =====
create temp table visits_before_deactivation as
  select * from public.visits v where v.assigned_member_id = pg_temp.mid('c1');

do $$
begin
  perform pg_temp.do_as('m', format('select public.deactivate_member(%L)', pg_temp.mid('c1')));
end $$;

select is(
  (select array_agg(row(v.*)::text order by v.id) from public.visits v
    where v.assigned_member_id = pg_temp.mid('c1')),
  (select array_agg(row(s.*)::text order by s.id) from visits_before_deactivation s),
  'D01 deactivating Carer 1 leaves their visits exactly as they were');
select ok((select v.cancelled_at is null from public.visits v where v.id = pg_temp.u('vA1')),
  'D02 Carer 1''s open visit is not cancelled by the deactivation');
select is(pg_temp.seen('k'), 'ok:0',
  'D03 the coordinator reads none of Carer 1''s visits directly after the deactivation either');
select is(pg_temp.listed('k'), 'ok:' || concat_ws(' ', pg_temp.u('vA1'), pg_temp.u('vA3'), pg_temp.u('vA2') || '(cancelled)'),
  'D06 the coordinator still gets all 3 visits from list_visits, Carer 1''s included');
select is(pg_temp.seen('c1'), 'ok:0',
  'D04 the deactivated Carer 1 sees no visits');

do $$
begin
  perform pg_temp.do_as('m', format('select public.reactivate_member(%L)', pg_temp.mid('c1')));
end $$;

select is(pg_temp.seen('c1'), 'ok:2',
  'D05 after reactivation Carer 1 sees their 2 visits again');

-- ===== W01-W06: no direct writes through the API =====
select matches(pg_temp.exec_as('authenticated', pg_temp.u('c1'), format(
    'insert into public.visits (agency_id, client_id, assigned_member_id, planned_start, planned_end, created_by) '
    'values (%L, %L, %L, %L, %L, %L)',
    pg_temp.u('agencyA'), pg_temp.u('clA'), pg_temp.mid('c1'),
    '2027-01-12 09:00+00', '2027-01-12 10:00+00', pg_temp.mid('c1'))),
  '^error:permission denied',
  'W01 Carer 1 cannot insert a visit directly');
select matches(pg_temp.exec_as('authenticated', pg_temp.u('k'), format(
    'insert into public.visits (agency_id, client_id, assigned_member_id, planned_start, planned_end, created_by) '
    'values (%L, %L, %L, %L, %L, %L)',
    pg_temp.u('agencyA'), pg_temp.u('clA'), pg_temp.mid('c1'),
    '2027-01-12 09:00+00', '2027-01-12 10:00+00', pg_temp.mid('k'))),
  '^error:permission denied',
  'W02 the coordinator cannot insert a visit directly');
select matches(pg_temp.exec_as('authenticated', pg_temp.u('k'), format(
    'update public.visits set cancelled_at = now(), cancelled_by = %L, cancel_reason = %L where id = %L',
    pg_temp.mid('k'), 'other', pg_temp.u('vA1'))),
  '^error:permission denied',
  'W03 the coordinator cannot cancel a visit by a direct update');
select matches(pg_temp.exec_as('authenticated', pg_temp.u('k'),
    format('delete from public.visits where id = %L', pg_temp.u('vA1'))),
  '^error:permission denied',
  'W04 the coordinator cannot delete a visit directly');
select matches(pg_temp.exec_as('authenticated', pg_temp.u('c1'),
    format('delete from public.visits where id = %L', pg_temp.u('vA1'))),
  '^error:permission denied',
  'W05 Carer 1 cannot delete their own visit directly');
select matches(pg_temp.exec_as('authenticated', pg_temp.u('a'), format(
    'update public.visits set planned_start = planned_start where id = %L', pg_temp.u('vA1'))),
  '^error:permission denied',
  'W06 the owner cannot update a visit directly');

select * from finish();
rollback;
