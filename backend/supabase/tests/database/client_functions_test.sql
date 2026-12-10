-- Task 6: the client functions (migration 12): add_client,
-- update_client_details, set_client_status, change_client_responsible and
-- private.erase_client. Who may call them, what they refuse, the audit event
-- each writes (ids and codes only), and the grants.
-- Rules: backend/docs/clients.md. Fake data only. Everything rolls back.
begin;
create extension if not exists pgtap with schema extensions;
select plan(82);

-- ===== Temporary helpers (they disappear when the test ends) =====
-- Fake, deterministic ids from a short name.
create function pg_temp.u(n text) returns uuid language sql immutable as $$
  select md5('kharis-cf-' || n)::uuid
$$;

-- Membership id of a fake user.
create function pg_temp.mid(n text) returns uuid language sql stable as $$
  select m.id from public.memberships m where m.user_id = pg_temp.u(n)
$$;

-- Id of a fixture client from the first word of its name.
create function pg_temp.cid(k text) returns uuid language sql stable as $$
  select c.id from public.clients c where c.display_name = k || ' Testclient'
$$;

-- Run a query as a role and user (null user: no sub claim), then run the
-- commit-time checks at once, so a broken rule shows up here as an error.
-- Returns 'ok:<first value>' or 'error:<message>'.
create function pg_temp.run_as(r text, uid uuid, q text) returns text
language plpgsql as $$
declare v text; msg text;
begin
  perform set_config('request.jwt.claims',
    case when uid is null then json_build_object('role', r)::text
         else json_build_object('sub', uid, 'role', r)::text end, true);
  begin
    execute 'set local role ' || quote_ident(r);
    execute q into v;
    set constraints all immediate;
    set constraints all deferred;
    msg := 'ok:' || coalesce(v, '');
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

-- add_client as a signed-in actor. Fails loudly (for fixtures).
create function pg_temp.add_fix(actor text, nm text, dob date, line1 text, pc text, resp text)
returns uuid language plpgsql as $$
declare
  v      uuid;
  v_resp uuid := pg_temp.mid(resp);
begin
  perform set_config('request.jwt.claims',
    json_build_object('sub', pg_temp.u(actor), 'role', 'authenticated')::text, true);
  set local role authenticated;
  v := public.add_client(nm, null, dob, line1, null, 'Testborough', pc, null, null, v_resp);
  reset role;
  perform set_config('request.jwt.claims', '', true);
  return v;
end $$;

-- The add_client call, with fake defaults for every field but the responsible person.
create function pg_temp.addq(
  resp  uuid,
  name  text    default 'Echo Testclient',
  pref  text    default null,
  dob   date    default '1950-05-05',
  line1 text    default '9 Test Lane',
  line2 text    default null,
  town  text    default 'Testville',
  pc    text    default 'ZZ9 9ZZ',
  lat   numeric default null,
  lng   numeric default null
) returns text language sql immutable as $$
  select format(
    'select public.add_client(%L, %L, %L::date, %L, %L, %L, %L, %L::numeric, %L::numeric, %L::uuid)::text',
    name, pref, dob, line1, line2, town, pc, lat, lng, resp)
$$;

-- The update_client_details call: the client's current details with some
-- fields changed, like a form sent back with a few boxes edited. send_as
-- sends the same form for another client id.
create function pg_temp.updq(k uuid, ch jsonb default '{}', send_as uuid default null)
returns text language sql as $$
  select format(
    'select ''done'' from public.update_client_details(%L, %L, %L, %L::date, %L, %L, %L, %L, %L::numeric, %L::numeric)',
    coalesce(send_as, k), j->>'display_name', j->>'preferred_name', j->>'date_of_birth',
    j->>'address_line1', j->>'address_line2', j->>'town', j->>'postcode',
    j->>'latitude', j->>'longitude')
    from (select coalesce((select to_jsonb(c) from public.clients c where c.id = k), '{}'::jsonb)
                 || ch as j) s
$$;

create function pg_temp.statq(k uuid, s text) returns text language sql immutable as $$
  select format('select ''done'' from public.set_client_status(%L, %L)', k, s)
$$;

create function pg_temp.respq(k uuid, r uuid) returns text language sql immutable as $$
  select format('select ''done'' from public.change_client_responsible(%L, %L::uuid)', k, r)
$$;

create function pg_temp.eraseq(k uuid, ref text) returns text language sql immutable as $$
  select format('select ''done'' from private.erase_client(%L, %L)', k, ref)
$$;

-- Every audit event written after a given id, oldest first.
create function pg_temp.ev(since bigint) returns jsonb language sql stable as $$
  select coalesce(jsonb_agg(jsonb_build_object(
           'source', e.source, 'actor', e.actor_membership_id, 'action', e.action,
           'subject_type', e.subject_type, 'subject_id', e.subject_id,
           'details', e.details) order by e.id), '[]'::jsonb)
    from public.audit_events e where e.id > since
$$;

-- One expected event, in the same shape as ev().
create function pg_temp.e(src text, actor uuid, act text, sid uuid, det jsonb)
returns jsonb language sql immutable as $$
  select jsonb_build_object('source', src, 'actor', actor, 'action', act,
                            'subject_type', 'client', 'subject_id', sid, 'details', det)
$$;

-- What each call returned and which events it wrote.
create temp table runs (label text primary key, result text, events jsonb);

