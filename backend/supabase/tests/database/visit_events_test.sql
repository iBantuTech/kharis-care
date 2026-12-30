-- Task 16b: the visit_events table (migration 26): protection, links and
-- checks, the append-only guard, who sees what, and no direct writes.
-- Rules: backend/docs/visits.md. Fake data only. Everything rolls back.
begin;
create extension if not exists pgtap with schema extensions;
select plan(57);

-- ===== Temporary helpers (they disappear when the test ends) =====
-- Fake, deterministic ids from a short name.
create function pg_temp.u(n text) returns uuid language sql immutable as $$
  select md5('kharis-vev-' || n)::uuid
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

-- A valid fake event in Agency A: carer c1 checks in to visit vA3 (which has
-- no events), with a location.
create function pg_temp.base() returns jsonb language sql stable as $$
  select jsonb_build_object(
    'id', gen_random_uuid(), 'agency_id', pg_temp.u('agencyA'),
    'visit_id', pg_temp.u('vA3'), 'membership_id', pg_temp.mid('c1'),
    'kind', 'check_in', 'occurred_at', '2027-01-10 09:01:00+00', 'received_at', now(),
    'latitude', 51.5, 'longitude', -0.12, 'accuracy_m', 12.5,
    'location_unavailable', false, 'late_entry', false)
$$;

-- The insert statement for the base event with some fields changed.
create function pg_temp.ins(changes jsonb default '{}') returns text language sql stable as $$
  select format(
    'insert into public.visit_events select * from jsonb_populate_record(null::public.visit_events, %L::jsonb)',
    pg_temp.base() || changes)
$$;

-- A delete of one event while the erase marker names a client. Fails unless
-- exactly one row goes.
create function pg_temp.del_marked(cl text, ev text) returns text language sql stable as $$
  select format(
    'do $x$ declare n bigint; begin '
    'perform set_config(''kharis.erasing_client'', %L, true); '
    'delete from public.visit_events where id = %L; '
    'get diagnostics n = row_count; '
    'if n <> 1 then raise exception ''deleted %% rows'', n; end if; end $x$',
    pg_temp.u(cl), pg_temp.u(ev))
$$;

-- How many events a signed-in user sees through the API.
create function pg_temp.seen(n text) returns text language sql as $$
  select pg_temp.q_as('authenticated', pg_temp.u(n), 'select count(*)::text from public.visit_events')
$$;

-- What a signed-in user gets from read_visit (migration 39, logged) of some
-- visits: the ids of one part ('events' or 'notes'), or the words of the refusal.
create function pg_temp.opened(n text, visits text[], part text) returns text language sql as $$
  select pg_temp.q_as('authenticated', pg_temp.u(n), format(
    'select string_agg(x ->> ''id'', '' '' order by x ->> ''id'') '
    'from unnest(%L::uuid[]) v, jsonb_array_elements(public.read_visit(v) -> %L) x',
    (select array_agg(pg_temp.u(s)) from unnest(visits) s), part))
$$;
-- The answer opened() must give for these rows.
create function pg_temp.these(names text[]) returns text language sql immutable as $$
  select 'ok:' || string_agg(pg_temp.u(s)::text, ' ' order by pg_temp.u(s)::text) from unnest(names) s
$$;

-- ===== Fake data =====
-- Agency A: owner a > manager m > coordinator k > carers c1 and c2.
--   Clients clA and clA2 (responsible k).
--   Visits: vA1 and vA3 (clA, c1), vA2 and vA4 (clA2, c2).
--   Events: eA1 and eA2 (c1 in and out of vA1), eA3 (c2 into vA2, no location).
-- Agency B: owner bo > coordinator bk > carer bc. Client clB, visit vB1, event eB1.
-- ps is platform staff (no membership).
insert into auth.users (id, email)
select pg_temp.u(n), 'vev.' || n || '@test.local'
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
  (pg_temp.u('clA'),  pg_temp.u('agencyA'), 'Event Testclient A',  '1940-01-01', '1 Fake Street', 'Faketown', 'ZZ1 1ZZ', pg_temp.mid('k')),
  (pg_temp.u('clA2'), pg_temp.u('agencyA'), 'Event Testclient A2', '1941-02-02', '2 Fake Street', 'Faketown', 'ZZ1 1ZZ', pg_temp.mid('k')),
  (pg_temp.u('clB'),  pg_temp.u('agencyB'), 'Event Testclient B',  '1942-03-03', '3 Fake Street', 'Faketown', 'ZZ2 2ZZ', pg_temp.mid('bk'));

insert into public.visits
  (id, agency_id, client_id, assigned_member_id, planned_start, planned_end, created_by)
