-- Task 16b: cancelling and erasing respect visit events (migration 28): a
-- started visit cannot be cancelled, erase_client removes a client's events
-- and their held copies, and a phone that sends after the erasure.
-- Rules: backend/docs/visits.md and backend/docs/clients.md. Fake data only.
-- Everything rolls back.
begin;
create extension if not exists pgtap with schema extensions;
select plan(30);

-- ===== Temporary helpers (they disappear when the test ends) =====
-- Fake, deterministic ids from a short name.
create function pg_temp.u(n text) returns uuid language sql immutable as $$
  select md5('kharis-ver-' || n)::uuid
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

-- Run a query as a role and user and keep its effects; returns
-- 'ok:<first value>' or 'error:<message>' (a refused call changes nothing).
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

-- What a phone sends: a valid event with a location, with some values changed.
create function pg_temp.sent(actor text, ev text, vis text, kind text default 'check_in',
                             ch jsonb default '{}')
returns jsonb language sql stable as $$
  select jsonb_build_object(
    'id', pg_temp.u(ev),
    'agency_id', (select m.agency_id from public.memberships m where m.user_id = pg_temp.u(actor)),
    'membership_id', pg_temp.mid(actor), 'visit_id', pg_temp.u(vis), 'kind', kind,
    'occurred_at', '2027-01-10 09:02:03+00'::timestamptz,
    'latitude', 51.507351, 'longitude', -0.127758, 'accuracy_m', 12.5,
    'location_unavailable', false) || ch
$$;

-- The changes that make it an event without a location.
create function pg_temp.noloc() returns jsonb language sql immutable as $$
  select '{"latitude": null, "longitude": null, "accuracy_m": null, "location_unavailable": true}'::jsonb
$$;

-- The call the phone makes for those values.
create function pg_temp.call(p jsonb) returns text language sql stable as $$
  select format(
    'select concat_ws(''/'', r->>''outcome'', r->>''reason_code'') '
    'from public.submit_visit_event(%L, %L, %L, %L, %L, %L, %L, %L, %L, %L) r',
    p->>'id', p->>'agency_id', p->>'membership_id', p->>'visit_id', p->>'kind', p->>'occurred_at',
    p->>'latitude', p->>'longitude', p->>'accuracy_m', p->>'location_unavailable')
$$;

-- Send an event as a signed-in user: 'ok:<outcome>[/<reason>]' or 'error:<message>'.
create function pg_temp.sub(actor text, ev text, vis text, kind text default 'check_in',
                            ch jsonb default '{}', r text default 'authenticated')
returns text language sql as $$
  select pg_temp.q_as(r, pg_temp.u(actor), pg_temp.call(pg_temp.sent(actor, ev, vis, kind, ch)))
$$;

-- The held row of an event.
create function pg_temp.hid(ev text) returns uuid language sql stable as $$
  select h.id from public.held_records h
   where h.target_table = 'visit_events' and h.record_id = pg_temp.u(ev)
$$;

-- A statement as a signed-in user: 'ok:1' or 'error:<message>'.
create function pg_temp.acc(who text, ev text) returns text language sql as $$
  select pg_temp.exec_as('authenticated', pg_temp.u(who),
    format('select public.accept_held_record(%L)', pg_temp.hid(ev)))
$$;
create function pg_temp.dis(who text, ev text, note text) returns text language sql as $$
  select pg_temp.exec_as('authenticated', pg_temp.u(who),
    format('select public.dismiss_held_record(%L, %L, %L)', pg_temp.hid(ev), 'entered_elsewhere', note))
$$;
create function pg_temp.cancel(who text, vis text) returns text language sql as $$
  select pg_temp.exec_as('authenticated', pg_temp.u(who),
    format('select public.cancel_visit(%L, %L)', pg_temp.u(vis), 'client_cancelled'))
$$;

-- For fixtures: fails loudly unless the result is the expected one.
create function pg_temp.must(got text, want text) returns void language plpgsql as $$
begin
  if got is distinct from want then
    raise exception 'fixture: got %, want %', got, want;
  end if;
end $$;

