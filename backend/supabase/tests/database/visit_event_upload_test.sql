-- Task 16b: the upload door for visit events and the held shelf (migration 27):
-- what is stored, what is held and why, what is refused, accept and dismiss,
-- who may decide, and who sees the result.
-- Rules: backend/docs/visits.md and backend/docs/held-records.md.
-- Fake data only. Everything rolls back.
begin;
create extension if not exists pgtap with schema extensions;
select plan(108);

-- ===== Temporary helpers (they disappear when the test ends) =====
-- Fake, deterministic ids from a short name.
create function pg_temp.u(n text) returns uuid language sql immutable as $$
  select md5('kharis-vup-' || n)::uuid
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

-- The two decisions, as a signed-in user (or another role).
create function pg_temp.acc(who text, ev text, r text default 'authenticated')
returns text language sql as $$
  select pg_temp.exec_as(r, pg_temp.u(who), format('select public.accept_held_record(%L)', pg_temp.hid(ev)))
$$;
create function pg_temp.dis(who text, ev text, r text default 'authenticated')
returns text language sql as $$
  select pg_temp.exec_as(r, pg_temp.u(who),
    format('select public.dismiss_held_record(%L, %L)', pg_temp.hid(ev), 'entered_elsewhere'))
$$;
-- Tries both: '<accept result> | <dismiss result>'.
create function pg_temp.both(who text, ev text, r text default 'authenticated')
returns text language sql as $$
  select pg_temp.acc(who, ev, r) || ' | ' || pg_temp.dis(who, ev, r)
$$;

-- How many events with this id were filed, and how many are on the shelf.
create function pg_temp.filed(ev text) returns int language sql stable as $$
  select count(*)::int from public.visit_events e where e.id = pg_temp.u(ev)
$$;
create function pg_temp.shelved(ev text) returns int language sql stable as $$
  select count(*)::int from public.held_records h
   where h.target_table = 'visit_events' and h.record_id = pg_temp.u(ev)
$$;

-- Put a check-in on the shelf by hand, received a day ago (operator path).
create function pg_temp.shelve(actor text, ev text, vis text, cl text, ch jsonb default '{}')
returns void language sql as $$
  insert into public.held_records
    (agency_id, membership_id, target_table, record_id, payload, client_id, reason_code, received_at)
  values
    (pg_temp.u('agencyA'), pg_temp.mid(actor), 'visit_events', pg_temp.u(ev),
     pg_temp.sent(actor, ev, vis, 'check_in', ch), pg_temp.u(cl), 'author_not_active',
     now() - interval '1 day')
$$;

-- ===== Fake data =====
-- Agency A: owner a > manager m > coordinators k, k2 and kx.
--   k manages carers c1, c2 and cd; k2 manages carer c3.
--   kx (coordinator) and cd (carer) are deactivated by the manager.
--   Clients clA and clA2 (responsible k) and clA3 (responsible k2).
--   Visits to clA: c1v1 to c1v6 and c1vx (cancelled) for c1; c3v1 for c3;
--   cdv1, cdv2, cdv3 and cdvx (cancelled) for cd; kv1 for coordinator k.
--   Visits to clA2: c2v1 and c2v2 for c2.
--   Visits to clA3: c3w1 and c3w2 for c3; c1w1 for c1.
-- Agency B: owner bo > coordinator bk > carer bc. Client clB, visit bv1 (bc).
-- Agency C: owner co > carer cc. Client clC, visit cv1 (cc). Then contained.
-- ps is platform staff (no membership).
insert into auth.users (id, email)
select pg_temp.u(n), 'vup.' || n || '@test.local'
  from unnest(array['a', 'm', 'k', 'k2', 'kx', 'c1', 'c2', 'c3', 'cd',
                    'bo', 'bk', 'bc', 'co', 'cc', 'ps']) n;

insert into public.agencies (id, name, country_code, time_zone) values
  (pg_temp.u('agencyA'), 'Agency A', 'GB', 'Europe/London'),
  (pg_temp.u('agencyB'), 'Agency B', 'GB', 'Europe/London'),
  (pg_temp.u('agencyC'), 'Agency C', 'GB', 'Europe/London');

insert into private.platform_staff (user_id) values (pg_temp.u('ps'));

