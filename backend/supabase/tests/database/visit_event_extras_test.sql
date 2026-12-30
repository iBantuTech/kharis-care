-- Task 18b: the event door with three optional facts (migration 37): old
-- 10-value calls work exactly as before, new calls store the extras, the
-- extras are cleaned and never hold an event, they travel with a held event
-- and are filed on accept, who reads them, and they are never published.
-- Rules: backend/docs/visit-notes.md and visits.md. Fake data only.
-- Everything rolls back.
begin;
create extension if not exists pgtap with schema extensions;
select plan(30);

-- ===== Temporary helpers (they disappear when the test ends) =====
-- Fake, deterministic ids from a short name.
create function pg_temp.u(n text) returns uuid language sql immutable as $$
  select md5('kharis-vex-' || n)::uuid
$$;

-- Membership id of a fake user.
create function pg_temp.mid(n text) returns uuid language sql stable as $$
  select m.id from public.memberships m where m.user_id = pg_temp.u(n)
$$;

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

-- Send an event as a signed-in user with the 10 values an older build sends,
-- then whatever "tail" adds (positional or named extras, as SQL text).
-- loc: 'yes' a location, 'no' location unavailable, 'bad' no answer at all.
-- Returns 'ok:<outcome>[/<reason>]' or 'error:<message>'.
create function pg_temp.sub(actor text, ev text, vis text, kind text, loc text, tail text default '')
returns text language sql as $$
  select pg_temp.q_as('authenticated', pg_temp.u(actor), format(
    'select concat_ws(''/'', x->>''outcome'', x->>''reason_code'') '
    'from public.submit_visit_event(%L, %L, %L, %L, %L, %L, %s%s) x',
    pg_temp.u(ev), m.agency_id, m.id, pg_temp.u(vis), kind, '2027-01-10 09:02:00+00',
    case loc when 'yes' then '51.5, -0.12, 10, false'
             when 'no'  then 'null, null, null, true'
             else 'null, null, null, null' end,
    tail))
    from public.memberships m where m.user_id = pg_temp.u(actor)
$$;

-- The stored extras of an event: 'device/reason/mock' ('-' for empty), or 'none'.
create function pg_temp.extras(ev text) returns text language sql volatile as $$
  select coalesce(
    (select concat_ws('/',
              coalesce((select d from unnest(array['dev-1', 'dev-2']) d where pg_temp.u(d) = x.device_id), '-'),
              coalesce(x.location_reason, '-'), coalesce(x.is_mock::text, '-'))
       from public.visit_event_extras x where x.event_id = pg_temp.u(ev)),
    'none')
$$;

-- The held content of an event.
create function pg_temp.held(ev text) returns jsonb language sql volatile as $$
  select h.payload from public.held_records h
   where h.target_table = 'visit_events' and h.record_id = pg_temp.u(ev)
$$;
create function pg_temp.hid(ev text) returns uuid language sql volatile as $$
  select h.id from public.held_records h
   where h.target_table = 'visit_events' and h.record_id = pg_temp.u(ev)
$$;
create function pg_temp.acc(who text, ev text) returns text language sql as $$
  select pg_temp.q_as('authenticated', pg_temp.u(who),
    format('select ''done'' from public.accept_held_record(%L)', pg_temp.hid(ev)))
$$;

-- The extras a signed-in user gets from read_visit (migration 39, logged) of some
-- visits: 'event/device/reason/mock' for each event that has any.
create function pg_temp.opened_extras(n text, visits uuid[]) returns text language sql as $$
  select pg_temp.q_as('authenticated', pg_temp.u(n), format(
    'select string_agg(concat_ws(''/'', x ->> ''id'', coalesce(x ->> ''device_id'', ''-''), '
    'coalesce(x ->> ''location_reason'', ''-''), coalesce(x ->> ''is_mock'', ''-'')), '' '' order by x ->> ''id'') '
    'from unnest(%L::uuid[]) v, jsonb_array_elements(public.read_visit(v) -> ''events'') x '
    'where coalesce(x ->> ''device_id'', x ->> ''location_reason'', x ->> ''is_mock'') is not null', visits))