-- Note the newest event, run the call, store its result and the new events.
create function pg_temp.act(label text, r text, uid uuid, q text) returns void
language plpgsql as $$
declare v_mark bigint; v_res text;
begin
  select coalesce(max(e.id), 0) into v_mark from public.audit_events e;
  v_res := pg_temp.run_as(r, uid, q);
  insert into pg_temp.runs values (label, v_res, pg_temp.ev(v_mark));
end $$;

-- The same, as a signed-in actor.
create function pg_temp.act_as(label text, actor text, q text) returns void
language sql as $$
  select pg_temp.act(label, 'authenticated', pg_temp.u(actor), q)
$$;

-- Store a fact about the data at this moment (as postgres), for a later check.
create function pg_temp.snap(label text, q text) returns void
language plpgsql as $$
declare v text;
begin
  execute q into v;
  insert into pg_temp.runs values (label, v, null);
end $$;

-- A stored run, and the expected one, as {result, events}.
create function pg_temp.got(label text) returns jsonb language sql stable as $$
  select jsonb_build_object('result', r.result, 'events', r.events)
    from pg_temp.runs r where r.label = got.label
$$;
create function pg_temp.want(result text, events jsonb) returns jsonb
language sql immutable as $$
  select jsonb_build_object('result', result, 'events', events)
$$;
-- A refused call: this message, and no event.
create function pg_temp.refused(msg text) returns jsonb language sql immutable as $$
  select jsonb_build_object('result', 'error:' || msg, 'events', '[]'::jsonb)
$$;
-- The new client id returned by a stored add_client run.
create function pg_temp.rid(label text) returns uuid language sql stable as $$
  select case when r.result like 'ok:%' then substr(r.result, 4)::uuid end
    from pg_temp.runs r where r.label = rid.label
$$;

-- ===== Fake data =====
-- Agency A: owner a manages admin p and managers b and c.
--   b manages coordinators b1, b2 (deactivated) and b3; b1 manages carer b1k.
--   c manages coordinators c1 and c2 (deactivated); c1 manages carer c1k.
-- Agency X: owner x manages coordinator x1.
-- nomember has a login but no membership.
-- Clients (every name ends in "Testclient", every address in "Lane", every
-- postcode starts with "ZZ", so K03 can show none of them reaches an event):
--   Alpha (responsible b1), Bravo (b), Charlie (c1), Delta (b1, discharged,
--   for erasure) in Agency A; Xray (x1) in Agency X.
insert into auth.users (id, email)
select pg_temp.u(n), n || '@test.local'
  from unnest(array['a', 'p', 'b', 'c', 'b1', 'b2', 'b3', 'b1k', 'c1', 'c2', 'c1k',
                    'x', 'x1', 'nomember']) n;

insert into public.agencies (id, name, country_code, time_zone) values
  (pg_temp.u('agencyA'), 'Agency A', 'GB', 'Europe/London'),
  (pg_temp.u('agencyX'), 'Agency X', 'GB', 'Europe/London');

do $$
begin
  perform private.create_owner(pg_temp.u('agencyA'), pg_temp.u('a'), 'A');
  perform pg_temp.add_as('a', 'p', 'admin', 'P');
  perform pg_temp.add_as('a', 'b', 'registered_manager', 'B');
  perform pg_temp.add_as('a', 'c', 'registered_manager', 'C');
  perform pg_temp.add_as('b', 'b1', 'coordinator', 'B1');
  perform pg_temp.add_as('b', 'b2', 'coordinator', 'B2');
  perform pg_temp.add_as('b', 'b3', 'coordinator', 'B3');
  perform pg_temp.add_as('b1', 'b1k', 'carer', 'B1K');
  perform pg_temp.add_as('c', 'c1', 'coordinator', 'C1');
  perform pg_temp.add_as('c', 'c2', 'coordinator', 'C2');
  perform pg_temp.add_as('c1', 'c1k', 'carer', 'C1K');
  perform private.create_owner(pg_temp.u('agencyX'), pg_temp.u('x'), 'X');
  perform pg_temp.add_as('x', 'x1', 'coordinator', 'X1');

  perform pg_temp.add_fix('b1', 'Alpha Testclient', '1931-02-03', '1 Quill Lane', 'ZZ1 1AA', 'b1');
  perform pg_temp.add_fix('b', 'Bravo Testclient', '1935-03-04', '2 Quill Lane', 'ZZ2 2BB', 'b');
  perform pg_temp.add_fix('c', 'Charlie Testclient', '1940-04-05', '3 Quill Lane', 'ZZ3 3CC', 'c1');
  perform pg_temp.add_fix('b', 'Delta Testclient', '1928-08-08', '4 Ember Lane', 'ZZ4 4DD', 'b1');
  perform pg_temp.add_fix('x', 'Xray Testclient', '1945-06-07', '5 Quill Lane', 'ZZ5 5XX', 'x1');
end $$;

-- Operator path: b2 and c2 are deactivated (no reports, no clients); Delta is discharged.
update public.memberships set status = 'deactivated', deactivated_at = now()
 where user_id in (pg_temp.u('b2'), pg_temp.u('c2'));
update public.clients set status = 'discharged' where id = pg_temp.cid('Delta');