values
  (pg_temp.u('vA1'), pg_temp.u('agencyA'), pg_temp.u('clA'), pg_temp.mid('c1'),
   '2027-01-10 09:00+00', '2027-01-10 10:00+00', pg_temp.mid('k')),
  (pg_temp.u('vA2'), pg_temp.u('agencyA'), pg_temp.u('clA2'), pg_temp.mid('c2'),
   '2027-01-10 11:00+00', '2027-01-10 12:00+00', pg_temp.mid('k')),
  (pg_temp.u('vA3'), pg_temp.u('agencyA'), pg_temp.u('clA'), pg_temp.mid('c1'),
   '2027-01-11 09:00+00', '2027-01-11 10:00+00', pg_temp.mid('k')),
  (pg_temp.u('vA4'), pg_temp.u('agencyA'), pg_temp.u('clA2'), pg_temp.mid('c2'),
   '2027-01-11 11:00+00', '2027-01-11 12:00+00', pg_temp.mid('k')),
  (pg_temp.u('vB1'), pg_temp.u('agencyB'), pg_temp.u('clB'), pg_temp.mid('bc'),
   '2027-01-10 09:00+00', '2027-01-10 10:00+00', pg_temp.mid('bk'));

insert into public.visit_events
  (id, agency_id, visit_id, membership_id, kind, occurred_at, latitude, longitude, accuracy_m, location_unavailable)
values
  (pg_temp.u('eA1'), pg_temp.u('agencyA'), pg_temp.u('vA1'), pg_temp.mid('c1'), 'check_in',
   '2027-01-10 09:02+00', 51.5, -0.12, 10, false),
  (pg_temp.u('eA2'), pg_temp.u('agencyA'), pg_temp.u('vA1'), pg_temp.mid('c1'), 'check_out',
   '2027-01-10 09:58+00', 51.5, -0.12, 15, false),
  (pg_temp.u('eA3'), pg_temp.u('agencyA'), pg_temp.u('vA2'), pg_temp.mid('c2'), 'check_in',
   '2027-01-10 11:01+00', null, null, null, true),
  (pg_temp.u('eB1'), pg_temp.u('agencyB'), pg_temp.u('vB1'), pg_temp.mid('bc'), 'check_in',
   '2027-01-10 09:03+00', 52.4, -1.9, 20, false);

-- Run every pending deferred check once now, so the tests below start clean.
set constraints all immediate;
set constraints all deferred;

-- ===== P01-P07: protection =====
select ok((select c.relrowsecurity from pg_class c where c.oid = 'public.visit_events'::regclass),
  'P01 row-level security is on for visit_events');
select is(
  (select string_agg(a.attname::text, ', ' order by a.attname::text collate "C")
     from pg_attribute a
    where a.attrelid = 'public.visit_events'::regclass and a.attnum > 0 and not a.attisdropped
      and has_column_privilege('authenticated', 'public.visit_events'::regclass, a.attnum, 'select')),
  'accuracy_m, agency_id, id, kind, late_entry, latitude, location_unavailable, longitude, '
  'membership_id, occurred_at, received_at, visit_id',
  'P02 signed-in users may select exactly the 12 event columns');
select ok(not has_table_privilege('authenticated', 'public.visit_events', 'insert,update,delete,truncate')
          and not has_any_column_privilege('authenticated', 'public.visit_events', 'insert,update'),
  'P03 signed-in users may not insert, update, delete or truncate events');
select ok(not has_table_privilege('anon', 'public.visit_events',
                                  'select,insert,update,delete,truncate,references,trigger')
          and not has_any_column_privilege('anon', 'public.visit_events', 'select,insert,update,references'),
  'P04 anon holds no privilege on visit_events');
select ok(has_table_privilege('service_role', 'public.visit_events', 'select'),
  'P05 the service role may read events');
select ok(not has_table_privilege('service_role', 'public.visit_events', 'insert,update,delete,truncate')
          and not has_any_column_privilege('service_role', 'public.visit_events', 'insert,update'),
  'P06 the service role may not insert, update, delete or truncate events');
select ok(not has_function_privilege('authenticated', 'private.visit_events_guard()', 'execute')
          and not has_function_privilege('anon', 'private.visit_events_guard()', 'execute'),
  'P07 the guard function cannot be called from the API');

-- ===== K01-K18: links and checks (as postgres, so the table itself refuses) =====
select is(pg_temp.try(pg_temp.ins()), 'ok',
  'K01 a normal check-in is accepted');
select matches(pg_temp.try(pg_temp.ins(jsonb_build_object('visit_id', pg_temp.u('vB1')))),
  'visit_events_visit_same_agency_fkey',
  'K02 an event cannot point at another agency''s visit');
