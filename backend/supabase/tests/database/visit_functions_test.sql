-- Task 16: the visit functions (migration 23): add_visit and cancel_visit,
-- who may call them, their refusals, their audit events, erase_client with
-- visits, and the grants.
-- Rules: backend/docs/visits.md. Fake data only. Everything rolls back.
begin;
create extension if not exists pgtap with schema extensions;
select plan(57);

-- ===== Temporary helpers (they disappear when the test ends) =====
-- Fake, deterministic ids from a short name.
create function pg_temp.u(n text) returns uuid language sql immutable as $$
  select md5('kharis-vfn-' || n)::uuid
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

-- add_visit as a signed-in user: 'ok:<new visit id>' or 'error:<message>'.
create function pg_temp.av(actor text, cl uuid, who uuid, s timestamptz, e timestamptz)
returns text language sql as $$
  select pg_temp.q_as('authenticated', pg_temp.u(actor),
    format('select public.add_visit(%L, %L, %L, %L)::text', cl, who, s, e))
$$;

-- cancel_visit as a signed-in user: 'ok:1' or 'error:<message>'.
create function pg_temp.cv(actor text, v uuid, reason text)
returns text language sql as $$
  select pg_temp.q_as('authenticated', pg_temp.u(actor),
    format('select 1 from public.cancel_visit(%L, %L)', v, reason))
$$;

-- Named visit ids made during the test.
create temp table ids (name text primary key, id uuid not null);
create function pg_temp.keep(n text, res text) returns text language plpgsql as $$
begin
  if res ~ '^ok:[0-9a-f-]{36}$' then
    insert into ids values (n, substr(res, 4)::uuid);
  end if;
  return res;
end $$;
create function pg_temp.vid(n text) returns uuid language sql stable as $$
  select i.id from ids i where i.name = n
$$;

-- ===== Fake data =====
-- Agency A: owner a > admin p > manager m > coordinators k, k2 and kd.
--   k manages carers c1, c2 and cd; k2 manages carer c3.
--   kd (coordinator) and cd (carer) are deactivated by the manager.
--   Clients: clA, clHold (on hold), clDis (discharged), clErase (all
--   responsible k) and clK2 (responsible k2).
-- Agency B: owner bo > coordinator bk > carer bc. Client clB (responsible bk).
-- ps is platform staff (no membership).
insert into auth.users (id, email)
select pg_temp.u(n), 'vfn.' || n || '@test.local'
  from unnest(array['a', 'p', 'm', 'k', 'k2', 'kd', 'c1', 'c2', 'c3', 'cd',
                    'bo', 'bk', 'bc', 'ps']) n;

insert into public.agencies (id, name, country_code, time_zone) values
  (pg_temp.u('agencyA'), 'Agency A', 'GB', 'Europe/London'),
  (pg_temp.u('agencyB'), 'Agency B', 'GB', 'Europe/London');

insert into private.platform_staff (user_id) values (pg_temp.u('ps'));