-- Run every pending deferred check once now, so the calls below start clean.
set constraints all immediate;
set constraints all deferred;

-- ===== The calls, in order (each stores its result and its events) =====
do $$
begin
  -- add_client
  perform pg_temp.act_as('A01', 'b1', pg_temp.addq(pg_temp.mid('b1'), pref => '   ', line2 => ''));
  perform pg_temp.snap('A02', format(
    $q$select (c.preferred_name is null and c.address_line2 is null and c.status = 'active'
               and c.responsible_member_id = %L and c.agency_id = %L)::text
         from public.clients c where c.id = %L$q$,
    pg_temp.mid('b1'), pg_temp.u('agencyA'), pg_temp.rid('A01')));
  perform pg_temp.act_as('A03', 'b', pg_temp.addq(pg_temp.mid('b1')));
  perform pg_temp.act_as('A04', 'a', pg_temp.addq(pg_temp.mid('c1')));
  perform pg_temp.act_as('A05', 'p', pg_temp.addq(pg_temp.mid('p')));
  perform pg_temp.act_as('A06', 'p', pg_temp.addq(pg_temp.mid('c1')));
  perform pg_temp.act_as('A07', 'b1k', pg_temp.addq(pg_temp.mid('b1')));
  perform pg_temp.act_as('A08', 'b1', pg_temp.addq(pg_temp.mid('b')));
  perform pg_temp.act_as('A09', 'b', pg_temp.addq(pg_temp.mid('c1')));
  perform pg_temp.act_as('A10', 'b', pg_temp.addq(pg_temp.mid('x1')));
  perform pg_temp.act_as('A11', 'b', pg_temp.addq(pg_temp.mid('b2')));
  perform pg_temp.act_as('A12', 'b', pg_temp.addq(pg_temp.mid('b1k')));
  perform pg_temp.act_as('A13', 'b', pg_temp.addq(null));
  perform pg_temp.act_as('A14', 'b', pg_temp.addq(pg_temp.mid('b1'), name => '  '));
  perform pg_temp.act_as('A15', 'b', pg_temp.addq(pg_temp.mid('b1'), dob => current_date + 1));
  perform pg_temp.act_as('A16', 'b', pg_temp.addq(pg_temp.mid('b1'), lat => 51.5));
  perform pg_temp.act_as('A17', 'b', pg_temp.addq(pg_temp.mid('b1'), lat => 95, lng => 0));
  perform pg_temp.act_as('A18', 'b', pg_temp.addq(pg_temp.mid('b1'), pc => 'ZZ9 9ZZ ZZ9 9'));

  -- update_client_details (Alpha, responsible b1)
  perform pg_temp.act_as('U01', 'b1', pg_temp.updq(pg_temp.cid('Alpha'),
    '{"address_line1": "11 Quill Lane", "postcode": "ZZ1 1AB"}'));
  perform pg_temp.snap('U02', format(
    'select c.address_line1 || ''|'' || c.postcode from public.clients c where c.id = %L',
    pg_temp.cid('Alpha')));
  perform pg_temp.act_as('U03', 'b', pg_temp.updq(pg_temp.cid('Alpha'), '{"town": "Newtestborough"}'));
  perform pg_temp.act_as('U04', 'a', pg_temp.updq(pg_temp.cid('Alpha'),
    '{"latitude": 51.5, "longitude": -0.12}'));
  perform pg_temp.snap('U05before', format(
    'select c.ctid::text from public.clients c where c.id = %L', pg_temp.cid('Alpha')));
  perform pg_temp.act_as('U05', 'b1', pg_temp.updq(pg_temp.cid('Alpha'),
    '{"latitude": 51.5000001, "longitude": -0.1200004}'));
  perform pg_temp.act_as('U06', 'b1', pg_temp.updq(pg_temp.cid('Alpha')));
  perform pg_temp.snap('U06after', format(
    'select c.ctid::text from public.clients c where c.id = %L', pg_temp.cid('Alpha')));
  perform pg_temp.act_as('U07', 'b1', pg_temp.updq(pg_temp.cid('Alpha'), '{"preferred_name": "Alf"}'));
  perform pg_temp.act_as('U08', 'b1', pg_temp.updq(pg_temp.cid('Alpha'), '{"preferred_name": "   "}'));
  perform pg_temp.snap('U09', format(
    'select (c.preferred_name is null)::text from public.clients c where c.id = %L',
    pg_temp.cid('Alpha')));
  perform pg_temp.act_as('U10', 'c', pg_temp.updq(pg_temp.cid('Alpha'), '{"town": "Nope"}'));
  perform pg_temp.act_as('U11', 'b3', pg_temp.updq(pg_temp.cid('Alpha'), '{"town": "Nope"}'));
  perform pg_temp.act_as('U12', 'b1k', pg_temp.updq(pg_temp.cid('Alpha'), '{"town": "Nope"}'));
  perform pg_temp.act_as('U13', 'a', pg_temp.updq(pg_temp.cid('Alpha'), '{"town": "Nope"}',
    pg_temp.u('noclient')));
  perform pg_temp.act_as('U14', 'a', pg_temp.updq(pg_temp.cid('Xray'), '{"town": "Nope"}'));
  perform pg_temp.act_as('U15', 'b1', pg_temp.updq(pg_temp.cid('Alpha'), '{"display_name": "  "}'));

  -- set_client_status (Bravo, responsible b)
  perform pg_temp.act_as('S01', 'b', pg_temp.statq(pg_temp.cid('Bravo'), 'on_hold'));
  perform pg_temp.act_as('S02a', 'b', pg_temp.statq(pg_temp.cid('Bravo'), 'discharged'));
  perform pg_temp.act_as('S02b', 'b', pg_temp.statq(pg_temp.cid('Bravo'), 'active'));
  perform pg_temp.act_as('S02c', 'b', pg_temp.statq(pg_temp.cid('Bravo'), 'discharged'));
  perform pg_temp.act_as('S02d', 'b', pg_temp.statq(pg_temp.cid('Bravo'), 'on_hold'));
  perform pg_temp.act_as('S02e', 'b', pg_temp.statq(pg_temp.cid('Bravo'), 'active'));
  perform pg_temp.snap('S02s', format(
    'select c.status from public.clients c where c.id = %L', pg_temp.cid('Bravo')));
  perform pg_temp.act_as('S03', 'b', pg_temp.statq(pg_temp.cid('Bravo'), 'active'));
  perform pg_temp.act_as('S04', 'b', pg_temp.statq(pg_temp.cid('Bravo'), 'closed'));
  perform pg_temp.act_as('S05', 'c1', pg_temp.statq(pg_temp.cid('Bravo'), 'on_hold'));
  perform pg_temp.act_as('S06', 'b1', pg_temp.statq(pg_temp.cid('Bravo'), 'on_hold'));
  perform pg_temp.act_as('S07', 'a', pg_temp.statq(pg_temp.cid('Bravo'), 'on_hold'));

  -- change_client_responsible (Charlie, responsible c1)
  perform pg_temp.act_as('R01', 'c', pg_temp.respq(pg_temp.cid('Charlie'), pg_temp.mid('c')));
  perform pg_temp.act_as('R02', 'c', pg_temp.respq(pg_temp.cid('Charlie'), pg_temp.mid('c1')));
  perform pg_temp.act_as('R03', 'b', pg_temp.respq(pg_temp.cid('Charlie'), pg_temp.mid('b1')));
  perform pg_temp.act_as('R04', 'c', pg_temp.respq(pg_temp.cid('Charlie'), pg_temp.mid('b1')));
  perform pg_temp.act_as('R05', 'c', pg_temp.respq(pg_temp.cid('Charlie'), pg_temp.mid('c1k')));
  perform pg_temp.act_as('R06', 'c', pg_temp.respq(pg_temp.cid('Charlie'), pg_temp.mid('c2')));
  perform pg_temp.act_as('R07', 'c', pg_temp.respq(pg_temp.cid('Charlie'), pg_temp.mid('c1')));
  perform pg_temp.act_as('R08', 'c', pg_temp.respq(pg_temp.cid('Charlie'), pg_temp.mid('x1')));
  perform pg_temp.act_as('R09', 'c', pg_temp.respq(pg_temp.cid('Charlie'), null));
  perform pg_temp.act_as('R10', 'b1', pg_temp.respq(pg_temp.rid('A01'), pg_temp.mid('b3')));
  perform pg_temp.act_as('R11', 'a', pg_temp.respq(pg_temp.cid('Alpha'), pg_temp.mid('c1')));
  perform pg_temp.act_as('R12', 'c1', pg_temp.updq(pg_temp.cid('Alpha'), '{"town": "Othertestborough"}'));
  perform pg_temp.act_as('R13', 'b1', pg_temp.updq(pg_temp.cid('Alpha'), '{"town": "Nope"}'));

  -- Stale and unknown callers
  perform pg_temp.act_as('F01', 'b2', pg_temp.addq(pg_temp.mid('b1')));
  perform pg_temp.act_as('F02', 'b2', pg_temp.updq(pg_temp.rid('A03'), '{"town": "Nope"}'));
  perform pg_temp.act_as('F03', 'b2', pg_temp.statq(pg_temp.rid('A03'), 'on_hold'));
  perform pg_temp.act_as('F04', 'b2', pg_temp.respq(pg_temp.rid('A03'), pg_temp.mid('b')));
  perform pg_temp.act_as('F05', 'nomember', pg_temp.addq(pg_temp.mid('b1')));

  -- erase_client (Delta is discharged; Charlie is active)
  perform pg_temp.act_as('E01', 'a', pg_temp.eraseq(pg_temp.cid('Delta'), 'ERASE-2027-001'));
  perform pg_temp.act('E02', 'anon', null, pg_temp.eraseq(pg_temp.cid('Delta'), 'ERASE-2027-001'));
  perform pg_temp.act('E03', 'service_role', null, pg_temp.eraseq(pg_temp.u('noclient'), 'ERASE-2027-001'));
  perform pg_temp.act('E04', 'service_role', null, pg_temp.eraseq(pg_temp.cid('Charlie'), 'ERASE-2027-001'));
  perform pg_temp.act('E05', 'service_role', null, pg_temp.eraseq(pg_temp.cid('Delta'), 'erase-2027-001'));
  perform pg_temp.act('E06', 'service_role', null, pg_temp.eraseq(pg_temp.cid('Delta'), null));
  perform pg_temp.act('E07', 'service_role', null, pg_temp.eraseq(pg_temp.cid('Delta'), 'AB'));
  perform pg_temp.act('E08', 'service_role', null, pg_temp.eraseq(pg_temp.cid('Delta'), 'ERASE 2027 001'));
  perform pg_temp.snap('E09id', format('select %L::text', pg_temp.cid('Delta')));
  perform pg_temp.act('E09', 'service_role', null, pg_temp.eraseq(pg_temp.cid('Delta'), 'ERASE-2027-001'));
  perform pg_temp.snap('E10s', format('select count(*)::text from public.clients c where c.id = %L',
    (select r.result from pg_temp.runs r where r.label = 'E09id')));
  perform pg_temp.act('E13', 'service_role', null,
    pg_temp.eraseq((select r.result::uuid from pg_temp.runs r where r.label = 'E09id'), 'ERASE-2027-002'));

  -- An operator inserts a client by hand with the erased id (discharged);
  -- a delayed retry of the original erasure must not erase it.
  insert into public.clients (id, agency_id, display_name, date_of_birth, address_line1,
                              town, postcode, status, responsible_member_id)
  values ((select r.result::uuid from pg_temp.runs r where r.label = 'E09id'),
          pg_temp.u('agencyA'), 'Echo Testclient', '1950-05-05', '9 Test Lane',
          'Testville', 'ZZ9 9ZZ', 'discharged', pg_temp.mid('b'));
  perform pg_temp.act('E14', 'service_role', null,
    pg_temp.eraseq((select r.result::uuid from pg_temp.runs r where r.label = 'E09id'), 'ERASE-2027-001'));
  perform pg_temp.snap('E14s', format('select count(*)::text from public.clients c where c.id = %L',
    (select r.result from pg_temp.runs r where r.label = 'E09id')));