do $$
declare r record;
begin
  perform private.create_owner(pg_temp.u('agencyA'), pg_temp.u('a'), 'Owner A');
  perform private.create_owner(pg_temp.u('agencyB'), pg_temp.u('bo'), 'Owner B');
  perform private.create_owner(pg_temp.u('agencyC'), pg_temp.u('co'), 'Owner C');
  for r in
    select * from (values
      (1,  'a',  'm',  'registered_manager', 'Manager A'),
      (2,  'm',  'k',  'coordinator',        'Coord A'),
      (3,  'm',  'k2', 'coordinator',        'Coord A Two'),
      (4,  'm',  'kx', 'coordinator',        'Coord A Gone'),
      (5,  'k',  'c1', 'carer',              'Carer One A'),
      (6,  'k',  'c2', 'carer',              'Carer Two A'),
      (7,  'k2', 'c3', 'carer',              'Carer Three A'),
      (8,  'k',  'cd', 'carer',              'Carer Gone A'),
      (9,  'bo', 'bk', 'coordinator',        'Coord B'),
      (10, 'bk', 'bc', 'carer',              'Carer B'),
      (11, 'co', 'cc', 'carer',              'Carer C')) t(n, actor, who, app_role, full_name)
     order by t.n
  loop
    perform pg_temp.do_as(r.actor, format('select public.add_member(%L, %L, %L)',
      pg_temp.u(r.who), r.app_role, r.full_name));
  end loop;
end $$;

insert into public.clients
  (id, agency_id, display_name, date_of_birth, address_line1, town, postcode, responsible_member_id)
values
  (pg_temp.u('clA'),  pg_temp.u('agencyA'), 'Upload Testclient A',  '1940-01-01', '1 Fake Street', 'Faketown', 'ZZ1 1ZZ', pg_temp.mid('k')),
  (pg_temp.u('clA2'), pg_temp.u('agencyA'), 'Upload Testclient A2', '1941-02-02', '2 Fake Street', 'Faketown', 'ZZ1 1ZZ', pg_temp.mid('k')),
  (pg_temp.u('clA3'), pg_temp.u('agencyA'), 'Upload Testclient A3', '1944-05-05', '5 Fake Street', 'Faketown', 'ZZ1 1ZZ', pg_temp.mid('k2')),
  (pg_temp.u('clB'),  pg_temp.u('agencyB'), 'Upload Testclient B',  '1942-03-03', '3 Fake Street', 'Faketown', 'ZZ2 2ZZ', pg_temp.mid('bk')),
  (pg_temp.u('clC'),  pg_temp.u('agencyC'), 'Upload Testclient C',  '1943-04-04', '4 Fake Street', 'Faketown', 'ZZ3 3ZZ', pg_temp.mid('co'));

insert into public.visits
  (id, agency_id, client_id, assigned_member_id, planned_start, planned_end, created_by,
   cancelled_at, cancelled_by, cancel_reason)
select pg_temp.u(t.vis), c.agency_id, c.id, pg_temp.mid(t.who),
       '2027-01-10 09:00+00', '2027-01-10 10:00+00', c.responsible_member_id,
       case when t.cancelled then now() end,
       case when t.cancelled then c.responsible_member_id end,
       case when t.cancelled then 'client_cancelled' end
  from (values
    ('c1v1', 'clA', 'c1', false), ('c1v2', 'clA', 'c1', false), ('c1v3', 'clA', 'c1', false),
    ('c1v4', 'clA', 'c1', false), ('c1v5', 'clA', 'c1', false), ('c1v6', 'clA', 'c1', false),
    ('c1vx', 'clA', 'c1', true),
    ('c2v1', 'clA2', 'c2', false), ('c2v2', 'clA2', 'c2', false),
    ('c3v1', 'clA', 'c3', false),
    ('c3w1', 'clA3', 'c3', false), ('c3w2', 'clA3', 'c3', false), ('c1w1', 'clA3', 'c1', false),
    ('cdv1', 'clA', 'cd', false), ('cdv2', 'clA', 'cd', false), ('cdv3', 'clA', 'cd', false),
    ('cdvx', 'clA', 'cd', true),
    ('kv1', 'clA', 'k', false),
    ('bv1', 'clB', 'bc', false),
    ('cv1', 'clC', 'cc', false)) t(vis, cl, who, cancelled)
  join public.clients c on c.id = pg_temp.u(t.cl);

-- Run the checks on the new clients now, while everyone is still active: in
-- real life they were saved long before an agency is contained.
set constraints all immediate;
set constraints all deferred;

