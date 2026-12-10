-- Task 5: public.audit_events (migration 9): protection, constraints, visibility.
-- Rules: backend/docs/audit-events.md. Everything rolls back at the end.
-- Events are planted with action 'test.planted', and every visibility check
-- looks only at those, so the real events written by the member functions
-- (migration 10) do not change these results.
begin;
create extension if not exists pgtap with schema extensions;
select plan(35);

-- ===== Temporary helpers (they disappear when the test ends) =====
-- Fake, deterministic ids from a short name.
create function pg_temp.u(n text) returns uuid language sql immutable as $$
  select md5('kharis-ae-' || n)::uuid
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

-- Run a query as a signed-in actor; returns 'ok:<first value>' or 'error:<message>'.
create function pg_temp.call_as(actor text, q text) returns text
language plpgsql as $$
declare v text; msg text;
begin
  perform set_config('request.jwt.claims',
    json_build_object('sub', pg_temp.u(actor), 'role', 'authenticated')::text, true);
  begin
    set local role authenticated;
    execute q into v;
    msg := 'ok:' || coalesce(v, '');
  exception when others then
    msg := 'error:' || sqlerrm;
  end;
  reset role;
  perform set_config('request.jwt.claims', '', true);
  return msg;
end $$;

-- The sorted tags of the planted events a signed-in user can see.
create function pg_temp.seen(n text) returns text language sql as $$
  select pg_temp.call_as(n,
    $q$select coalesce(string_agg(e.details ->> 'tag', ','
                                  order by (e.details ->> 'tag') collate "C"), '')
         from public.audit_events e where e.action = 'test.planted'$q$)
$$;

-- A record_audit call as SQL text (for throws_ok and lives_ok).
create function pg_temp.rec(agency uuid, src text, actor uuid, act text,
                            stype text, details text) returns text
language sql immutable as $$
  select format('select private.record_audit(%L, %L, %L, %L, %L, %L, %L::jsonb)',
                agency, src, actor, act, stype, agency, details)
$$;

-- ===== Fake data =====
-- Agency A: owner a manages admin p and managers b and c.
--   b manages coordinators b1 and bd (bd is deactivated); b1 manages carer b1k.
--   c manages coordinator c1 and carer ck.
-- Agency X: owner x. Platform staff: ps (no membership).
insert into auth.users (id, email)
select pg_temp.u(n), n || '@test.local'
  from unnest(array['a', 'p', 'b', 'c', 'b1', 'b1k', 'bd', 'c1', 'ck', 'x', 'ps']) n;

insert into public.agencies (id, name, country_code, time_zone) values
  (pg_temp.u('agencyA'), 'Agency A', 'GB', 'Europe/London'),
  (pg_temp.u('agencyX'), 'Agency X', 'GB', 'Europe/London');

insert into private.platform_staff (user_id) values (pg_temp.u('ps'));

do $$
declare r text;
begin
  perform private.create_owner(pg_temp.u('agencyA'), pg_temp.u('a'), 'A');
  perform pg_temp.add_as('a', 'p', 'admin', 'P');
  perform pg_temp.add_as('a', 'b', 'registered_manager', 'B');
  perform pg_temp.add_as('a', 'c', 'registered_manager', 'C');
  perform pg_temp.add_as('b', 'b1', 'coordinator', 'B1');
  perform pg_temp.add_as('b', 'bd', 'coordinator', 'BD');
  perform pg_temp.add_as('b1', 'b1k', 'carer', 'B1K');
  perform pg_temp.add_as('c', 'c1', 'coordinator', 'C1');
  perform pg_temp.add_as('c', 'ck', 'carer', 'CK');
  perform private.create_owner(pg_temp.u('agencyX'), pg_temp.u('x'), 'X');

  r := pg_temp.call_as('b', format('select public.deactivate_member(%L)::text', pg_temp.mid('bd')));
  if r not like 'ok:%' then
    raise exception 'fixture: deactivating bd failed: %', r;
  end if;

  -- One app event by each member of A, tagged with their short name.
  perform private.record_audit(pg_temp.u('agencyA'), 'app', pg_temp.mid(n), 'test.planted',
                               'member', pg_temp.mid(n), jsonb_build_object('tag', n))
     from unnest(array['a', 'p', 'b', 'c', 'b1', 'b1k', 'bd', 'c1', 'ck']) n;
  -- An operator and a system event in A (no actor).
  perform private.record_audit(pg_temp.u('agencyA'), 'operator', null, 'test.planted',
                               'agency', pg_temp.u('agencyA'), '{"tag": "op"}');
  perform private.record_audit(pg_temp.u('agencyA'), 'system', null, 'test.planted',
                               'agency', pg_temp.u('agencyA'), '{"tag": "sys"}');
  -- Agency X: an app event by x and an operator event.
  perform private.record_audit(pg_temp.u('agencyX'), 'app', pg_temp.mid('x'), 'test.planted',
                               'member', pg_temp.mid('x'), '{"tag": "x"}');
  perform private.record_audit(pg_temp.u('agencyX'), 'operator', null, 'test.planted',
                               'agency', pg_temp.u('agencyX'), '{"tag": "xop"}');