end $$;

-- ===== A01-A18: add_client =====
select is(pg_temp.got('A01'), pg_temp.want('ok:' || pg_temp.rid('A01'), jsonb_build_array(
  pg_temp.e('app', pg_temp.mid('b1'), 'client.added', pg_temp.rid('A01'),
    jsonb_build_object('responsible', pg_temp.mid('b1'), 'status', 'active')))),
  'A01 a coordinator adds a client for themselves; one client.added event with responsible and status');
select is(pg_temp.got('A02')->>'result', 'true',
  'A02 the new client is active, in the agency, and blank optional fields are saved as empty');
select is(pg_temp.got('A03'), pg_temp.want('ok:' || pg_temp.rid('A03'), jsonb_build_array(
  pg_temp.e('app', pg_temp.mid('b'), 'client.added', pg_temp.rid('A03'),
    jsonb_build_object('responsible', pg_temp.mid('b1'), 'status', 'active')))),
  'A03 a manager adds a client for a coordinator below them');
select is(pg_temp.got('A04'), pg_temp.want('ok:' || pg_temp.rid('A04'), jsonb_build_array(
  pg_temp.e('app', pg_temp.mid('a'), 'client.added', pg_temp.rid('A04'),
    jsonb_build_object('responsible', pg_temp.mid('c1'), 'status', 'active')))),
  'A04 the owner adds a client for a coordinator two levels down');