$$;
-- The same from the table itself, for a whole agency.
create function pg_temp.all_extras(agency text) returns text language sql stable as $$
  select 'ok:' || string_agg(concat_ws('/', x.event_id, coalesce(x.device_id::text, '-'), coalesce(x.location_reason, '-'),
                                       coalesce(x.is_mock::text, '-')), ' ' order by x.event_id::text)
    from public.visit_event_extras x where x.agency_id = pg_temp.u(agency)
$$;

-- ===== Fake data =====
-- Agency A: owner a > manager m > coordinator k > carers c1 and c2.
--   Client clA (responsible k). Visits v1 to v5 for c1, w1 and w2 for c2.
insert into auth.users (id, email)
select pg_temp.u(n), 'vex.' || n || '@test.local'
  from unnest(array['a', 'm', 'k', 'c1', 'c2']) n;

insert into public.agencies (id, name, country_code, time_zone) values
  (pg_temp.u('agencyA'), 'Agency A', 'GB', 'Europe/London');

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
end $$;

insert into public.clients
  (id, agency_id, display_name, date_of_birth, address_line1, town, postcode, responsible_member_id)
values
  (pg_temp.u('clA'), pg_temp.u('agencyA'), 'Extras Testclient A', '1940-01-01', '1 Fake Street',
   'Faketown', 'ZZ1 1ZZ', pg_temp.mid('k'));

insert into public.visits
  (id, agency_id, client_id, assigned_member_id, planned_start, planned_end, created_by)
select pg_temp.u(x.vis), pg_temp.u('agencyA'), pg_temp.u('clA'), pg_temp.mid(x.who),
       '2027-01-10 09:00+00', '2027-01-10 10:00+00', pg_temp.mid('k')
  from (values ('v1', 'c1'), ('v2', 'c1'), ('v3', 'c1'), ('v4', 'c1'), ('v5', 'c1'),
               ('w1', 'c2'), ('w2', 'c2')) x(vis, who);

-- Run every pending deferred check once now, so the tests below start clean.
set constraints all immediate;
set constraints all deferred;

-- ===== P01-P03: the door =====
select is((select count(*)::int from pg_proc p
            where p.pronamespace = 'public'::regnamespace and p.proname = 'submit_visit_event'),
  1,
  'P01 there is exactly one submit_visit_event, so older calls are never ambiguous');
select is((select p.pronargs || '/' || p.pronargdefaults from pg_proc p
            where p.pronamespace = 'public'::regnamespace and p.proname = 'submit_visit_event'),
  '13/3',
  'P02 it takes 13 values, and the last 3 may be left out');
select ok(has_function_privilege('authenticated',
            'public.submit_visit_event(uuid,uuid,uuid,uuid,text,timestamptz,numeric,numeric,numeric,boolean,uuid,text,boolean)', 'execute')
          and not has_function_privilege('anon',
            'public.submit_visit_event(uuid,uuid,uuid,uuid,text,timestamptz,numeric,numeric,numeric,boolean,uuid,text,boolean)', 'execute'),
  'P03 signed-in users may call it, anon may not');

-- ===== O01-O04: older phone builds (10 values) =====
select is(pg_temp.sub('c1', 'o1', 'v1', 'check_in', 'yes'), 'ok:stored',
  'O01 a 10-value check-in with a location is stored');
select is(
  (select count(*)::int from public.visit_events e
    where e.id = pg_temp.u('o1') and e.latitude = 51.5 and not e.location_unavailable and not e.late_entry)
    || ' ' || pg_temp.extras('o1'),
  '1 none',
  'O02 exactly as before, with no extras row');