select matches(pg_temp.try(pg_temp.ins(jsonb_build_object('membership_id', pg_temp.mid('bc')))),
  'visit_events_author_same_agency_fkey',
  'K03 an event cannot be written by a member of another agency');
select matches(pg_temp.try(pg_temp.ins('{"kind": "lunch"}')),
  'visit_events_kind_check',
  'K04 an unknown kind is refused');
select matches(pg_temp.try(pg_temp.ins('{"occurred_at": "infinity"}')),
  'visit_events_occurred_at_check',
  'K05 an endless time is refused');
select matches(pg_temp.try(pg_temp.ins('{"longitude": null}')),
  'visit_events_location_check',
  'K06 half a location is refused');
select matches(pg_temp.try(pg_temp.ins('{"latitude": null, "longitude": null, "accuracy_m": null}')),
  'visit_events_location_check',
  'K07 no location without saying "unavailable" is refused');
select matches(pg_temp.try(pg_temp.ins('{"location_unavailable": true}')),
  'visit_events_location_check',
  'K08 "unavailable" together with a location is refused');
select matches(pg_temp.try(pg_temp.ins(
    '{"latitude": null, "longitude": null, "location_unavailable": true}')),
  'visit_events_location_check',
  'K09 an accuracy without a location is refused');
select matches(pg_temp.try(pg_temp.ins('{"latitude": 90.5}')),
  'visit_events_latitude_check',
  'K10 a latitude above 90 is refused');
select matches(pg_temp.try(pg_temp.ins('{"longitude": -180.5}')),
  'visit_events_longitude_check',
  'K11 a longitude below -180 is refused');
select matches(pg_temp.try(pg_temp.ins('{"accuracy_m": -1}')),
  'visit_events_accuracy_check',
  'K12 a negative accuracy is refused');
select matches(pg_temp.try(pg_temp.ins('{"accuracy_m": "NaN"}')),
  'visit_events_accuracy_check',
  'K13 an accuracy that is not a number is refused');
select is(pg_temp.try(pg_temp.ins(
    '{"latitude": null, "longitude": null, "accuracy_m": null, "location_unavailable": true}')),
  'ok',
  'K14 a check-in with the location unavailable is accepted');
select is(pg_temp.try(pg_temp.ins('{"accuracy_m": null}')), 'ok',
  'K15 a location without an accuracy is accepted');
select matches(pg_temp.try(pg_temp.ins(jsonb_build_object('visit_id', pg_temp.u('vA1')))),
  'visit_events_visit_kind_key',
  'K16 a second check-in for the same visit is refused');
select is(pg_temp.try(pg_temp.ins('{"kind": "check_out"}')), 'ok',
  'K17 a check-out without a check-in is accepted');
select matches(pg_temp.try(pg_temp.ins(jsonb_build_object('id', pg_temp.u('eA1')))),
  'visit_events_pkey',
  'K18 a repeated event id is refused');

-- ===== G01-G08: the guard (as postgres, so it holds on every path) =====
select is(pg_temp.try(format(
    'update public.visit_events set occurred_at = now() where id = %L', pg_temp.u('eA1'))),
  'error:Visit events cannot be changed or deleted',
  'G01 an event cannot be changed');
select is(pg_temp.try(format('delete from public.visit_events where id = %L', pg_temp.u('eA1'))),
  'error:Visit events cannot be changed or deleted',
  'G02 an event cannot be deleted');
select is(pg_temp.try('truncate public.visit_events cascade'),
  'error:Visit events cannot be changed or deleted',
  'G03 the table cannot be truncated');
select is(pg_temp.try(pg_temp.del_marked('clA', 'eA1')), 'ok',
  'G04 with the erase marker, an event of that client can be deleted');
select is(pg_temp.try(pg_temp.del_marked('clA2', 'eA1')),
  'error:Visit events cannot be changed or deleted',
  'G05 the erase marker does not open another client''s events');
select is(pg_temp.try(format(
    'select set_config(''kharis.erasing_client'', %L, true); '
    'update public.visit_events set occurred_at = now() where id = %L',
    pg_temp.u('clA'), pg_temp.u('eA1'))),
  'error:Visit events cannot be changed or deleted',
  'G06 the erase marker never allows a change');
select is(pg_temp.exec_as('service_role', null, pg_temp.del_marked('clA', 'eA1')),
  'error:permission denied for table visit_events',
  'G07 the service role cannot delete an event, even with the marker');
select is(pg_temp.exec_as('authenticated', pg_temp.u('a'), pg_temp.del_marked('clA', 'eA1')),
  'error:permission denied for table visit_events',
  'G08 the owner cannot delete an event, even with the marker');