do $$
begin
  perform pg_temp.do_as('m', format('select public.deactivate_member(%L)', pg_temp.mid('kx')));
  perform pg_temp.do_as('m', format('select public.deactivate_member(%L)', pg_temp.mid('cd')));
  perform private.contain_agency(pg_temp.u('agencyC'));
end $$;

-- Run every pending deferred check once now, so the tests below start clean.
set constraints all immediate;
set constraints all deferred;

-- ===== P01-P04: protection =====
select ok(has_function_privilege('authenticated',
            'public.submit_visit_event(uuid,uuid,uuid,uuid,text,timestamptz,numeric,numeric,numeric,boolean,uuid,text,boolean)', 'execute')
          and not has_function_privilege('anon',
            'public.submit_visit_event(uuid,uuid,uuid,uuid,text,timestamptz,numeric,numeric,numeric,boolean,uuid,text,boolean)', 'execute'),
  'P01 signed-in users may call the door, anon may not');
select is(
  (select count(*)::int from pg_proc p
    where p.pronamespace = 'public'::regnamespace
      and p.proname in ('submit_visit_event', 'accept_held_record')
      and p.prosecdef and 'search_path=""' = any(p.proconfig)),
  2,
  'P02 the door and accept are security definer with an empty search_path');
select ok(not has_function_privilege('authenticated',
            'private.visit_event_is_valid(text,timestamptz,numeric,numeric,numeric,boolean)', 'execute')
          and not has_function_privilege('anon',
            'private.visit_event_is_valid(text,timestamptz,numeric,numeric,numeric,boolean)', 'execute'),
  'P03 the content helper cannot be called from the API');
select ok(has_function_privilege('authenticated', 'public.accept_held_record(uuid)', 'execute')
          and not has_function_privilege('anon', 'public.accept_held_record(uuid)', 'execute'),
  'P04 the replaced accept keeps its rights');

-- ===== S01-S12: stored =====
select is(pg_temp.sub('c1', 's-in', 'c1v1'), 'ok:stored',
  'S01 a check-in is stored');
select is(
  (select to_jsonb(e) from public.visit_events e where e.id = pg_temp.u('s-in')),
  (select to_jsonb(x) from jsonb_populate_record(null::public.visit_events,
     pg_temp.sent('c1', 's-in', 'c1v1')
     || jsonb_build_object('received_at', now(), 'late_entry', false)) x),
  'S02 exactly as sent, with the server''s time, and not a late entry');
select is(pg_temp.sub('c1', 's-out', 'c1v1', 'check_out'), 'ok:stored',
  'S03 a check-out is stored');
select is(pg_temp.sub('c1', 's-noloc', 'c1v2', 'check_in', pg_temp.noloc()), 'ok:stored',
  'S04 a check-in with the location unavailable is stored');
select is(
  (select count(*)::int from public.visit_events e
    where e.id = pg_temp.u('s-noloc') and e.location_unavailable
      and e.latitude is null and e.longitude is null and e.accuracy_m is null),
  1,
  'S05 with empty coordinates');
select is(pg_temp.sub('c1', 's-noacc', 'c1v3', 'check_in', '{"accuracy_m": null}'), 'ok:stored',
  'S06 a location without an accuracy is stored');
select is(pg_temp.sub('c1', 's-outonly', 'c1v4', 'check_out'), 'ok:stored',
  'S07 a check-out without a check-in is stored');
select is(pg_temp.sub('c1', 's-round', 'c1v5', 'check_in', '{"latitude": 51.50735149999}'), 'ok:stored',
  'S08 a coordinate with many decimals is stored');
select is((select e.latitude::text from public.visit_events e where e.id = pg_temp.u('s-round')),
  '51.507351',
  'S09 rounded to 6 decimals');
select is(pg_temp.sub('c1', 's-canc', 'c1vx'), 'ok:stored',
  'S10 a check-in for a cancelled visit is stored (the care happened)');
select is(pg_temp.sub('k', 's-coord', 'kv1'), 'ok:stored',
  'S11 a coordinator can check in to their own visit');
select is(
  (select count(*)::int from public.held_records h where h.target_table = 'visit_events')
  + (select count(*)::int from public.audit_events e
      where e.agency_id = pg_temp.u('agencyA')
        and (e.action like 'held_record.%' or e.subject_type = 'visit_event')),
  0,
  'S12 storing puts nothing on the shelf and writes no audit event');

-- ===== D01-D05: sent twice =====
select is(pg_temp.sub('c1', 's-in', 'c1v1'), 'ok:duplicate',
  'D01 the same event sent again is a duplicate');