-- How many rows still hold the erased client's location, in either table.
create function pg_temp.traces() returns int language sql stable as $$
  select (select count(*)::int from public.visit_events e where e.latitude = 12.345678)
       + (select count(*)::int from public.held_records h where h.payload::text like '%12.345678%')
$$;

-- ===== Fake data =====
-- Agency A: owner a > manager m > coordinators k and k2; k > carers c1 and c2.
--   Client clA (stays) and client clX (erased later), both responsible k.
--   Visits to clA: vIn, vOut, vNone and vCx (cancelled) for c1; vHeld for c2.
--   Visits to clX: x1 and x2 (cancelled) for c1; x3 for c2.
-- Events at clX carry the latitude 12.345678, so any trace can be found.
insert into auth.users (id, email)
select pg_temp.u(n), 'ver.' || n || '@test.local'
  from unnest(array['a', 'm', 'k', 'k2', 'c1', 'c2']) n;

insert into public.agencies (id, name, country_code, time_zone) values
  (pg_temp.u('agencyA'), 'Agency A', 'GB', 'Europe/London');

do $$
begin
  perform private.create_owner(pg_temp.u('agencyA'), pg_temp.u('a'), 'Owner A');
  perform pg_temp.do_as('a', format('select public.add_member(%L, %L, %L)',
    pg_temp.u('m'), 'registered_manager', 'Manager A'));
  perform pg_temp.do_as('m', format('select public.add_member(%L, %L, %L)',
    pg_temp.u('k'), 'coordinator', 'Coord A'));
  perform pg_temp.do_as('m', format('select public.add_member(%L, %L, %L)',
    pg_temp.u('k2'), 'coordinator', 'Coord A Two'));
  perform pg_temp.do_as('k', format('select public.add_member(%L, %L, %L)',
    pg_temp.u('c1'), 'carer', 'Carer One A'));
  perform pg_temp.do_as('k', format('select public.add_member(%L, %L, %L)',
    pg_temp.u('c2'), 'carer', 'Carer Two A'));
end $$;

insert into public.clients
  (id, agency_id, display_name, date_of_birth, address_line1, town, postcode, responsible_member_id)
values
  (pg_temp.u('clA'), pg_temp.u('agencyA'), 'Rules Testclient A', '1940-01-01', '1 Fake Street', 'Faketown', 'ZZ1 1ZZ', pg_temp.mid('k')),
  (pg_temp.u('clX'), pg_temp.u('agencyA'), 'Rules Testclient X', '1941-02-02', '2 Fake Street', 'Faketown', 'ZZ1 1ZZ', pg_temp.mid('k'));

insert into public.visits
  (id, agency_id, client_id, assigned_member_id, planned_start, planned_end, created_by,
   cancelled_at, cancelled_by, cancel_reason)
select pg_temp.u(t.vis), pg_temp.u('agencyA'), pg_temp.u(t.cl), pg_temp.mid(t.who),
       '2027-01-10 09:00+00', '2027-01-10 10:00+00', pg_temp.mid('k'),
       case when t.cancelled then now() end,
       case when t.cancelled then pg_temp.mid('k') end,
       case when t.cancelled then 'client_cancelled' end
  from (values
    ('vIn', 'clA', 'c1', false), ('vOut', 'clA', 'c1', false), ('vNone', 'clA', 'c1', false),
    ('vCx', 'clA', 'c1', true), ('vHeld', 'clA', 'c2', false),
    ('x1', 'clX', 'c1', false), ('x2', 'clX', 'c1', true), ('x3', 'clX', 'c2', false))
    t(vis, cl, who, cancelled);