select is(pg_temp.got('A05'), pg_temp.want('ok:' || pg_temp.rid('A05'), jsonb_build_array(
  pg_temp.e('app', pg_temp.mid('p'), 'client.added', pg_temp.rid('A05'),
    jsonb_build_object('responsible', pg_temp.mid('p'), 'status', 'active')))),
  'A05 an admin adds a client for themselves');
select is(pg_temp.got('A06'), pg_temp.refused('That person is not in your branch'),
  'A06 an admin cannot name someone outside their own branch');
select is(pg_temp.got('A07'), pg_temp.refused('Your role cannot add clients'),
  'A07 a carer cannot add a client');
select is(pg_temp.got('A08'), pg_temp.refused('That person is not in your branch'),
  'A08 a coordinator cannot name their own manager');
select is(pg_temp.got('A09'), pg_temp.refused('That person is not in your branch'),
  'A09 a manager cannot name a coordinator of the sibling branch');
select is(pg_temp.got('A10'), pg_temp.refused('That person is not in your branch'),
  'A10 nobody can name a member of another agency');
select is(pg_temp.got('A11'),
  pg_temp.refused('That person is not active, so they cannot be responsible for a client'),
  'A11 a deactivated member cannot be named');
select is(pg_temp.got('A12'), pg_temp.refused('A carer cannot be responsible for a client'),
  'A12 a carer cannot be named');
select is(pg_temp.got('A13'), pg_temp.refused('A responsible person is required'),
  'A13 a responsible person is required');
select is(pg_temp.got('A14'), pg_temp.refused('A name is required'),
  'A14 a blank name is refused with a plain message');
select is(pg_temp.got('A15'), pg_temp.refused('A date of birth cannot be in the future'),
  'A15 a future date of birth is refused with a plain message');
select is(pg_temp.got('A16'), pg_temp.refused('Give both latitude and longitude, or neither'),
  'A16 a latitude without a longitude is refused with a plain message');
select is(pg_temp.got('A17'), pg_temp.refused('Latitude must be between -90 and 90'),
  'A17 an out-of-range latitude is refused with a plain message');
select is(pg_temp.got('A18'), pg_temp.refused('A postcode can be at most 12 characters'),
  'A18 an over-long postcode is refused with a plain message');