-- ===== R01-R19: who sees what =====
-- Directly from the table everybody reads only their own (since migration 41).
-- Managers get the rest from read_visit, which is logged.
select is(pg_temp.seen('a'), 'ok:0', 'R01 the owner, with no event of their own, reads none directly');
select is(pg_temp.opened('a', array['vA1', 'vA2'], 'events'), pg_temp.these(array['eA1', 'eA2', 'eA3']),
  'R15 the owner gets all 3 of the agency''s events from read_visit');
select is(pg_temp.seen('m'), 'ok:0', 'R02 the manager, with no event of their own, reads none directly');
select is(pg_temp.opened('m', array['vA1', 'vA2'], 'events'), pg_temp.these(array['eA1', 'eA2', 'eA3']),
  'R16 the manager gets all 3 of the agency''s events from read_visit');
select is(pg_temp.seen('k'), 'ok:0', 'R03 the coordinator, with no event of their own, reads none directly');
select is(pg_temp.opened('k', array['vA1', 'vA2'], 'events'), pg_temp.these(array['eA1', 'eA2', 'eA3']),
  'R17 the coordinator gets all 3 of the agency''s events from read_visit');
select is(pg_temp.seen('c1'), 'ok:2', 'R04 Carer 1 sees exactly their own 2 events');
select is(pg_temp.seen('c2'), 'ok:1', 'R05 Carer 2 sees exactly their own 1 event');
select is(pg_temp.q_as('authenticated', pg_temp.u('c2'),
    format('select count(*)::text from public.visit_events where membership_id = %L', pg_temp.mid('c1'))),
  'ok:0',
  'R06 Carer 2 sees none of Carer 1''s events');
select is(pg_temp.seen('bc'), 'ok:1', 'R07 Agency B''s carer sees only their own event');
select is(pg_temp.q_as('authenticated', pg_temp.u('bc'),
    format('select count(*)::text from public.visit_events where agency_id = %L', pg_temp.u('agencyA'))),
  'ok:0',
  'R08 Agency B''s carer sees none of Agency A''s events');
select is(pg_temp.seen('bk'), 'ok:0', 'R09 Agency B''s coordinator, with no event of their own, reads none directly');
select is(pg_temp.opened('bk', array['vB1'], 'events') || ' / ' || pg_temp.opened('bk', array['vA1'], 'events'),
  pg_temp.these(array['eB1']) || ' / error:You cannot see this visit',
  'R18 Agency B''s coordinator gets only Agency B''s event from read_visit');
select is(pg_temp.seen('ps'), 'ok:0', 'R10 platform staff see no events through the API');
select matches(pg_temp.q_as('anon', null, 'select count(*)::text from public.visit_events'),
  '^error:permission denied',
  'R11 anon cannot read events');

do $$
begin
  perform pg_temp.do_as('m', format('select public.deactivate_member(%L)', pg_temp.mid('c1')));
end $$;

select is(pg_temp.seen('c1'), 'ok:0', 'R12 the deactivated Carer 1 sees no events');
select is(pg_temp.q_as('authenticated', pg_temp.u('k'),
    format('select count(*)::text from public.visit_events where membership_id = %L', pg_temp.mid('c1'))),
  'ok:0',
  'R13 the coordinator reads none of the deactivated Carer 1''s events directly');
select is(pg_temp.opened('k', array['vA1'], 'events'), pg_temp.these(array['eA1', 'eA2']),
  'R19 the coordinator still gets the deactivated Carer 1''s 2 events from read_visit');

do $$
begin
  perform pg_temp.do_as('m', format('select public.reactivate_member(%L)', pg_temp.mid('c1')));
end $$;

select is(pg_temp.seen('c1'), 'ok:2', 'R14 after reactivation Carer 1 sees their 2 events again');

-- ===== W01-W05: no direct writes through the API =====
select is(pg_temp.exec_as('authenticated', pg_temp.u('c1'), pg_temp.ins()),
  'error:permission denied for table visit_events',
  'W01 a carer cannot insert an event directly');
select is(pg_temp.exec_as('authenticated', pg_temp.u('c1'), format(
    'update public.visit_events set kind = ''check_out'' where id = %L', pg_temp.u('eA1'))),
  'error:permission denied for table visit_events',
  'W02 a carer cannot change their own event');
select is(pg_temp.exec_as('authenticated', pg_temp.u('c1'), format(
    'delete from public.visit_events where id = %L', pg_temp.u('eA1'))),
  'error:permission denied for table visit_events',
  'W03 a carer cannot delete their own event');
select is(pg_temp.exec_as('authenticated', pg_temp.u('k'), pg_temp.ins()),
  'error:permission denied for table visit_events',
  'W04 a coordinator cannot insert an event directly');
select is(pg_temp.exec_as('service_role', null, pg_temp.ins()),
  'error:permission denied for table visit_events',
  'W05 the service role cannot insert an event');

select * from finish();
rollback;