do $$
declare at_x jsonb := '{"latitude": 12.345678}';
begin
  -- Client A: three filed, two held.
  perform pg_temp.must(pg_temp.sub('c1', 'a-in', 'vIn'), 'ok:stored');
  perform pg_temp.must(pg_temp.sub('c1', 'a-out', 'vOut', 'check_out'), 'ok:stored');
  perform pg_temp.must(pg_temp.sub('c1', 'a-cx', 'vCx'), 'ok:stored');
  perform pg_temp.must(pg_temp.sub('c1', 'a-held', 'vHeld'), 'ok:held/visit_not_assigned');
  perform pg_temp.must(pg_temp.sub('c1', 'a-second', 'vIn'), 'ok:held/already_recorded');
  -- Client X: three filed by the door, one filed from the shelf, one held,
  -- one dismissed with a note.
  perform pg_temp.must(pg_temp.sub('c1', 'x-in', 'x1', 'check_in', at_x), 'ok:stored');
  perform pg_temp.must(pg_temp.sub('c1', 'x-out', 'x1', 'check_out', at_x), 'ok:stored');
  perform pg_temp.must(pg_temp.sub('c1', 'x-cx', 'x2', 'check_in', at_x), 'ok:stored');
  perform pg_temp.must(pg_temp.sub('c1', 'x-second', 'x1', 'check_in', at_x), 'ok:held/already_recorded');
  perform pg_temp.must(pg_temp.sub('c1', 'x-dis', 'x3', 'check_in', at_x), 'ok:held/visit_not_assigned');
  perform pg_temp.must(pg_temp.dis('k', 'x-dis', 'Words about the client'), 'ok:1');
  perform pg_temp.must(pg_temp.sub('c1', 'x-acc', 'x3', 'check_out', at_x), 'ok:held/visit_not_assigned');
  perform pg_temp.must(pg_temp.acc('k', 'x-acc'), 'ok:1');
end $$;

-- Run every pending deferred check once now, so the tests below start clean.
set constraints all immediate;
set constraints all deferred;

-- ===== C01-C10: cancelling =====
select is(pg_temp.cancel('k', 'vIn'), 'error:This visit has already started',
  'C01 a visit with a check-in cannot be cancelled');
select is(pg_temp.cancel('k', 'vOut'), 'error:This visit has already started',
  'C02 nor can a visit with only a check-out');
select is(
  (select count(*)::int from public.visits v
    where v.id in (pg_temp.u('vIn'), pg_temp.u('vOut')) and v.cancelled_at is null),
  2,
  'C03 both visits are unchanged');
select is(
  (select count(*)::int from public.audit_events e
    where e.action = 'visit.cancelled' and e.subject_id in (pg_temp.u('vIn'), pg_temp.u('vOut'))),
  0,
  'C04 and no audit event is written');
select is(pg_temp.cancel('c1', 'vIn'), 'error:You cannot change this visit',
  'C05 a carer gets the same refusal as before');
select is(pg_temp.cancel('k2', 'vIn'), 'error:You cannot change this visit',
  'C06 so does a coordinator of another branch (they do not learn that it started)');
select is(pg_temp.cancel('k', 'vCx'), 'error:This visit is already cancelled',
  'C07 a cancelled visit with an event still says it is cancelled');
select is(pg_temp.cancel('k', 'vNone'), 'ok:1',
  'C08 a visit without events can still be cancelled');
select is(pg_temp.cancel('k', 'vHeld'), 'ok:1',
  'C09 a visit whose only event is on the held shelf can be cancelled');
select is(pg_temp.acc('k', 'a-held'), 'ok:1',
  'C10 and that event can still be accepted afterwards');

-- ===== E01-E12: erasing =====
select is(pg_temp.exec_as('service_role', null,
    format('select private.erase_client(%L, %L)', pg_temp.u('clX'), 'ERASE-TEST-028')),
  'error:Only a discharged client can be erased',
  'E01 a client who is not discharged cannot be erased');
select is((select count(*)::int from public.visit_events e
            where e.id in (pg_temp.u('x-in'), pg_temp.u('x-out'), pg_temp.u('x-cx'), pg_temp.u('x-acc'))),
  4,
  'E02 and keeps all 4 visit events');
select is(pg_temp.traces(), 7,
  'E03 before the erasure the location is in 7 rows (4 events, 3 held records)');

do $$
begin
  perform pg_temp.do_as('k', format('select public.set_client_status(%L, %L)',
    pg_temp.u('clX'), 'discharged'));
end $$;
create temp table kept_events as
  select to_jsonb(e) as row_ from public.visit_events e
    join public.visits v on v.id = e.visit_id where v.client_id = pg_temp.u('clA');

select is(pg_temp.exec_as('service_role', null,
    format('select private.erase_client(%L, %L)', pg_temp.u('clX'), 'ERASE-TEST-028')),
  'ok:1',
  'E04 an operator erases a discharged client who has visit events');