select is(pg_temp.sub('c1', 'o3', 'v1', 'check_out', 'no') || ' ' || pg_temp.extras('o3'),
  'ok:stored none',
  'O03 a 10-value check-out without a location is stored, with no extras row');
select is(
  pg_temp.sub('c1', 'o4', 'w1', 'check_out', 'yes') || ' ' ||
  (pg_temp.held('o4') ?| array['device_id', 'location_reason', 'is_mock'])::text,
  'ok:held/visit_not_assigned false',
  'O04 a held 10-value event has exactly the old content, with no extras keys');

-- ===== N01-N04: newer builds =====
select is(pg_temp.sub('c1', 'n1', 'v2', 'check_in', 'no',
    format(', %L, %L, %L', pg_temp.u('dev-1'), 'timed_out', false)),
  'ok:stored',
  'N01 a 13-value check-in is stored');
select is(pg_temp.extras('n1'), 'dev-1/timed_out/false',
  'N02 with one extras row, exactly as sent');
select is(pg_temp.sub('c1', 'n3', 'v2', 'check_out', 'yes', ', p_is_mock => true'),
  'ok:stored',
  'N03 a call that names only one of the new values is stored');
select is(pg_temp.extras('n3'), '-/-/true',
  'N04 with only that value in its extras row');

-- ===== K01-K05: the extras are cleaned, never a reason to hold =====
select is(pg_temp.sub('c1', 'k1', 'v3', 'check_in', 'no', ', p_location_reason => ''gps_broke''')
          || ' ' || pg_temp.extras('k1'),
  'ok:stored -/other/-',
  'K01 an unknown reason is stored as other');
select is(pg_temp.sub('c1', 'k2', 'v3', 'check_out', 'yes', ', p_location_reason => ''timed_out''')
          || ' ' || pg_temp.extras('k2'),
  'ok:stored none',
  'K02 a reason sent with a location is dropped; with nothing else, no extras row');
select is(pg_temp.sub('c1', 'k3', 'v4', 'check_in', 'yes',
            format(', p_device_id => %L, p_location_reason => %L', pg_temp.u('dev-1'), 'timed_out'))
          || ' ' || pg_temp.extras('k3'),
  'ok:stored dev-1/-/-',
  'K03 a reason sent with a location is dropped; the device id stays');
select is(pg_temp.sub('c1', 'k4', 'v4', 'check_out', 'no', ', p_location_reason => ''permission_denied''')
          || ' ' || pg_temp.extras('k4'),
  'ok:stored -/permission_denied/-',
  'K04 "permission refused" is stored for an event without a location');
select is(
  pg_temp.sub('c1', 'k5', 'v5', 'check_in', 'bad', ', p_location_reason => ''timed_out''') || ' ' ||
  (pg_temp.held('k5') ? 'location_reason')::text,
  'ok:held/invalid_record false',
  'K05 an event that does not say whether it has a location is held for that, and the reason is dropped');

-- ===== D01-D02: duplicates =====
select is(pg_temp.sub('c1', 'n1', 'v2', 'check_in', 'no',
    format(', %L, %L, %L', pg_temp.u('dev-2'), 'other', true)),
  'ok:duplicate',
  'D01 the same event sent again with other extras is a duplicate');
select is(pg_temp.extras('n1'), 'dev-1/timed_out/false',
  'D02 and its extras do not change');

-- ===== H01-H02: held events carry their cleaned extras =====
select is(
  pg_temp.sub('c1', 'h1', 'w1', 'check_in', 'no',
    format(', %L, %L, %L', pg_temp.u('dev-1'), 'gps_broke', false)) || ' ' ||
  (pg_temp.held('h1') - 'id' - 'agency_id' - 'membership_id' - 'visit_id' - 'kind' - 'occurred_at'
     - 'latitude' - 'longitude' - 'accuracy_m' - 'location_unavailable')::text,
  'ok:held/visit_not_assigned ' ||
  jsonb_build_object('device_id', pg_temp.u('dev-1'), 'location_reason', 'other', 'is_mock', false)::text,
  'H01 a held event (a colleague''s visit) keeps its extras, cleaned');