select is(pg_temp.filed('s-in') || ' filed, ' || pg_temp.shelved('s-in') || ' held',
  '1 filed, 0 held',
  'D02 it is filed once and not on the shelf');
select is(pg_temp.sub('c1', 'h-second', 'c1v1'), 'ok:held/already_recorded',
  'D03 a second check-in for the same visit is held');
select is(pg_temp.sub('c1', 'h-second', 'c1v1'), 'ok:already_held/already_recorded',
  'D04 sent again, it is already held');
select is(pg_temp.filed('h-second') || ' filed, ' || pg_temp.shelved('h-second') || ' held',
  '0 filed, 1 held',
  'D05 it is on the shelf once and not filed');

-- ===== H01-H26: held =====
select is((select e.id from public.visit_events e
            where e.visit_id = pg_temp.u('c1v1') and e.kind = 'check_in'),
  pg_temp.u('s-in'),
  'H01 the first check-in stays the visit''s check-in');
select is(pg_temp.sub('c1', 'h-theirs', 'c2v1'), 'ok:held/visit_not_assigned',
  'H02 an event for a colleague''s visit is held');
select is(pg_temp.sub('c1', 'h-unknown', 'no-such-visit'), 'ok:held/visit_not_assigned',
  'H03 an event for an unknown visit is held with the same code');
select is(pg_temp.sub('c1', 'h-agencyB', 'bv1'), 'ok:held/visit_not_assigned',
  'H04 and so is one for another agency''s visit');
select is(pg_temp.sub('c1', 'h-unk-noloc', 'no-such-visit', 'check_in', pg_temp.noloc()),
  'ok:held/visit_not_assigned',
  'H05 and one for an unknown visit without a location');
select is(pg_temp.sub('c1', 'h-kind', 'c1v6', 'lunch'), 'ok:held/invalid_record',
  'H06 an unknown kind is held');
select is(pg_temp.sub('c1', 'h-notime', 'c1v6', 'check_in', '{"occurred_at": null}'),
  'ok:held/invalid_record',
  'H07 a missing time is held');
select is(pg_temp.sub('c1', 'h-endless', 'c1v6', 'check_in', '{"occurred_at": "infinity"}'),
  'ok:held/invalid_record',
  'H08 an endless time is held');
select is(pg_temp.sub('c1', 'h-lat', 'c1v6', 'check_in', '{"latitude": 95}'),
  'ok:held/invalid_record',
  'H09 a latitude out of range is held, not refused');
select is(pg_temp.sub('c1', 'h-lon', 'c1v6', 'check_in', '{"longitude": 1234567890.5}'),
  'ok:held/invalid_record',
  'H10 a longitude far out of range is held, not refused');
select is(pg_temp.sub('c1', 'h-half', 'c1v6', 'check_in', '{"longitude": null}'),
  'ok:held/invalid_record',
  'H11 half a location is held');
select is(pg_temp.sub('c1', 'h-noflag', 'c1v6', 'check_in', '{"location_unavailable": null}'),
  'ok:held/invalid_record',
  'H12 a missing location flag is held');
select is(pg_temp.sub('c1', 'h-acc', 'c1v6', 'check_in', '{"accuracy_m": -5}'),
  'ok:held/invalid_record',
  'H13 a negative accuracy is held');
select is(pg_temp.sub('c1', 'h-novisit', 'c1v6', 'check_in', '{"visit_id": null}'),
  'ok:held/invalid_record',
  'H14 a missing visit id is held');
select is(pg_temp.sub('c2', 's-in', 'c2v2'), 'ok:held/invalid_record',
  'H15 an id already used by a colleague''s event is held');
select is((select e.membership_id from public.visit_events e where e.id = pg_temp.u('s-in')),
  pg_temp.mid('c1'),
  'H16 and the colleague''s event is unchanged');
select is(pg_temp.sub('cd', 'h-gone', 'cdv1'), 'ok:held/author_not_active',
  'H17 a deactivated carer''s event is held');
select is(pg_temp.sub('cc', 'h-contained', 'cv1'), 'ok:held/agency_contained',
  'H18 an event from a contained agency is held');
select is(
  (select count(*)::int from public.held_records h
    where h.id = pg_temp.hid('h-second') and h.agency_id = pg_temp.u('agencyA')
      and h.membership_id = pg_temp.mid('c1') and h.client_id = pg_temp.u('clA')
      and h.status = 'held' and h.received_at = now()
      and h.payload = pg_temp.sent('c1', 'h-second', 'c1v1')),
  1,
  'H19 the shelf keeps the event exactly as sent, linked to the visit''s client');
