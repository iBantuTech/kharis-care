-- Task 8: private.discharge_client (migration 17): who may run it, what it
-- refuses, that it changes only the status, the one audit event it writes,
-- and that the commit-time responsible-person rule still holds, also for a
-- contained agency. Rules: backend/docs/clients.md, backend/docs/audit-events.md.
-- Fake data only. Everything rolls back.
begin;
create extension if not exists pgtap with schema extensions;
select plan(24);

-- ===== Temporary helpers (they disappear when the test ends) =====
-- Fake, deterministic ids from a short name.
create function pg_temp.u(n text) returns uuid language sql immutable as $$
  select md5('kharis-opdis-' || n)::uuid
$$;

-- Membership id of a fake user.
create function pg_temp.mid(n text) returns uuid language sql stable as $$
  select m.id from public.memberships m where m.user_id = pg_temp.u(n)
$$;

-- A fake client's id.
create function pg_temp.k(n text) returns uuid language sql immutable as $$
  select pg_temp.u('client-' || n)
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

-- add_member as a signed-in actor. Fails loudly (for fixtures).
create function pg_temp.add_as(actor text, newbie text, r public.app_role, name text) returns uuid
language plpgsql as $$
declare v uuid;
begin
  perform set_config('request.jwt.claims',
    json_build_object('sub', pg_temp.u(actor), 'role', 'authenticated')::text, true);
  set local role authenticated;
  v := public.add_member(pg_temp.u(newbie), r, name);
  reset role;
  perform set_config('request.jwt.claims', '', true);
  return v;
end $$;

-- Run statements as postgres (the privileged path), force the deferred
-- checks to run now, then undo everything. Returns 'ok' or 'error:<message>'.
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

-- The discharge_client call.
create function pg_temp.disq(k uuid, ref text) returns text language sql immutable as $$
  select format('select private.discharge_client(%L, %L)', k, ref)
$$;

-- A fake client, inserted on the privileged path (fixtures only).
create function pg_temp.mk(n text, agency text, resp text, st text) returns void
language sql as $$
  insert into public.clients
    (id, agency_id, display_name, date_of_birth, address_line1, town, postcode,
     status, responsible_member_id)
  values
    (pg_temp.k(n), pg_temp.u(agency), 'Client ' || n, '1945-03-03', '7 Fake Road',
     'Faketown', 'ZZ7 7ZZ', st, pg_temp.mid(resp))
$$;

-- Every audit event written after the mark, oldest first. (plpgsql, so the
-- mark table may be created later, just before the tests.)
create function pg_temp.ev() returns jsonb language plpgsql stable as $$
begin
  return (
    select coalesce(jsonb_agg(jsonb_build_object(
             'agency', e.agency_id, 'source', e.source, 'actor', e.actor_membership_id,
             'action', e.action, 'subject_type', e.subject_type,
             'subject_id', e.subject_id, 'details', e.details) order by e.id), '[]'::jsonb)
      from public.audit_events e
     where e.id > (select m.mark from pg_temp.mark m));
end $$;

-- ===== Fake data =====
-- Agency A: owner a manages registered manager b; b manages coordinator b1;
--   b1 manages carer b1k.
--   Clients: ka (b1, active), kh (b1, on_hold), kd (b1, discharged),
--   kother (b, active).
-- Agency X: owner x. Client kx (x, active).
-- Agency C: owner c manages coordinator c1. Client kc (c1, active).
--   Agency C is then contained (every member deactivated).
insert into auth.users (id, email)
select pg_temp.u(n), n || '@test.local'
  from unnest(array['a', 'b', 'b1', 'b1k', 'x', 'c', 'c1']) n;

insert into public.agencies (id, name, country_code, time_zone) values
  (pg_temp.u('agencyA'), 'Agency A', 'GB', 'Europe/London'),
  (pg_temp.u('agencyX'), 'Agency X', 'GB', 'Europe/London'),
  (pg_temp.u('agencyC'), 'Agency C', 'GB', 'Europe/London');

do $$
begin
  perform private.create_owner(pg_temp.u('agencyA'), pg_temp.u('a'), 'A');
  perform pg_temp.add_as('a', 'b', 'registered_manager', 'B');
  perform pg_temp.add_as('b', 'b1', 'coordinator', 'B1');
  perform pg_temp.add_as('b1', 'b1k', 'carer', 'B1K');
  perform private.create_owner(pg_temp.u('agencyX'), pg_temp.u('x'), 'X');
  perform private.create_owner(pg_temp.u('agencyC'), pg_temp.u('c'), 'C');
  perform pg_temp.add_as('c', 'c1', 'coordinator', 'C1');
  perform pg_temp.mk('ka', 'agencyA', 'b1', 'active');
  perform pg_temp.mk('kh', 'agencyA', 'b1', 'on_hold');
  perform pg_temp.mk('kd', 'agencyA', 'b1', 'discharged');
  perform pg_temp.mk('kother', 'agencyA', 'b', 'active');
  perform pg_temp.mk('kx', 'agencyX', 'x', 'active');
  perform pg_temp.mk('kc', 'agencyC', 'c1', 'active');
end $$;

-- The fixtures are checked now, as if they had been committed earlier.
set constraints all immediate;
set constraints all deferred;

do $$
begin
  perform private.contain_agency(pg_temp.u('agencyC'));
end $$;

-- Snapshots before any discharge, and the audit mark.
create temporary table snap as select c.id, to_jsonb(c) as j from public.clients c;
create temporary table mark as select coalesce(max(e.id), 0) as mark from public.audit_events e;