select is(
  pg_temp.sub('c1', 'h2', 'no-such-visit', 'check_in', 'yes',
    format(', p_device_id => %L, p_is_mock => true', pg_temp.u('dev-1'))) || ' ' ||
  ((pg_temp.held('h2')->>'device_id')::uuid = pg_temp.u('dev-1')
    and pg_temp.held('h2')->>'is_mock' = 'true'
    and pg_temp.held('h2') ? 'location_removed'
    and not pg_temp.held('h2') ? 'latitude')::text,
  'ok:held/visit_not_assigned true',
  'H02 an unknown visit: the location is still left out, the extras (an id and a yes/no) stay');

-- ===== A01-A03: accept =====
select is(pg_temp.acc('k', 'h1'), 'ok:done',
  'A01 the coordinator accepts the held event with extras');
select is(
  pg_temp.extras('h1') || ' ' ||
  (select e.late_entry::text from public.visit_events e where e.id = pg_temp.u('h1')),
  'dev-1/other/false true',
  'A02 it is filed as a late entry, with its extras');
select is(pg_temp.acc('k', 'o4') || ' ' || pg_temp.extras('o4'),
  'ok:done none',
  'A03 an older held event without extras is filed with no extras row');

-- ===== R01-R04: who reads extras through the API =====
do $$
begin
  if pg_temp.sub('c2', 'r1', 'w2', 'check_in', 'no', ', p_is_mock => false') <> 'ok:stored' then
    raise exception 'fixture: c2''s event was not stored';
  end if;
end $$;

select is(
  pg_temp.q_as('authenticated', pg_temp.u('c1'), 'select count(*)::text from public.visit_event_extras'),
  'ok:' || (select count(*) from public.visit_event_extras x
              join public.visit_events e on e.id = x.event_id
             where e.membership_id = pg_temp.mid('c1')),
  'R01 Carer 1 reads exactly the extras of their own events');
select is(
  pg_temp.q_as('authenticated', pg_temp.u('k'), 'select count(*)::text from public.visit_event_extras'),
  'ok:0',
  'R02 the coordinator, with no event of their own, reads no extras directly (since migration 41)');
select is(
  pg_temp.opened_extras('k', (select array_agg(v.id) from public.visits v where v.agency_id = pg_temp.u('agencyA'))),
  pg_temp.all_extras('agencyA'),
  'R04 the coordinator gets all of the agency''s extras from read_visit, which is logged');
select is(
  pg_temp.q_as('authenticated', pg_temp.u('c2'), format(
    'select count(*)::text from public.visit_event_extras where event_id <> %L', pg_temp.u('r1'))),
  'ok:0',
  'R03 Carer 2 reads only the extras of their own event, none of Carer 1''s');

-- ===== U01-U03: never published, never audited =====
select is((select count(*)::int from pg_publication_tables t
            where t.schemaname = 'public' and t.tablename = 'visit_event_extras'),
  0,
  'U01 visit_event_extras is in no publication');
select is(
  (select array_to_string(t.attnames, ', ')
     from pg_publication_tables t
    where t.pubname = 'powersync' and t.schemaname = 'public' and t.tablename = 'visit_events'),
  'id, agency_id, visit_id, membership_id, kind, occurred_at, received_at, latitude, '
  'longitude, accuracy_m, location_unavailable, late_entry',
  'U02 visit_events still publishes exactly its 12 columns');
select is(
  (select count(*)::int from public.audit_events e
    where e.details::text like '%' || pg_temp.u('n1') || '%'
       or e.details::text like '%' || pg_temp.u('dev-1') || '%'
       or e.details::text like '%location_reason%'),
  0,
  'U03 storing an event with extras writes no audit event, and no audit event holds an extra');

select * from finish();
rollback;