select is(
  (select count(*)::int from public.held_records h
    where h.id = pg_temp.hid('h-theirs') and h.client_id = pg_temp.u('clA2')
      and h.payload = pg_temp.sent('c1', 'h-theirs', 'c2v1')),
  1,
  'H20 an event for a colleague''s visit is linked to that visit''s client');
select is(
  (select count(*)::int from public.held_records h
    where h.id = pg_temp.hid('h-lat') and h.client_id = pg_temp.u('clA')
      and h.payload = pg_temp.sent('c1', 'h-lat', 'c1v6', 'check_in', '{"latitude": 95}')),
  1,
  'H21 a bad event on a known visit keeps what was sent, linked to the client');
select is(
  (select h.payload from public.held_records h
    where h.id = pg_temp.hid('h-unknown') and h.client_id is null),
  (pg_temp.sent('c1', 'h-unknown', 'no-such-visit') - 'latitude' - 'longitude' - 'accuracy_m')
    || '{"location_removed": true}'::jsonb,
  'H22 an unknown visit: no client, and only the location is taken out');
select is(
  (select h.payload from public.held_records h
    where h.id = pg_temp.hid('h-agencyB') and h.client_id is null),
  (pg_temp.sent('c1', 'h-agencyB', 'bv1') - 'latitude' - 'longitude' - 'accuracy_m')
    || '{"location_removed": true}'::jsonb,
  'H23 another agency''s visit is treated exactly like an unknown one');
select is(
  (select h.payload from public.held_records h where h.id = pg_temp.hid('h-unk-noloc')),
  pg_temp.sent('c1', 'h-unk-noloc', 'no-such-visit', 'check_in', pg_temp.noloc()),
  'H24 nothing is marked as removed when there was no location');
select is(
  (select jsonb_agg(jsonb_build_object('actor', e.actor_membership_id, 'source', e.source,
                                       'details', e.details))
     from public.audit_events e
    where e.action = 'held_record.created' and e.subject_id = pg_temp.hid('h-second')),
  jsonb_build_array(jsonb_build_object('actor', pg_temp.mid('c1'), 'source', 'app',
    'details', jsonb_build_object('reason_code', 'already_recorded', 'target_table', 'visit_events',
                                  'record_id', pg_temp.u('h-second')))),
  'H25 holding writes one audit event with ids and codes only');
-- Since migration 32: words in the kind of an event with no known visit.
do $$ begin perform pg_temp.sub('c1', 'h-words', 'no-such-visit', 'Fake words'); end $$;
select is(
  (select h.payload from public.held_records h
    where h.id = pg_temp.hid('h-words') and h.client_id is null),
  (pg_temp.sent('c1', 'h-words', 'no-such-visit') - 'kind' - 'latitude' - 'longitude' - 'accuracy_m')
    || '{"location_removed": true, "text_removed": true}'::jsonb,
  'H26 an unknown visit: words in the kind are left out and marked, like the location');

-- ===== T01-T13: errors (the phone keeps its copy) =====
select is(pg_temp.sub('c1', 't-member', 'c2v2', 'check_in',
    jsonb_build_object('membership_id', pg_temp.mid('c2'))),
  'error:You can only send records as yourself, in your own agency',
  'T01 nobody can send an event as a colleague');
select is(pg_temp.sub('c1', 't-agency', 'bv1', 'check_in',
    jsonb_build_object('agency_id', pg_temp.u('agencyB'))),
  'error:You can only send records as yourself, in your own agency',
  'T02 nobody can send an event into another agency');
select is(pg_temp.sub('cd', 't-gone', 'c1v6', 'check_in',
    jsonb_build_object('membership_id', pg_temp.mid('c1'))),
  'error:You can only send records as yourself, in your own agency',
  'T03 nor can a deactivated member send as someone active');
select is(pg_temp.sub('c1', 't-noid', 'c1v6', 'check_in', '{"id": null}'),
  'error:A record id is required',
  'T04 an event needs an id');
select is(pg_temp.sub('c1', 't-large', 'c1v6', repeat('x', 4200)),
  'error:This record is too large to send',
  'T05 a record over 4096 bytes is refused');
select is(pg_temp.sub('ps', 't-ps', 'c1v6'),
  'error:You are not a member of an agency',
  'T06 platform staff cannot send an event');