-- ===== U01-U15: update_client_details =====
select is(pg_temp.got('U01'), pg_temp.want('ok:done', jsonb_build_array(
  pg_temp.e('app', pg_temp.mid('b1'), 'client.updated', pg_temp.cid('Alpha'),
    jsonb_build_object('fields', jsonb_build_array('address_line1', 'postcode'))))),
  'U01 the responsible coordinator updates the address; only the changed columns are listed');
select is(pg_temp.got('U02')->>'result', '11 Quill Lane|ZZ1 1AB',
  'U02 the new values are stored');
select is(pg_temp.got('U03'), pg_temp.want('ok:done', jsonb_build_array(
  pg_temp.e('app', pg_temp.mid('b'), 'client.updated', pg_temp.cid('Alpha'),
    jsonb_build_object('fields', jsonb_build_array('town'))))),
  'U03 the responsible person''s manager can update the client');
select is(pg_temp.got('U04'), pg_temp.want('ok:done', jsonb_build_array(
  pg_temp.e('app', pg_temp.mid('a'), 'client.updated', pg_temp.cid('Alpha'),
    jsonb_build_object('fields', jsonb_build_array('latitude', 'longitude'))))),
  'U04 the owner can set the location');
select is(pg_temp.got('U05'), pg_temp.want('ok:done', '[]'::jsonb),
  'U05 resending the same point (equal to 6 decimal places) is not a change: no event');
select is(pg_temp.got('U06'), pg_temp.want('ok:done', '[]'::jsonb),
  'U06 an update that changes nothing writes no event');
select is(pg_temp.got('U06after')->>'result', pg_temp.got('U05before')->>'result',
  'U06 ... and does not touch the row');
select is(pg_temp.got('U07'), pg_temp.want('ok:done', jsonb_build_array(
  pg_temp.e('app', pg_temp.mid('b1'), 'client.updated', pg_temp.cid('Alpha'),
    jsonb_build_object('fields', jsonb_build_array('preferred_name'))))),
  'U07 setting a preferred name lists the column, not the value');
select is(pg_temp.got('U08'), pg_temp.want('ok:done', jsonb_build_array(
  pg_temp.e('app', pg_temp.mid('b1'), 'client.updated', pg_temp.cid('Alpha'),
    jsonb_build_object('fields', jsonb_build_array('preferred_name'))))),
  'U08 sending a blank preferred name clears it');
select is(pg_temp.got('U09')->>'result', 'true',
  'U09 ... and it is stored as empty');
select is(pg_temp.got('U10'), pg_temp.refused('You cannot change this client'),
  'U10 the sibling branch''s manager cannot update the client');
select is(pg_temp.got('U11'), pg_temp.refused('You cannot change this client'),
  'U11 a sibling coordinator cannot update the client');
select is(pg_temp.got('U12'), pg_temp.refused('You cannot change this client'),
  'U12 a carer cannot update a client');
select is(pg_temp.got('U13'), pg_temp.refused('You cannot change this client'),
  'U13 an unknown client gives the generic error');
select is(pg_temp.got('U14'), pg_temp.refused('You cannot change this client'),
  'U14 another agency''s client gives the generic error, even for an owner');
select is(pg_temp.got('U15'), pg_temp.refused('A name is required'),
  'U15 a blank name is refused');

-- ===== S01-S07: set_client_status =====
select is(pg_temp.got('S01'), pg_temp.want('ok:done', jsonb_build_array(
  pg_temp.e('app', pg_temp.mid('b'), 'client.status_changed', pg_temp.cid('Bravo'),
    jsonb_build_object('from_status', 'active', 'to_status', 'on_hold')))),
  'S01 the responsible manager puts a client on hold; one event with from_status and to_status');
-- Each event's from_status is read from the stored row, so the chain shows
-- that every status was really saved.
select is((select string_agg(r.result || '/' || jsonb_array_length(r.events) || '/'
                             || (r.events->0->'details'->>'from_status') || '>'
                             || (r.events->0->'details'->>'to_status'), ',' order by r.label)
             from pg_temp.runs r where r.label ~ '^S02[a-e]$')
          || ' ' || (pg_temp.got('S02s')->>'result'),
  'ok:done/1/on_hold>discharged,ok:done/1/discharged>active,ok:done/1/active>discharged,'
  || 'ok:done/1/discharged>on_hold,ok:done/1/on_hold>active active',
  'S02 every other move works and is stored, discharged back to active and to on_hold included, one event each');
select is(pg_temp.got('S03'), pg_temp.refused('This client already has that status'),
  'S03 setting the same status is refused');
select is(pg_temp.got('S04'), pg_temp.refused('Unknown status'),
  'S04 an unknown status is refused');
select is(pg_temp.got('S05'), pg_temp.refused('You cannot change this client'),
  'S05 a coordinator of another branch cannot change the status');
select is(pg_temp.got('S06'), pg_temp.refused('You cannot change this client'),
  'S06 a coordinator below the responsible manager cannot change the status');
select is(pg_temp.got('S07'), pg_temp.want('ok:done', jsonb_build_array(
  pg_temp.e('app', pg_temp.mid('a'), 'client.status_changed', pg_temp.cid('Bravo'),
    jsonb_build_object('from_status', 'active', 'to_status', 'on_hold')))),
  'S07 the owner, above the responsible manager, can change the status');