end $$;

-- ===== P: protection and grants =====
select ok(pg_temp.exec_as('authenticated', pg_temp.u('a'),
    format($q$insert into public.audit_events
                (agency_id, source, actor_membership_id, action, subject_type, subject_id)
              values (%L, 'app', %L, 'test.planted', 'member', %L)$q$,
           pg_temp.u('agencyA'), pg_temp.mid('a'), pg_temp.mid('a')))
    like 'error:permission denied%',
  'P01 a signed-in user cannot insert an audit event');

select ok(pg_temp.exec_as('authenticated', pg_temp.u('a'),
    $q$update public.audit_events set details = '{}'$q$)
    like 'error:permission denied%',
  'P02 a signed-in user cannot update an audit event');

select ok(pg_temp.exec_as('authenticated', pg_temp.u('a'),
    'delete from public.audit_events')
    like 'error:permission denied%',
  'P03 a signed-in user cannot delete an audit event');

select ok(pg_temp.exec_as('anon', null, 'select 1 from public.audit_events')
    like 'error:permission denied%',
  'P04 anon cannot read audit events');

select ok(pg_temp.exec_as('anon', null,
    pg_temp.rec(pg_temp.u('agencyA'), 'operator', null, 'test.planted', 'agency', '{}'))
    like 'error:permission denied%',
  'P05 anon cannot call record_audit');

select ok(pg_temp.exec_as('authenticated', pg_temp.u('a'),
    pg_temp.rec(pg_temp.u('agencyA'), 'app', pg_temp.mid('a'), 'test.planted', 'member', '{}'))
    like 'error:permission denied%',
  'P06 a signed-in user cannot call record_audit');

select ok(pg_temp.exec_as('service_role', null,
    pg_temp.rec(pg_temp.u('agencyA'), 'operator', null, 'test.planted', 'agency', '{}'))
    like 'error:permission denied%',
  'P07 the service role cannot call record_audit');

select ok(pg_temp.exec_as('anon', null, 'select private.my_team_ids()')
    like 'error:permission denied%',
  'P08 anon cannot call my_team_ids');

select is(pg_temp.exec_as('service_role', null,
    $q$select 1 from public.audit_events where action = 'test.planted'$q$),
  'ok:13', 'P09 the service role can read every audit event, in every agency');

select ok(pg_temp.exec_as('service_role', null,
    format($q$insert into public.audit_events
                (agency_id, source, action, subject_type, subject_id)
              values (%L, 'operator', 'test.planted', 'agency', %L)$q$,
           pg_temp.u('agencyA'), pg_temp.u('agencyA')))
    like 'error:permission denied%',
  'P10 the service role cannot insert an audit event directly');

select throws_ok(
  $q$update public.audit_events set details = '{}' where action = 'test.planted'$q$,
  'P0001', 'Audit events cannot be changed or deleted',
  'P11 postgres (the privileged path) cannot update an audit event');

select throws_ok(
  $q$delete from public.audit_events where action = 'test.planted'$q$,
  'P0001', 'Audit events cannot be changed or deleted',
  'P12 postgres (the privileged path) cannot delete an audit event');

select throws_ok('truncate public.audit_events',
  'P0001', 'Audit events cannot be changed or deleted',
  'P13 postgres (the privileged path) cannot truncate audit events');

select ok((select c.relrowsecurity from pg_class c where c.oid = 'public.audit_events'::regclass),
  'P14 row-level security is on for audit_events');

-- ===== C: constraints (as postgres, through record_audit) =====
select lives_ok(
  pg_temp.rec(pg_temp.u('agencyA'), 'app', pg_temp.mid('a'), 'test.control', 'member', '{"tag": "ctl"}'),
  'C01 a valid event is accepted');