select matches(pg_temp.sub('c1', 't-anon', 'c1v6', 'check_in', '{}', 'anon'),
  '^error:permission denied',
  'T07 anon cannot call the door');
select throws_ok(pg_temp.call(pg_temp.sent('c1', 't-nobody', 'c1v6')),
  'You must be signed in to send a record',
  'T08 with nobody signed in nothing is sent');
select is(pg_temp.sub('c2', 'h-second', 'c2v2'),
  'error:This record id is already in use',
  'T09 an id on a colleague''s shelf is refused');
select is(
  (select sum(pg_temp.filed(n) + pg_temp.shelved(n))::int
     from unnest(array['t-member', 't-agency', 't-gone', 't-noid', 't-large',
                       't-ps', 't-anon', 't-nobody']) n),
  0,
  'T10 a refused event is neither filed nor held');

-- Fill c3's shelf to its limit (operator path).
insert into public.held_records
  (agency_id, membership_id, target_table, record_id, payload, reason_code)
select pg_temp.u('agencyA'), pg_temp.mid('c3'), 'visit_events', gen_random_uuid(), '{}', 'invalid_record'
  from generate_series(1, 500);

select is(pg_temp.sub('c3', 't-full', 'no-such-visit'),
  'error:Too many records are waiting for a decision; this one will be sent again later',
  'T11 with 500 held records, the next one that must be held waits on the phone');
select is(pg_temp.filed('t-full') || ' filed, ' || pg_temp.shelved('t-full') || ' held',
  '0 filed, 0 held',
  'T12 it is neither filed nor held');
select is(pg_temp.sub('c3', 't-good', 'c3v1'), 'ok:stored',
  'T13 a good event is still stored');

-- ===== A01-A18: accept =====
do $$
begin
  perform pg_temp.shelve('cd', 'a-late', 'cdv2', 'clA');
  perform pg_temp.shelve('cd', 'a-canc', 'cdvx', 'clA');
  perform pg_temp.shelve('cd', 'a-noloc', 'cdv3', 'clA', pg_temp.noloc());
end $$;

select is(pg_temp.acc('k', 'a-late'), 'ok:1',
  'A01 the coordinator accepts a deactivated carer''s event');
select is(
  (select to_jsonb(e) from public.visit_events e where e.id = pg_temp.u('a-late')),
  (select to_jsonb(x) from jsonb_populate_record(null::public.visit_events,
     pg_temp.sent('cd', 'a-late', 'cdv2')
     || jsonb_build_object('received_at', now() - interval '1 day', 'late_entry', true)) x),
  'A02 it is filed as the original author, with its id and times, marked late');
select is(
  (select count(*)::int from public.held_records h
    where h.id = pg_temp.hid('a-late') and h.status = 'accepted'
      and h.decided_by = pg_temp.mid('k')
      and h.payload = pg_temp.sent('cd', 'a-late', 'cdv2')),
  1,
  'A03 the held row stays, accepted by the coordinator');
select is(
  (select jsonb_agg(jsonb_build_object('actor', e.actor_membership_id, 'details', e.details))
     from public.audit_events e
    where e.action = 'held_record.accepted' and e.subject_id = pg_temp.hid('a-late')),
  jsonb_build_array(jsonb_build_object('actor', pg_temp.mid('k'),
    'details', jsonb_build_object('reason_code', 'author_not_active',
                                  'record_id', pg_temp.u('a-late')))),
  'A04 with one audit event, ids and codes only');
select is(pg_temp.sub('cd', 'a-late', 'cdv2'), 'ok:duplicate',
  'A05 sent again after that, it is a duplicate');
select is(pg_temp.acc('k', 'a-late'), 'error:This record was already decided',
  'A06 it is decided once');
select is(pg_temp.acc('k', 'a-canc'), 'ok:1',
  'A07 an event for a cancelled visit can be accepted');
select is(pg_temp.acc('k', 'a-noloc'), 'ok:1',
  'A08 an event without a location can be accepted');
select is((select e.location_unavailable from public.visit_events e where e.id = pg_temp.u('a-noloc')),
  true,
  'A09 and still says the location was unavailable');
select is(pg_temp.acc('k', 'h-theirs'), 'ok:1',
  'A10 a check-in for a colleague''s visit can be accepted');
select is((select e.membership_id from public.visit_events e
            where e.id = pg_temp.u('h-theirs') and e.late_entry),
  pg_temp.mid('c1'),
  'A11 and stays the author''s own');