select is((select count(*)::int from public.visit_events e
            where e.id in (pg_temp.u('x-in'), pg_temp.u('x-out'), pg_temp.u('x-cx'), pg_temp.u('x-acc'))),
  0,
  'E05 the client''s 4 visit events are gone');
select is((select count(*)::int from public.visits v
            where v.id in (pg_temp.u('x1'), pg_temp.u('x2'), pg_temp.u('x3'))),
  0,
  'E06 and so are the 3 visits');
select is(
  (select count(*)::int from public.held_records h
    where h.id in (pg_temp.hid('x-second'), pg_temp.hid('x-dis'), pg_temp.hid('x-acc'))
      and h.payload is null and h.client_id is null and h.dismiss_note is null),
  3,
  'E07 the 3 held records stay, without content, client and note');
select is(
  (select string_agg(h.reason_code || '/' || h.status, ', ' order by h.reason_code, h.status)
     from public.held_records h
    where h.id in (pg_temp.hid('x-second'), pg_temp.hid('x-dis'), pg_temp.hid('x-acc'))),
  'already_recorded/held, visit_not_assigned/accepted, visit_not_assigned/dismissed',
  'E08 and keep their codes and decisions');
select is(pg_temp.traces(), 0,
  'E09 the client''s location is left in neither table');
select is(
  (select jsonb_agg(to_jsonb(e) order by e.id) from public.visit_events e),
  (select jsonb_agg(k.row_ order by (k.row_->>'id')::uuid) from kept_events k),
  'E10 the other client''s events are untouched');
select is(
  (select h.payload from public.held_records h
    where h.id = pg_temp.hid('a-second') and h.client_id = pg_temp.u('clA') and h.status = 'held'),
  pg_temp.sent('c1', 'a-second', 'vIn'),
  'E11 and so is their held record');
select throws_ok(format('delete from public.visit_events where id = %L', pg_temp.u('a-in')),
  'Visit events cannot be changed or deleted',
  'E12 after the erasure nothing else can be deleted');

-- ===== L01-L05: a phone that sends late, after the erasure =====
select is(pg_temp.sub('c1', 'x-late', 'x1', 'check_in', '{"latitude": 12.345678}'),
  'ok:held/visit_not_assigned',
  'L01 a new event for an erased visit is held');
select is(pg_temp.sub('c1', 'x-in', 'x1', 'check_in', '{"latitude": 12.345678}'),
  'ok:held/visit_not_assigned',
  'L02 and so is one that was filed, erased, and sent again');
select is(pg_temp.sub('c1', 'x-second', 'x1', 'check_in', '{"latitude": 12.345678}'),
  'ok:already_held/already_recorded',
  'L03 one that was on the shelf is already held');
select is(
  (select count(*)::int from public.held_records h
    where h.id in (pg_temp.hid('x-late'), pg_temp.hid('x-in'))
      and h.client_id is null and h.payload ? 'location_removed'
      and h.payload->>'visit_id' = pg_temp.u('x1')::text
      and h.payload->>'occurred_at' is not null),
  2,
  'L04 the two new held records keep who, when and which visit');
select is(pg_temp.traces(), 0,
  'L05 and the erased client''s location has not come back');

-- ===== G01-G03: rights =====
select ok(has_function_privilege('authenticated', 'public.cancel_visit(uuid, text)', 'execute')
          and not has_function_privilege('anon', 'public.cancel_visit(uuid, text)', 'execute'),
  'G01 cancel_visit is still for signed-in users only');
select ok(has_function_privilege('service_role', 'private.erase_client(uuid, text)', 'execute')
          and not has_function_privilege('authenticated', 'private.erase_client(uuid, text)', 'execute')
          and not has_function_privilege('anon', 'private.erase_client(uuid, text)', 'execute'),
  'G02 erase_client is still for the service role only');
select is(
  (select count(*)::int from pg_proc p
    where p.oid in ('public.cancel_visit(uuid, text)'::regprocedure,
                    'private.erase_client(uuid, text)'::regprocedure)
      and p.prosecdef and 'search_path=""' = any(p.proconfig)),
  2,
  'G03 both are still security definer with an empty search_path');

select * from finish();
rollback;