do $$
begin
  perform private.create_owner(pg_temp.u('agencyA'), pg_temp.u('a'), 'Owner A');
  perform pg_temp.do_as('a', format('select public.add_member(%L, %L, %L)',
    pg_temp.u('p'), 'admin', 'Admin A'));
  perform pg_temp.do_as('p', format('select public.add_member(%L, %L, %L)',
    pg_temp.u('m'), 'registered_manager', 'Manager A'));
  perform pg_temp.do_as('m', format('select public.add_member(%L, %L, %L)',
    pg_temp.u('k'), 'coordinator', 'Coord A'));
  perform pg_temp.do_as('m', format('select public.add_member(%L, %L, %L)',
    pg_temp.u('k2'), 'coordinator', 'Coord A Two'));
  perform pg_temp.do_as('m', format('select public.add_member(%L, %L, %L)',
    pg_temp.u('kd'), 'coordinator', 'Coord A Gone'));
  perform pg_temp.do_as('k', format('select public.add_member(%L, %L, %L)',
    pg_temp.u('c1'), 'carer', 'Carer One A'));
  perform pg_temp.do_as('k', format('select public.add_member(%L, %L, %L)',
    pg_temp.u('c2'), 'carer', 'Carer Two A'));
  perform pg_temp.do_as('k', format('select public.add_member(%L, %L, %L)',
    pg_temp.u('cd'), 'carer', 'Carer Gone A'));
  perform pg_temp.do_as('k2', format('select public.add_member(%L, %L, %L)',
    pg_temp.u('c3'), 'carer', 'Carer Three A'));
  perform private.create_owner(pg_temp.u('agencyB'), pg_temp.u('bo'), 'Owner B');
  perform pg_temp.do_as('bo', format('select public.add_member(%L, %L, %L)',
    pg_temp.u('bk'), 'coordinator', 'Coord B'));
  perform pg_temp.do_as('bk', format('select public.add_member(%L, %L, %L)',
    pg_temp.u('bc'), 'carer', 'Carer B'));
  perform pg_temp.do_as('m', format('select public.deactivate_member(%L)', pg_temp.mid('kd')));
  perform pg_temp.do_as('m', format('select public.deactivate_member(%L)', pg_temp.mid('cd')));
end $$;

insert into public.clients
  (id, agency_id, display_name, date_of_birth, address_line1, town, postcode, status, responsible_member_id)
values
  (pg_temp.u('clA'),     pg_temp.u('agencyA'), 'Vfn Testclient A',     '1940-01-01', '1 Fake Street', 'Faketown', 'ZZ1 1ZZ', 'active',     pg_temp.mid('k')),
  (pg_temp.u('clHold'),  pg_temp.u('agencyA'), 'Vfn Testclient Hold',  '1941-01-01', '2 Fake Street', 'Faketown', 'ZZ1 1ZZ', 'on_hold',    pg_temp.mid('k')),
  (pg_temp.u('clDis'),   pg_temp.u('agencyA'), 'Vfn Testclient Dis',   '1942-01-01', '3 Fake Street', 'Faketown', 'ZZ1 1ZZ', 'discharged', pg_temp.mid('k')),
  (pg_temp.u('clErase'), pg_temp.u('agencyA'), 'Vfn Testclient Erase', '1943-01-01', '4 Fake Street', 'Faketown', 'ZZ1 1ZZ', 'active',     pg_temp.mid('k')),
  (pg_temp.u('clK2'),    pg_temp.u('agencyA'), 'Vfn Testclient K2',    '1944-01-01', '5 Fake Street', 'Faketown', 'ZZ1 1ZZ', 'active',     pg_temp.mid('k2')),
  (pg_temp.u('clB'),     pg_temp.u('agencyB'), 'Vfn Testclient B',     '1945-01-01', '6 Fake Street', 'Faketown', 'ZZ2 2ZZ', 'active',     pg_temp.mid('bk'));

-- Run every pending deferred check once now, so the tests below start clean.
set constraints all immediate;
set constraints all deferred;

-- ===== A01-A08: add_visit succeeds =====
select matches(pg_temp.keep('v1', pg_temp.av('k', pg_temp.u('clA'), pg_temp.mid('c1'),
    '2027-02-01 09:00+00', '2027-02-01 10:00+00')),
  '^ok:[0-9a-f-]{36}$',
  'A01 the coordinator schedules a visit for their carer to their client');
select matches(pg_temp.keep('v2', pg_temp.av('m', pg_temp.u('clK2'), pg_temp.mid('c3'),
    '2027-02-01 09:00+00', '2027-02-01 10:00+00')),
  '^ok:[0-9a-f-]{36}$',
  'A02 the manager schedules a visit in their branch');
select matches(pg_temp.keep('v3', pg_temp.av('p', pg_temp.u('clA'), pg_temp.mid('c2'),
    '2027-02-02 09:00+00', '2027-02-02 10:00+00')),
  '^ok:[0-9a-f-]{36}$',
  'A03 a non-owner admin schedules a visit in their branch');