select throws_ok(
  pg_temp.rec(pg_temp.u('agencyA'), 'app', pg_temp.mid('a'), 'Member.Added', 'member', '{}'),
  '23514', 'new row for relation "audit_events" violates check constraint "audit_events_action_check"',
  'C02 an action code with capitals is rejected');

select throws_ok(
  pg_temp.rec(pg_temp.u('agencyA'), 'app', pg_temp.mid('a'), 'member_added', 'member', '{}'),
  '23514', 'new row for relation "audit_events" violates check constraint "audit_events_action_check"',
  'C03 an action code without a dot is rejected');

select throws_ok(
  pg_temp.rec(pg_temp.u('agencyA'), 'app', pg_temp.mid('a'), 'test.planted', 'Member', '{}'),
  '23514', 'new row for relation "audit_events" violates check constraint "audit_events_subject_type_check"',
  'C04 a bad subject type is rejected');

select throws_ok(
  pg_temp.rec(pg_temp.u('agencyA'), 'app', null, 'test.planted', 'member', '{}'),
  '23514', 'new row for relation "audit_events" violates check constraint "audit_events_actor_matches_source_check"',
  'C05 an app event without an actor is rejected');

select throws_ok(
  pg_temp.rec(pg_temp.u('agencyA'), 'operator', pg_temp.mid('a'), 'test.planted', 'member', '{}'),
  '23514', 'new row for relation "audit_events" violates check constraint "audit_events_actor_matches_source_check"',
  'C06 an operator event with an actor is rejected');

select throws_ok(
  pg_temp.rec(pg_temp.u('agencyA'), 'app', pg_temp.mid('a'), 'test.planted', 'member', '[]'),
  '23514', 'new row for relation "audit_events" violates check constraint "audit_events_details_object_check"',
  'C07 details that are not a JSON object are rejected');

select throws_ok(
  pg_temp.rec(pg_temp.u('agencyA'), 'app', pg_temp.mid('a'), 'test.planted', 'member',
              jsonb_build_object('tag', repeat('x', 2100))::text),
  '23514', 'new row for relation "audit_events" violates check constraint "audit_events_details_size_check"',
  'C08 details over 2048 bytes are rejected');

select throws_ok(
  pg_temp.rec(pg_temp.u('agencyA'), 'app', pg_temp.mid('x'), 'test.planted', 'member', '{}'),
  '23503', 'insert or update on table "audit_events" violates foreign key constraint "audit_events_actor_same_agency_fkey"',
  'C09 an actor from another agency is rejected');

-- ===== V: visibility (planted events only) =====
select is(pg_temp.seen('a'), 'ok:a,b,b1,b1k,bd,c,c1,ck,op,p,sys',
  'V01 the owner sees every app event of the agency, plus operator and system events');
select is(pg_temp.seen('p'), 'ok:op,p,sys',
  'V02 an admin with no team sees their own events, plus operator and system events');
select is(pg_temp.seen('b'), 'ok:b,b1,b1k,bd',
  'V03 a manager sees their branch (deactivated members included), not a sibling branch or operator events');
select is(pg_temp.seen('c'), 'ok:c,c1,ck',
  'V04 the other manager sees only their own branch');
select is(pg_temp.seen('b1'), 'ok:b1,b1k',
  'V05 a coordinator sees their own events and their carers''');
select is(pg_temp.seen('c1'), 'ok:c1',
  'V06 a coordinator with no carers sees only their own events');
select is(pg_temp.seen('b1k'), 'ok:b1k',
  'V07 a carer sees only events they caused');
select is(pg_temp.seen('bd'), 'ok:',
  'V08 a deactivated member sees nothing');
select is(pg_temp.seen('x'), 'ok:x,xop',
  'V09 another agency''s owner sees only their own agency''s events');
select is(pg_temp.seen('ps'), 'ok:',
  'V10 platform staff see no audit events');
select is(pg_temp.call_as('b', 'select count(*)::text from private.my_team_ids()'), 'ok:4',
  'V11 my_team_ids gives the caller and everyone beneath them');
select is(pg_temp.call_as('bd', 'select count(*)::text from private.my_team_ids()'), 'ok:0',
  'V12 my_team_ids gives nothing to a deactivated caller');

select * from finish();
rollback;