-- ===== Who can run it =====
select ok(has_function_privilege('service_role', 'private.discharge_client(uuid, text)', 'execute'),
  '01 the service role can run discharge_client');
select ok(not has_function_privilege('authenticated', 'private.discharge_client(uuid, text)', 'execute'),
  '02 authenticated has no execute right on discharge_client');
select ok(pg_temp.exec_as('authenticated', pg_temp.u('a'),
            pg_temp.disq(pg_temp.k('ka'), 'DISCH-2027-001')) like 'error:permission denied%',
  '03 a signed-in admin (the owner) cannot run discharge_client');
select ok(pg_temp.exec_as('anon', null,
            pg_temp.disq(pg_temp.k('ka'), 'DISCH-2027-001')) like 'error:permission denied%',
  '04 anon cannot run discharge_client');

-- ===== Refusals =====
select is(pg_temp.exec_as('service_role', null, pg_temp.disq(pg_temp.u('noclient'), 'DISCH-2027-001')),
  'error:No client exists with that id',
  '05 an unknown client is refused');
select is(pg_temp.exec_as('service_role', null, pg_temp.disq(pg_temp.k('kd'), 'DISCH-2027-001')),
  'error:This client is already discharged',
  '06 a client who is already discharged is refused');
select is(pg_temp.exec_as('service_role', null, pg_temp.disq(pg_temp.k('ka'), null)),
  'error:A request reference such as DISCH-2027-001 is required',
  '07 a missing reference is refused');
select is(pg_temp.exec_as('service_role', null, pg_temp.disq(pg_temp.k('ka'), 'disch-2027-001')),
  'error:A request reference such as DISCH-2027-001 is required',
  '08 a lower-case reference is refused');
select is(pg_temp.exec_as('service_role', null, pg_temp.disq(pg_temp.k('ka'), 'AB')),
  'error:A request reference such as DISCH-2027-001 is required',
  '09 a too-short reference is refused');
select is(pg_temp.exec_as('service_role', null, pg_temp.disq(pg_temp.k('ka'), 'DISCH 2027 001')),
  'error:A request reference such as DISCH-2027-001 is required',
  '10 a reference with spaces is refused');
select ok(pg_temp.ev() = '[]'::jsonb
          and (select c.status from public.clients c where c.id = pg_temp.k('ka')) = 'active',
  '11 refused and unauthorised calls wrote no event and changed nothing');

-- ===== A valid call on ka =====
select is(pg_temp.exec_as('service_role', null, pg_temp.disq(pg_temp.k('ka'), 'DISCH-2027-001')),
  'ok:1',
  '12 the service role discharges an active client');
select is((select c.status from public.clients c where c.id = pg_temp.k('ka')), 'discharged',
  '13 the client is now discharged');
select is(
  (select to_jsonb(c) - 'status' - 'updated_at' from public.clients c where c.id = pg_temp.k('ka')),
  (select s.j - 'status' - 'updated_at' from snap s where s.id = pg_temp.k('ka')),
  '14 nothing but the status (and updated_at) changed on the client');
select is(pg_temp.ev(),
  jsonb_build_array(jsonb_build_object(
    'agency', pg_temp.u('agencyA'), 'source', 'operator', 'actor', null,
    'action', 'client.operator_discharged', 'subject_type', 'client',
    'subject_id', pg_temp.k('ka'),
    'details', jsonb_build_object('from_status', 'active', 'request_ref', 'DISCH-2027-001'))),
  '15 exactly one client.operator_discharged event: operator, no actor, the client, exact details');
select is(
  (select array_agg(k order by k) from public.audit_events e, jsonb_object_keys(e.details) k
    where e.id > (select m.mark from pg_temp.mark m)),
  array['from_status', 'request_ref'],
  '16 the details hold exactly from_status and request_ref');
select is((select to_jsonb(c) from public.clients c where c.id = pg_temp.k('kother')),
  (select s.j from snap s where s.id = pg_temp.k('kother')),
  '17 another client in the same agency is untouched');
select is((select to_jsonb(c) from public.clients c where c.id = pg_temp.k('kx')),
  (select s.j from snap s where s.id = pg_temp.k('kx')),
  '18 a client in another agency is untouched');
select is(
  (select count(*)::int from public.audit_events e
    where e.id > (select m.mark from pg_temp.mark m) and e.action = 'client.status_changed'),
  0,
  '19 no client.status_changed event was written');

-- ===== An on-hold client =====
select is(pg_temp.exec_as('service_role', null, pg_temp.disq(pg_temp.k('kh'), 'DISCH-2027-002')),
  'ok:1',
  '20 the service role discharges an on-hold client');
select is(
  (select e.details from public.audit_events e
    where e.id > (select m.mark from pg_temp.mark m) and e.subject_id = pg_temp.k('kh')),
  jsonb_build_object('from_status', 'on_hold', 'request_ref', 'DISCH-2027-002'),
  '21 the event records from_status on_hold');

-- ===== A contained agency =====
select is(pg_temp.exec_as('service_role', null, pg_temp.disq(pg_temp.k('kc'), 'DISCH-2027-003')),
  'ok:1',
  '22 a client of a contained agency (responsible person deactivated) can be discharged');

-- ===== The responsible-person rule still holds =====
select ok(
  pg_temp.try(format('update public.clients set responsible_member_id = %L where id = %L',
    pg_temp.mid('b1k'), pg_temp.k('ka')))
  like 'error:A client''s responsible person must be an active member of the agency who is not a carer%',
  '23 the responsible-person rule still refuses a carer after a discharge');
select lives_ok('set constraints all immediate',
  '24 every commit-time check passes after the discharges, the contained agency included');

select * from finish();
rollback;