select matches(pg_temp.keep('v4', pg_temp.av('a', pg_temp.u('clA'), pg_temp.mid('c1'),
    '2027-02-03 09:00+00', '2027-02-03 10:00+00')),
  '^ok:[0-9a-f-]{36}$',
  'A04 the owner schedules a visit');
select matches(pg_temp.keep('v5', pg_temp.av('k', pg_temp.u('clA'), pg_temp.mid('k'),
    '2027-02-04 09:00+00', '2027-02-04 10:00+00')),
  '^ok:[0-9a-f-]{36}$',
  'A05 the coordinator may assign the visit to themselves');
select matches(pg_temp.keep('v6', pg_temp.av('k', pg_temp.u('clA'), pg_temp.mid('c1'),
    now() - interval '2 days', now() - interval '2 days' + interval '1 hour')),
  '^ok:[0-9a-f-]{36}$',
  'A06 a visit may be planned in the past (cover entered after the fact)');
select matches(pg_temp.keep('v7', pg_temp.av('k', pg_temp.u('clA'), pg_temp.mid('c1'),
    '2027-02-05 08:00+00', '2027-02-06 08:00+00')),
  '^ok:[0-9a-f-]{36}$',
  'A07 a visit of exactly 24 hours is accepted');
select ok(exists (select 1 from public.visits v
                   where v.id = pg_temp.vid('v1')
                     and v.agency_id = pg_temp.u('agencyA')
                     and v.client_id = pg_temp.u('clA')
                     and v.assigned_member_id = pg_temp.mid('c1')
                     and v.planned_start = '2027-02-01 09:00+00'
                     and v.planned_end = '2027-02-01 10:00+00'
                     and v.created_by = pg_temp.mid('k')
                     and v.cancelled_at is null and v.cancelled_by is null
                     and v.cancel_reason is null),
  'A08 the saved visit holds the client, assignee, times and the scheduler, and is not cancelled');

-- ===== B01-B20: add_visit refusals =====
select is(pg_temp.av('c1', pg_temp.u('clA'), pg_temp.mid('c1'), '2027-02-10 09:00+00', '2027-02-10 10:00+00'),
  'error:Your role cannot schedule visits',
  'B01 a carer cannot schedule visits');
select is(pg_temp.av('kd', pg_temp.u('clA'), pg_temp.mid('c1'), '2027-02-10 09:00+00', '2027-02-10 10:00+00'),
  'error:Your access changed while this request was running',
  'B02 a deactivated coordinator cannot schedule visits');
select is(pg_temp.av('ps', pg_temp.u('clA'), pg_temp.mid('c1'), '2027-02-10 09:00+00', '2027-02-10 10:00+00'),
  'error:You are not a member of an agency',
  'B03 platform staff cannot schedule visits through the app');
select is(pg_temp.q_as('postgres', null, format('select public.add_visit(%L, %L, %L, %L)::text',
    pg_temp.u('clA'), pg_temp.mid('c1'), '2027-02-10 09:00+00', '2027-02-10 10:00+00')),
  'error:You must be signed in to schedule a visit',
  'B04 with no signed-in user add_visit refuses (no privileged path)');
select matches(pg_temp.q_as('anon', null, format('select public.add_visit(%L, %L, %L, %L)::text',
    pg_temp.u('clA'), pg_temp.mid('c1'), '2027-02-10 09:00+00', '2027-02-10 10:00+00')),
  '^error:permission denied for function add_visit',
  'B05 anon cannot call add_visit');
select is(pg_temp.av('bk', pg_temp.u('clA'), pg_temp.mid('bc'), '2027-02-10 09:00+00', '2027-02-10 10:00+00'),
  'error:You cannot schedule visits for this client',
  'B06 another agency''s coordinator cannot schedule for Agency A''s client');