select is(pg_temp.sub('c2', 'a-after', 'c2v1'), 'ok:held/already_recorded',
  'A12 the colleague''s own check-in after that is held, not lost');
select is(pg_temp.acc('k', 'h-second'),
  'error:This visit already has a record of this kind; dismiss this one',
  'A13 a second check-in cannot be accepted');
select is(pg_temp.acc('k', 'h-unknown'),
  'error:This record cannot be accepted as it is; dismiss it',
  'A14 an event for an unknown visit cannot be accepted');
select is(pg_temp.acc('k', 'h-agencyB'),
  'error:This record cannot be accepted as it is; dismiss it',
  'A15 nor one for another agency''s visit');
select is(pg_temp.acc('k', 'h-kind'),
  'error:This record cannot be accepted as it is; dismiss it',
  'A16 nor one with bad content');
select is(pg_temp.acc('k', 's-in'),
  'error:This record cannot be accepted as it is; dismiss it',
  'A17 nor one whose id is already used');
select is(
  (select count(*)::int from public.held_records h
    where h.id in (pg_temp.hid('h-second'), pg_temp.hid('h-unknown'), pg_temp.hid('h-agencyB'),
                   pg_temp.hid('h-kind'), pg_temp.hid('s-in'))
      and h.status = 'held')
  || ' held, '
  || pg_temp.filed('h-second') + pg_temp.filed('h-unknown')
     + pg_temp.filed('h-agencyB') + pg_temp.filed('h-kind')
  || ' filed',
  '5 held, 0 filed',
  'A18 after a refused accept the records are still held and nothing is filed');

-- ===== X01-X06: dismiss =====
select is(pg_temp.dis('k', 'h-second'), 'ok:1',
  'X01 the coordinator dismisses the second check-in');
select is(
  (select count(*)::int from public.held_records h
    where h.id = pg_temp.hid('h-second') and h.status = 'dismissed'
      and h.decided_by = pg_temp.mid('k') and h.dismiss_reason = 'entered_elsewhere'
      and h.payload = pg_temp.sent('c1', 'h-second', 'c1v1')),
  1,
  'X02 the row and its content stay');
select is(pg_temp.filed('h-second'), 0, 'X03 nothing is filed');
select is(pg_temp.sub('c1', 'h-second', 'c1v1'), 'ok:already_held/already_recorded',
  'X04 sent again after that, it is already held');
select is(pg_temp.acc('k', 'h-second'), 'error:This record was already decided',
  'X05 a dismissed event cannot be accepted later');
select is(pg_temp.dis('k', 'h-unknown'), 'ok:1',
  'X06 an event for an unknown visit can be dismissed');

-- ===== W01-W10: who may decide =====
-- Two more held events by c1, for colleague c2's visits.
do $$
declare r text;
begin
  r := pg_temp.sub('c1', 'w1', 'c2v1', 'check_out');
  if r <> 'ok:held/visit_not_assigned' then raise exception 'fixture w1: %', r; end if;
  r := pg_temp.sub('c1', 'w2', 'c2v2', 'check_out');
  if r <> 'ok:held/visit_not_assigned' then raise exception 'fixture w2: %', r; end if;
end $$;

select is(pg_temp.both('c1', 'w1'),
  'error:You cannot decide this record | error:You cannot decide this record',
  'W01 the author cannot decide their own event');
select is(pg_temp.both('c2', 'w1'),
  'error:You cannot decide this record | error:You cannot decide this record',
  'W02 a colleague cannot decide, even for their own visit');
select is(pg_temp.both('k2', 'w1'),
  'error:You cannot decide this record | error:You cannot decide this record',
  'W03 a coordinator of another branch cannot decide');
select is(pg_temp.both('bo', 'w1'),
  'error:You cannot decide this record | error:You cannot decide this record',
  'W04 another agency''s owner cannot decide');
select is(pg_temp.both('kx', 'w1'),
  'error:Your access changed while this request was running | '
  'error:Your access changed while this request was running',
  'W05 a deactivated coordinator cannot decide');
select is(pg_temp.both('ps', 'w1'),
  'error:You are not a member of an agency | error:You are not a member of an agency',
  'W06 platform staff cannot decide');
select matches(pg_temp.both('c1', 'w1', 'anon'),
  '^error:permission denied.* \| error:permission denied',
  'W07 anon cannot decide');