-- ===== R01-R13: change_client_responsible =====
select is(pg_temp.got('R01'), pg_temp.want('ok:done', jsonb_build_array(
  pg_temp.e('app', pg_temp.mid('c'), 'client.responsible_changed', pg_temp.cid('Charlie'),
    jsonb_build_object('from_responsible', pg_temp.mid('c1'), 'to_responsible', pg_temp.mid('c'))))),
  'R01 a manager takes a client over from their coordinator; one event with from and to');
select is(pg_temp.got('R02'), pg_temp.want('ok:done', jsonb_build_array(
  pg_temp.e('app', pg_temp.mid('c'), 'client.responsible_changed', pg_temp.cid('Charlie'),
    jsonb_build_object('from_responsible', pg_temp.mid('c'), 'to_responsible', pg_temp.mid('c1'))))),
  'R02 ... and hands it back');
select is(pg_temp.got('R03'), pg_temp.refused('You cannot change this client'),
  'R03 a manager cannot move a client whose responsible person is outside their branch');
select is(pg_temp.got('R04'), pg_temp.refused('That person is not in your branch'),
  'R04 the new responsible person must be in the caller''s branch');
select is(pg_temp.got('R05'), pg_temp.refused('A carer cannot be responsible for a client'),
  'R05 a carer cannot become responsible');
select is(pg_temp.got('R06'),
  pg_temp.refused('That person is not active, so they cannot be responsible for a client'),
  'R06 a deactivated member cannot become responsible');
select is(pg_temp.got('R07'), pg_temp.refused('This client already has that responsible person'),
  'R07 the same person is refused');
select is(pg_temp.got('R08'), pg_temp.refused('That person is not in your branch'),
  'R08 a member of another agency cannot become responsible');
select is(pg_temp.got('R09'), pg_temp.refused('A responsible person is required'),
  'R09 a new responsible person is required');
select is(pg_temp.got('R10'), pg_temp.refused('That person is not in your branch'),
  'R10 a coordinator cannot hand a client to a sibling coordinator');
select is(pg_temp.got('R11'), pg_temp.want('ok:done', jsonb_build_array(
  pg_temp.e('app', pg_temp.mid('a'), 'client.responsible_changed', pg_temp.cid('Alpha'),
    jsonb_build_object('from_responsible', pg_temp.mid('b1'), 'to_responsible', pg_temp.mid('c1'))))),
  'R11 the owner moves a client between branches (both sides are below them)');
select is(pg_temp.got('R12'), pg_temp.want('ok:done', jsonb_build_array(
  pg_temp.e('app', pg_temp.mid('c1'), 'client.updated', pg_temp.cid('Alpha'),
    jsonb_build_object('fields', jsonb_build_array('town'))))),
  'R12 authority follows the responsible person: the new coordinator can update the client');
select is(pg_temp.got('R13'), pg_temp.refused('You cannot change this client'),
  'R13 ... and the old one no longer can');

-- ===== F01-F05: stale and unknown callers =====
select is(pg_temp.got('F01'), pg_temp.refused('Your access changed while this request was running'),
  'F01 a deactivated (stale) caller cannot add a client');
select is(pg_temp.got('F02'), pg_temp.refused('Your access changed while this request was running'),
  'F02 a deactivated (stale) caller cannot update a client');
select is(pg_temp.got('F03'), pg_temp.refused('Your access changed while this request was running'),
  'F03 a deactivated (stale) caller cannot change a status');
select is(pg_temp.got('F04'), pg_temp.refused('Your access changed while this request was running'),
  'F04 a deactivated (stale) caller cannot change a responsible person');
select is(pg_temp.got('F05'), pg_temp.refused('You are not a member of an agency'),
  'F05 a login with no membership cannot add a client');

-- ===== E01-E14: erasure =====
select ok(pg_temp.got('E01')->>'result' like 'error:permission denied%'
          and pg_temp.got('E01')->'events' = '[]'::jsonb,
  'E01 a signed-in user (the owner) cannot run erase_client');
select ok(pg_temp.got('E02')->>'result' like 'error:permission denied%'
          and pg_temp.got('E02')->'events' = '[]'::jsonb,
  'E02 anon cannot run erase_client');
select is(pg_temp.got('E03'), pg_temp.refused('No client exists with that id'),
  'E03 an unknown client is refused');
select is(pg_temp.got('E04'), pg_temp.refused('Only a discharged client can be erased'),
  'E04 a client who is not discharged is refused');
select is(pg_temp.got('E05'), pg_temp.refused('A request reference such as ERASE-2027-001 is required'),
  'E05 a lower-case reference is refused');
select is(pg_temp.got('E06'), pg_temp.refused('A request reference such as ERASE-2027-001 is required'),
  'E06 a missing reference is refused');
select is(pg_temp.got('E07'), pg_temp.refused('A request reference such as ERASE-2027-001 is required'),
  'E07 a reference shorter than 3 characters is refused');
select is(pg_temp.got('E08'), pg_temp.refused('A request reference such as ERASE-2027-001 is required'),
  'E08 a reference with spaces is refused');
select is(pg_temp.got('E09'), pg_temp.want('ok:done', jsonb_build_array(
  pg_temp.e('operator', null, 'client.erased', (pg_temp.got('E09id')->>'result')::uuid,
    jsonb_build_object('request_ref', 'ERASE-2027-001')))),
  'E09 the service role erases a discharged client; one client.erased event, operator, request_ref only');