select is(pg_temp.av('k', pg_temp.u('clB'), pg_temp.mid('c1'), '2027-02-10 09:00+00', '2027-02-10 10:00+00'),
  'error:You cannot schedule visits for this client',
  'B07 a coordinator cannot schedule for another agency''s client');
select is(pg_temp.av('k', pg_temp.u('no-such-client'), pg_temp.mid('c1'), '2027-02-10 09:00+00', '2027-02-10 10:00+00'),
  'error:You cannot schedule visits for this client',
  'B08 an unknown client gets the same message');
select is(pg_temp.av('k2', pg_temp.u('clA'), pg_temp.mid('c3'), '2027-02-10 09:00+00', '2027-02-10 10:00+00'),
  'error:You cannot schedule visits for this client',
  'B09 a coordinator cannot schedule for a client outside their branch');
select is(pg_temp.av('k', pg_temp.u('clA'), pg_temp.mid('c3'), '2027-02-10 09:00+00', '2027-02-10 10:00+00'),
  'error:That person is not in your branch',
  'B10 a coordinator cannot assign a carer outside their branch');
select is(pg_temp.av('k', pg_temp.u('clA'), pg_temp.mid('bc'), '2027-02-10 09:00+00', '2027-02-10 10:00+00'),
  'error:That person is not in your branch',
  'B11 a coordinator cannot assign a member of another agency');
select is(pg_temp.av('k', pg_temp.u('clA'), pg_temp.mid('cd'), '2027-02-10 09:00+00', '2027-02-10 10:00+00'),
  'error:That person is not active, so they cannot be given a visit',
  'B12 a deactivated member cannot be given a visit');
select is(pg_temp.av('k', pg_temp.u('clHold'), pg_temp.mid('c1'), '2027-02-10 09:00+00', '2027-02-10 10:00+00'),
  'error:Visits can only be scheduled for an active client',
  'B13 no visit for a client on hold');
select is(pg_temp.av('k', pg_temp.u('clDis'), pg_temp.mid('c1'), '2027-02-10 09:00+00', '2027-02-10 10:00+00'),
  'error:Visits can only be scheduled for an active client',
  'B14 no visit for a discharged client');
select is(pg_temp.av('k', null, pg_temp.mid('c1'), '2027-02-10 09:00+00', '2027-02-10 10:00+00'),
  'error:A client is required',
  'B15 a client is required');
select is(pg_temp.av('k', pg_temp.u('clA'), null, '2027-02-10 09:00+00', '2027-02-10 10:00+00'),
  'error:Someone must be assigned to the visit',
  'B16 an assignee is required');
select is(pg_temp.av('k', pg_temp.u('clA'), pg_temp.mid('c1'), null, '2027-02-10 10:00+00'),
  'error:A start and end time are required',
  'B17 a start time is required');
select is(pg_temp.av('k', pg_temp.u('clA'), pg_temp.mid('c1'), '2027-02-10 09:00+00', '2027-02-10 09:00+00'),
  'error:A visit must end after it starts',
  'B18 a visit cannot end when it starts');
select is(pg_temp.av('k', pg_temp.u('clA'), pg_temp.mid('c1'), '2027-02-10 09:00+00', '2027-02-11 09:01+00'),
  'error:A visit can be at most 24 hours long',
  'B19 a visit cannot be longer than 24 hours');
select is((select count(*)::int from public.visits), 7,
  'B20 only the 7 accepted calls made a visit; every refusal made none');

-- ===== C01-C14: cancel_visit =====
select is(pg_temp.cv('k', pg_temp.vid('v1'), 'client_cancelled'), 'ok:1',
  'C01 the coordinator cancels a visit to their client');
select ok(exists (select 1 from public.visits v
                   where v.id = pg_temp.vid('v1')
                     and v.cancelled_at is not null
                     and v.cancelled_by = pg_temp.mid('k')
                     and v.cancel_reason = 'client_cancelled'),
  'C02 the cancelled visit records when, who and why');
select is(pg_temp.cv('k', pg_temp.vid('v1'), 'other'),
  'error:This visit is already cancelled',
  'C03 a visit cannot be cancelled twice');