select is(
  (select h.status from public.held_records h where h.id = pg_temp.hid('w1'))
  || ', ' || pg_temp.filed('w1') || ' filed',
  'held, 0 filed',
  'W08 after every refusal the event is still held and not filed');
select is(pg_temp.acc('a', 'w1'), 'ok:1', 'W09 the owner can decide for anyone below them');
select is(pg_temp.acc('m', 'w2'), 'ok:1', 'W10 so can the manager');

-- ===== B01-B06: a visit of another branch =====
-- c1 (branch of k) covers two visits of c3, whose client belongs to k2. A
-- third event is for c1's own visit to that client.
do $$
declare r text;
begin
  r := pg_temp.sub('c1', 'b1', 'c3w1');
  if r <> 'ok:held/visit_not_assigned' then raise exception 'fixture b1: %', r; end if;
  r := pg_temp.sub('c1', 'b2', 'c3w2');
  if r <> 'ok:held/visit_not_assigned' then raise exception 'fixture b2: %', r; end if;
  perform pg_temp.shelve('c1', 'b3', 'c1w1', 'clA3');
end $$;

select is(pg_temp.acc('k', 'b1'),
  'error:This visit belongs to another branch; someone above both must accept it',
  'B01 the author''s coordinator alone cannot accept it');
select is(
  (select h.status from public.held_records h where h.id = pg_temp.hid('b1'))
  || ', ' || pg_temp.filed('b1') || ' filed',
  'held, 0 filed',
  'B02 it is still held and nothing is filed');
select is(pg_temp.both('k2', 'b1'),
  'error:You cannot decide this record | error:You cannot decide this record',
  'B03 the client''s coordinator, who is not above the author, cannot decide it either');
select is(pg_temp.acc('m', 'b1'), 'ok:1',
  'B04 the manager above both accepts it');
select is(pg_temp.dis('k', 'b2'), 'ok:1',
  'B05 the author''s coordinator can still dismiss one');
select is(pg_temp.acc('k', 'b3'), 'ok:1',
  'B06 an event for the author''s own visit needs only someone above the author');

-- ===== R01-R03: the client link of a held record =====
select is(
  pg_temp.q_as('authenticated', pg_temp.u('c1'), 'select client_id::text from public.held_records limit 1')
  || ' | '
  || pg_temp.q_as('authenticated', pg_temp.u('k'), 'select client_id::text from public.held_records limit 1'),
  'error:permission denied for table held_records | error:permission denied for table held_records',
  'R01 nobody signed in can read, directly from the table, which client it is linked to');
select is(pg_temp.q_as('authenticated', pg_temp.u('k'),
    format('select payload->>''visit_id'' from public.held_records where record_id = %L', pg_temp.u('b2'))),
  'ok:',
  'R02 a coordinator cannot read directly what a carer sent (since migration 41)');
select is(pg_temp.q_as('authenticated', pg_temp.u('k'),
    format('select public.read_held_record(%L) #>> ''{payload,visit_id}''', pg_temp.hid('b2'))),
  'ok:' || pg_temp.u('c3w2'),
  'R03 a coordinator still reads what was sent, through read_held_record');

-- ===== V01-V05: who sees an accepted event =====
select is(pg_temp.q_as('authenticated', pg_temp.u('c1'),
    format('select count(*)::text from public.visit_events where id = %L', pg_temp.u('w1'))),
  'ok:1',
  'V01 the author sees their accepted event');
select is(pg_temp.q_as('authenticated', pg_temp.u('c2'),
    format('select count(*)::text from public.visit_events where id = %L', pg_temp.u('w1'))),
  'ok:0',
  'V02 the colleague whose visit it was does not');
select is(pg_temp.q_as('authenticated', pg_temp.u('k'),
    format('select count(*)::text from public.visit_events where id = %L', pg_temp.u('w1'))),
  'ok:0',
  'V03 the coordinator does not, directly from the table');
select is(pg_temp.q_as('authenticated', pg_temp.u('k'), format(
    'select count(*)::text from jsonb_array_elements(public.read_visit(%L) -> ''events'') e where e ->> ''id'' = %L',
    pg_temp.u('c2v1'), pg_temp.u('w1'))),
  'ok:1',
  'V05 the coordinator sees it through read_visit');
select is(pg_temp.q_as('authenticated', pg_temp.u('cd'),
    'select count(*)::text from public.visit_events'),
  'ok:0',
  'V04 the deactivated carer sees nothing, not even their accepted event');

select * from finish();
rollback;