select is(pg_temp.got('E10s')->>'result', '0',
  'E10 the client row is gone');
select is((select count(*)::int from public.audit_events e
            where e::text ilike any (array['%Delta Testclient%', '%4 Ember Lane%',
                                           '%ZZ4 4DD%', '%1928-08-08%'])), 0,
  'E11 no audit event anywhere holds the erased client''s name, address, postcode or date of birth');
select is((select string_agg(c.display_name, ',' order by c.display_name) from public.clients c
            where c.agency_id in (pg_temp.u('agencyA'), pg_temp.u('agencyX'))
              and c.display_name <> 'Echo Testclient'),
  'Alpha Testclient,Bravo Testclient,Charlie Testclient,Xray Testclient',
  'E12 the other clients of the agency and the other agency''s client are untouched');
select is(pg_temp.got('E13'), pg_temp.refused('No client exists with that id'),
  'E13 erasing the same client again is refused');
select is(pg_temp.got('E14')->>'result' || ' ' || (pg_temp.got('E14')->'events')::text
          || ' ' || (pg_temp.got('E14s')->>'result'),
  'error:This client id was already erased; it cannot be erased again [] 1',
  'E14 a client inserted by hand with an erased id cannot be erased by a retry; no event, the row stays');

-- ===== K01-K04: the catalogue (every client event of this file's agencies) =====
select is((
  select coalesce(string_agg(x.action || ':' || x.keys, '; '), '')
    from (select e.action,
                 coalesce((select string_agg(k, ',' order by k collate "C")
                             from jsonb_object_keys(e.details) k), '') as keys
            from public.audit_events e
           where e.agency_id in (pg_temp.u('agencyA'), pg_temp.u('agencyX'))
             and e.subject_type = 'client') x
   where (x.action, x.keys) not in (values
     ('client.added', 'responsible,status'),
     ('client.updated', 'fields'),
     ('client.status_changed', 'from_status,to_status'),
     ('client.responsible_changed', 'from_responsible,to_responsible'),
     ('client.erased', 'request_ref'))),
  '', 'K01 every client event has exactly the details keys its catalogue row lists');
select is((
  select string_agg(distinct e.action collate "C", ',' order by e.action collate "C")
    from public.audit_events e
   where e.agency_id in (pg_temp.u('agencyA'), pg_temp.u('agencyX'))
     and e.subject_type = 'client'),
  'client.added,client.erased,client.responsible_changed,client.status_changed,client.updated',
  'K02 all five client actions were written');
select is((
  select count(*)::int from public.audit_events e
   where e.agency_id in (pg_temp.u('agencyA'), pg_temp.u('agencyX'))
     and e.details::text ilike any (array['%testclient%', '%lane%', '%zz%', '%testborough%',
                                          '%testville%', '%quill%', '%alf%'])), 0,
  'K03 no event details contain a client''s name, preferred name, address, town or postcode');
select is((
  select count(*)::int
    from public.audit_events e
   cross join lateral jsonb_array_elements_text(e.details->'fields') f
   where e.agency_id = pg_temp.u('agencyA') and e.action = 'client.updated'
     and f not in ('display_name', 'preferred_name', 'date_of_birth', 'address_line1',
                   'address_line2', 'town', 'postcode', 'latitude', 'longitude')), 0,
  'K04 client.updated lists only column names');

-- ===== G01-G05: grants =====
create function pg_temp.lacking(r text, sigs text[], want boolean) returns text
language sql stable as $$
  select coalesce(string_agg(s, '; '), '') from unnest(sigs) s
   where has_function_privilege(r, s, 'execute') is distinct from want
$$;

select is(pg_temp.lacking('anon', array[
    'public.add_client(text, text, date, text, text, text, text, numeric, numeric, uuid)',
    'public.update_client_details(uuid, text, text, date, text, text, text, text, numeric, numeric)',
    'public.set_client_status(uuid, text)', 'public.change_client_responsible(uuid, uuid)',
    'private.erase_client(uuid, text)',
    'private.assert_client_fields(text, text, date, text, text, text, text, numeric, numeric)'],
    false), '',
  'G01 anon cannot call any client function');
select is(pg_temp.lacking('authenticated', array[
    'public.add_client(text, text, date, text, text, text, text, numeric, numeric, uuid)',
    'public.update_client_details(uuid, text, text, date, text, text, text, text, numeric, numeric)',
    'public.set_client_status(uuid, text)', 'public.change_client_responsible(uuid, uuid)'],
    true), '',
  'G02 signed-in users can call the four app functions');
select is(pg_temp.lacking('authenticated', array[
    'private.erase_client(uuid, text)',
    'private.assert_client_fields(text, text, date, text, text, text, text, numeric, numeric)'],
    false), '',
  'G03 signed-in users cannot call erase_client or the field helper');
select is(pg_temp.lacking('service_role', array['private.erase_client(uuid, text)'], true), '',
  'G04 the service role can call erase_client');
select ok(pg_temp.run_as('anon', null, pg_temp.addq(pg_temp.mid('b1'))) like 'error:permission denied%',
  'G05 anon calling add_client is refused');

select * from finish();
rollback;