select is(pg_temp.cv('m', pg_temp.vid('v2'), 'staff_unavailable'), 'ok:1',
  'C04 the manager cancels a visit in their branch');
select is(pg_temp.cv('a', pg_temp.vid('v4'), 'created_in_error'), 'ok:1',
  'C05 the owner cancels a visit');
select is(pg_temp.cv('k', pg_temp.vid('v5'), 'sick'),
  'error:Unknown cancel reason',
  'C06 an unknown reason is refused');
select is(pg_temp.cv('k', pg_temp.vid('v5'), null),
  'error:Unknown cancel reason',
  'C07 a reason is required');
select is(pg_temp.cv('c1', pg_temp.vid('v6'), 'other'),
  'error:You cannot change this visit',
  'C08 a carer cannot cancel their own visit');
select is(pg_temp.cv('bk', pg_temp.vid('v5'), 'other'),
  'error:You cannot change this visit',
  'C09 another agency''s coordinator cannot cancel Agency A''s visit');
select is(pg_temp.cv('k2', pg_temp.vid('v5'), 'other'),
  'error:You cannot change this visit',
  'C10 a coordinator cannot cancel a visit to a client outside their branch');
select is(pg_temp.cv('kd', pg_temp.vid('v5'), 'other'),
  'error:Your access changed while this request was running',
  'C11 a deactivated coordinator cannot cancel a visit');
select is(pg_temp.cv('k', pg_temp.u('no-such-visit'), 'other'),
  'error:You cannot change this visit',
  'C12 an unknown visit gets the same message');
select matches(pg_temp.q_as('anon', null,
    format('select 1 from public.cancel_visit(%L, %L)', pg_temp.vid('v5'), 'other')),
  '^error:permission denied for function cancel_visit',
  'C13 anon cannot call cancel_visit');

do $$
begin
  perform pg_temp.do_as('m', format('select public.deactivate_member(%L)', pg_temp.mid('c2')));
end $$;

select is(pg_temp.cv('k', pg_temp.vid('v3'), 'staff_unavailable'), 'ok:1',
  'C14 a visit whose assignee was deactivated can still be cancelled');

-- ===== K01-K06: audit events =====
select ok(exists (select 1 from public.audit_events e
                   where e.action = 'visit.added'
                     and e.subject_type = 'visit' and e.subject_id = pg_temp.vid('v1')
                     and e.source = 'app' and e.actor_membership_id = pg_temp.mid('k')
                     and e.agency_id = pg_temp.u('agencyA')
                     and e.details = jsonb_build_object('client', pg_temp.u('clA'),
                                                        'assigned', pg_temp.mid('c1'))),
  'K01 visit.added names the actor and holds exactly client and assigned (ids)');
select ok(exists (select 1 from public.audit_events e
                   where e.action = 'visit.cancelled'
                     and e.subject_type = 'visit' and e.subject_id = pg_temp.vid('v1')
                     and e.source = 'app' and e.actor_membership_id = pg_temp.mid('k')
                     and e.agency_id = pg_temp.u('agencyA')
                     and e.details = jsonb_build_object('reason', 'client_cancelled')),
  'K02 visit.cancelled names the actor and holds exactly the reason code');
select is((select count(*)::int from public.audit_events e where e.action = 'visit.added'), 7,
  'K03 one visit.added per accepted call; refused calls wrote none');
select is((select count(*)::int from public.audit_events e where e.action = 'visit.cancelled'), 4,
  'K04 one visit.cancelled per accepted call; refused calls wrote none');
select is((select count(*)::int from public.audit_events e
            where (e.action = 'visit.added'
                   and not ((select count(*) from jsonb_object_keys(e.details)) = 2
                            and e.details->>'client' ~ '^[0-9a-f-]{36}$'
                            and e.details->>'assigned' ~ '^[0-9a-f-]{36}$'))
               or (e.action = 'visit.cancelled'
                   and not ((select count(*) from jsonb_object_keys(e.details)) = 1
                            and e.details->>'reason' in ('client_cancelled', 'client_unavailable',
                                                         'staff_unavailable', 'created_in_error', 'other')))),
  0,
  'K05 every visit.added holds exactly client and assigned (ids); every visit.cancelled exactly a catalogue reason');
select is((select count(*)::int from public.audit_events e
            where e.action like 'visit.%'
              and e.details::text ~* '(owner|admin|manager|coord|carer|testclient|fake|street|town)'),
  0,
  'K06 no visit event holds a name, address or other text');

-- ===== E01-E05: erase_client deletes the client's visits =====
do $$
begin
  perform pg_temp.keep('e1', pg_temp.av('k', pg_temp.u('clErase'), pg_temp.mid('c1'),
    '2027-03-01 09:00+00', '2027-03-01 10:00+00'));
  perform pg_temp.keep('e2', pg_temp.av('k', pg_temp.u('clErase'), pg_temp.mid('c1'),
    '2027-03-02 09:00+00', '2027-03-02 10:00+00'));
  perform pg_temp.cv('k', pg_temp.vid('e2'), 'client_cancelled');
  perform pg_temp.do_as('k', format('select public.set_client_status(%L, %L)',
    pg_temp.u('clErase'), 'discharged'));
end $$;

create temp table visits_of_cla as
  select v.id from public.visits v where v.client_id = pg_temp.u('clA');

select lives_ok(
  format('select private.erase_client(%L, %L)', pg_temp.u('clErase'), 'ERASE-TEST-016'),
  'E01 erase_client erases a discharged client who has visits, one of them cancelled');
select is((select count(*)::int from public.visits v
            where v.id in (pg_temp.vid('e1'), pg_temp.vid('e2'))),
  0,
  'E02 both of the erased client''s visits are gone');
select is(
  (select array_agg(v.id order by v.id) from public.visits v where v.client_id = pg_temp.u('clA')),
  (select array_agg(s.id order by s.id) from visits_of_cla s),
  'E03 another client''s visits are untouched');
select is((select count(*)::int from public.audit_events e
            where e.subject_type = 'visit'
              and e.subject_id in (pg_temp.vid('e1'), pg_temp.vid('e2'))),
  3,
  'E04 the erased visits'' events stay (two added, one cancelled; ids and codes only)');
select ok(exists (select 1 from public.audit_events e
                   where e.action = 'client.erased' and e.subject_id = pg_temp.u('clErase')
                     and e.details = jsonb_build_object('request_ref', 'ERASE-TEST-016')),
  'E05 client.erased is recorded with the request reference');

-- ===== G01-G04: grants =====
select ok(has_function_privilege('authenticated', 'public.add_visit(uuid, uuid, timestamptz, timestamptz)', 'execute')
          and has_function_privilege('authenticated', 'public.cancel_visit(uuid, text)', 'execute'),
  'G01 signed-in users may call add_visit and cancel_visit');
select ok(not has_function_privilege('anon', 'public.add_visit(uuid, uuid, timestamptz, timestamptz)', 'execute')
          and not has_function_privilege('anon', 'public.cancel_visit(uuid, text)', 'execute'),
  'G02 anon may call neither');
select ok(not exists (select 1 from pg_proc p, aclexplode(p.proacl) a
                       where p.oid in ('public.add_visit(uuid, uuid, timestamptz, timestamptz)'::regprocedure,
                                       'public.cancel_visit(uuid, text)'::regprocedure)
                         and a.grantee = 0),
  'G03 PUBLIC holds no execute right on either function');
select ok(has_function_privilege('service_role', 'private.erase_client(uuid, text)', 'execute')
          and not has_function_privilege('authenticated', 'private.erase_client(uuid, text)', 'execute')
          and not has_function_privilege('anon', 'private.erase_client(uuid, text)', 'execute'),
  'G04 erase_client is still for the service role only');

select * from finish();
rollback;
