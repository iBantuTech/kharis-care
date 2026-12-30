-- Task 19a: read_client (migration 39): one client's details and usual tasks for
-- a manager, with exactly one log row for each call.
-- Rules: backend/docs/manager-reads.md. Fake data only. Everything rolls back.
begin;
create extension if not exists pgtap with schema extensions;
select plan(24);

-- ===== Temporary helpers (they disappear when the test ends) =====
-- Fake, deterministic ids from a short name.
create function pg_temp.u(n text) returns uuid language sql immutable as $$
  select md5('kharis-read-client-' || n)::uuid
$$;

-- Membership id of a fake user.
create function pg_temp.mid(n text) returns uuid language sql stable as $$
  select m.id from public.memberships m where m.user_id = pg_temp.u(n)
$$;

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

-- What each call gave: the answer or the error, and the log rows it added.
create table pg_temp.calls (
  k       text primary key,
  answer  jsonb,
  err     text,
  logged  bigint,
  log_row jsonb
);

-- Call a read function once as somebody and remember the outcome under a name.
-- who: a fake user, 'anon', or 'nobody' (signed out, but not anon).
-- how: 'normal'; 'read only' (inside a read-only transaction); or 'broken log'
-- (the log refuses every view). The last two are undone straight away.
create function pg_temp.call(p_k text, who text, q text, how text default 'normal') returns void
language plpgsql as $$
declare
  r      text := case when who = 'anon' then 'anon' else 'authenticated' end;
  before bigint := (select coalesce(max(e.id), 0) from public.audit_events e);
  v      jsonb;
  msg    text;
begin
  perform set_config('request.jwt.claims',
    case when who in ('anon', 'nobody') then json_build_object('role', r)::text
         else json_build_object('sub', pg_temp.u(who), 'role', r)::text end, true);
  begin
    if how = 'broken log' then
      alter table public.audit_events add constraint kharis_broken_log
        check (action not like '%.viewed') not valid;
    elsif how = 'read only' then
      perform set_config('transaction_read_only', 'on', true);
    end if;
    execute 'set local role ' || quote_ident(r);
    execute 'select ' || q into v;
    if how <> 'normal' then
      raise exception 'IT RETURNED DATA';
    end if;
  exception when others then
    msg := sqlerrm;
    v := null;
  end;
  reset role;
  perform set_config('request.jwt.claims', '', true);
  insert into pg_temp.calls
  select p_k, v, msg, count(*),
         (jsonb_agg(jsonb_build_object('source', e.source, 'actor', e.actor_membership_id,
            'action', e.action, 'subject_type', e.subject_type, 'subject_id', e.subject_id,
            'details', e.details)) -> 0)
    from public.audit_events e where e.id > before;
end $$;

-- The answer of a call; and, for a refused one, its words and its log rows.
create function pg_temp.answer(p_k text) returns jsonb language sql stable as $$
  select c.answer from pg_temp.calls c where c.k = p_k
$$;
create function pg_temp.refused(p_k text) returns text language sql stable as $$
  select coalesce(c.err, 'IT RETURNED DATA') || ' / ' || c.logged || ' logged' from pg_temp.calls c where c.k = p_k
$$;
-- How many log rows a call added, and the row.
create function pg_temp.logged(p_k text) returns jsonb language sql stable as $$
  select jsonb_build_object('rows', c.logged, 'row', c.log_row) from pg_temp.calls c where c.k = p_k
$$;
-- The log a view must leave: one row, by this person, with exactly these keys.
create function pg_temp.one_log(who text, action text, subject_type text, subject_id uuid, details jsonb)
returns jsonb language sql stable as $$
  select jsonb_build_object('rows', 1, 'row', jsonb_build_object('source', 'app',
    'actor', pg_temp.mid(who), 'action', action, 'subject_type', subject_type,
    'subject_id', subject_id, 'details', details))
$$;
-- The keys of a json object, in order.
create function pg_temp.keys(j jsonb) returns text language sql immutable as $$
  select string_agg(x, ', ' order by x collate "C") from jsonb_object_keys(j) x
$$;

-- ===== Fake data =====
-- Agency A: owner a manages admin p and manager m; m manages coordinators k, k2,
-- kd (deactivated) and ki (invited); k manages carer c1; k2 manages carer c2.
-- Agency B: owner b. ps is platform staff.
-- Client A1 (responsible k) has three usual tasks, one of them stopped; A2 (k2) is
-- discharged and has none; B1 is in Agency B.
insert into auth.users (id, email)
select pg_temp.u(n), n || '@test.local'
  from unnest(array['a', 'p', 'm', 'k', 'k2', 'kd', 'ki', 'c1', 'c2', 'b', 'ps']) n;
insert into private.platform_staff (user_id) values (pg_temp.u('ps'));
insert into public.agencies (id, name, country_code, time_zone) values
  (pg_temp.u('agencyA'), 'Agency A', 'GB', 'Europe/London'),
  (pg_temp.u('agencyB'), 'Agency B', 'GB', 'Pacific/Auckland');

do $$
begin
  perform private.create_owner(pg_temp.u('agencyA'), pg_temp.u('a'), 'Owner A');
  perform private.create_owner(pg_temp.u('agencyB'), pg_temp.u('b'), 'Owner B');
  perform pg_temp.do_as('a', format('select public.add_member(%L, %L, %L)', pg_temp.u('p'), 'admin', 'Admin A'));
  perform pg_temp.do_as('a', format('select public.add_member(%L, %L, %L)', pg_temp.u('m'), 'registered_manager', 'Manager A'));
  perform pg_temp.do_as('m', format('select public.add_member(%L, %L, %L)', pg_temp.u('k'), 'coordinator', 'Coord One'));
  perform pg_temp.do_as('m', format('select public.add_member(%L, %L, %L)', pg_temp.u('k2'), 'coordinator', 'Coord Two'));
  perform pg_temp.do_as('m', format('select public.add_member(%L, %L, %L)', pg_temp.u('kd'), 'coordinator', 'Coord Gone'));
  perform pg_temp.do_as('m', format('select public.add_member(%L, %L, %L)', pg_temp.u('ki'), 'coordinator', 'Coord Invited'));
  perform pg_temp.do_as('k', format('select public.add_member(%L, %L, %L)', pg_temp.u('c1'), 'carer', 'Carer One'));
  perform pg_temp.do_as('k2', format('select public.add_member(%L, %L, %L)', pg_temp.u('c2'), 'carer', 'Carer Two'));
  perform pg_temp.do_as('m', format('select public.deactivate_member(%L)', pg_temp.mid('kd')));
  -- Nothing makes an invited member yet (the invite flow comes later).
  update public.memberships set status = 'invited' where id = pg_temp.mid('ki');
end $$;
insert into public.clients (id, agency_id, display_name, preferred_name, date_of_birth, address_line1, address_line2,
                            town, postcode, latitude, longitude, status, responsible_member_id, created_at, updated_at)
select pg_temp.u(x.n), pg_temp.u('agency' || x.p), x.name, x.preferred, '1933-03-03', '9 Quillfeather Lane', x.line2,
       'Quillfeather', 'ZZ9 9ZZ', x.lat, x.lon, x.status, pg_temp.mid(x.resp), '2027-01-01 08:00+00', '2027-01-02 08:00+00'
  from (values ('A1', 'A', 'Zebrina One', 'Zeb', 'Flat 2', 51.123456, -0.123456, 'active', 'k'),
               ('A2', 'A', 'Zebrina Two', null, null, null, null, 'discharged', 'k2'),
               ('B1', 'B', 'Zebrina Bee', null, null, null, null, 'active', 'b'))
       x(n, p, name, preferred, line2, lat, lon, status, resp);
insert into public.client_tasks (id, agency_id, client_id, label, area, sort_order, created_by, created_at,
                                 retired_at, retired_by) values
  (pg_temp.u('t1'), pg_temp.u('agencyA'), pg_temp.u('A1'), 'Marmalade toast', 'eating_drinking', 2, pg_temp.mid('k'),
   '2027-01-01 08:00+00', null, null),
  (pg_temp.u('t2'), pg_temp.u('agencyA'), pg_temp.u('A1'), 'Marmalade bath', 'personal_cleansing_dressing', 1,
   pg_temp.mid('k'), '2027-01-01 08:00+00', '2027-01-05 08:00+00', pg_temp.mid('m')),
  (pg_temp.u('t3'), pg_temp.u('agencyA'), pg_temp.u('A1'), 'Marmalade bins', 'other', 2, pg_temp.mid('k'),
   '2027-01-01 08:00+00', null, null);

select is(
  (select count(*) from public.clients where agency_id = pg_temp.u('agencyA'))::text || ' '
  || (select count(*) from public.client_tasks where agency_id = pg_temp.u('agencyA')),
  '2 3',
  'S01 (setup) the fake data is there: this must pass even before migration 39');

-- ===== R01-R05: what a client shows =====
select pg_temp.call('one', 'k', format('public.read_client(%L)', pg_temp.u('A1')));
select pg_temp.call('one owner', 'a', format('public.read_client(%L)', pg_temp.u('A1')));
select pg_temp.call('one admin', 'p', format('public.read_client(%L)', pg_temp.u('A1')));
select pg_temp.call('one manager', 'm', format('public.read_client(%L)', pg_temp.u('A1')));
select pg_temp.call('one other branch', 'k2', format('public.read_client(%L)', pg_temp.u('A1')));
select pg_temp.call('two', 'k', format('public.read_client(%L)', pg_temp.u('A2')));

select is(pg_temp.keys(pg_temp.answer('one')), 'client, tasks', 'R01 the answer has exactly these two parts');
select is(pg_temp.answer('one') -> 'client',
  jsonb_build_object('id', pg_temp.u('A1'), 'agency_id', pg_temp.u('agencyA'), 'display_name', 'Zebrina One',
    'preferred_name', 'Zeb', 'date_of_birth', '1933-03-03', 'address_line1', '9 Quillfeather Lane',
    'address_line2', 'Flat 2', 'town', 'Quillfeather', 'postcode', 'ZZ9 9ZZ', 'latitude', 51.123456,
    'longitude', -0.123456, 'status', 'active', 'responsible_member_id', pg_temp.mid('k'),
    'responsible_name', 'Coord One', 'created_at', '2027-01-01 08:00+00'::timestamptz,
    'updated_at', '2027-01-02 08:00+00'::timestamptz),
  'R02 the client: the 15 columns a manager could always read, and the responsible person''s name');
select is((select string_agg(t.v ->> 'label', ', ' order by t.o)
             from jsonb_array_elements(pg_temp.answer('one') -> 'tasks') with ordinality t(v, o)),
  'Marmalade bath, Marmalade bins, Marmalade toast',
  'R03 every usual task in the planned order (then by label), the stopped one included');
select is(pg_temp.answer('one') -> 'tasks' -> 0,
  jsonb_build_object('id', pg_temp.u('t2'), 'agency_id', pg_temp.u('agencyA'), 'client_id', pg_temp.u('A1'),
    'label', 'Marmalade bath', 'area', 'personal_cleansing_dressing', 'sort_order', 1, 'created_by', pg_temp.mid('k'),
    'created_at', '2027-01-01 08:00+00'::timestamptz, 'retired_at', '2027-01-05 08:00+00'::timestamptz,
    'retired_by', pg_temp.mid('m')),
  'R04 a usual task: the 10 columns; a stopped one says when and by whom');
select is(jsonb_build_object('status', pg_temp.answer('two') -> 'client' -> 'status', 'name',
                             pg_temp.answer('two') -> 'client' -> 'preferred_name', 'tasks', pg_temp.answer('two') -> 'tasks'),
  '{"status": "discharged", "name": null, "tasks": []}'::jsonb,
  'R05 a discharged client of another branch can be read; empty details are empty, no tasks is an empty list');

-- ===== W01-W02: who sees it =====
select ok(pg_temp.answer('one') is not null
          and pg_temp.answer('one owner') = pg_temp.answer('one')
          and pg_temp.answer('one admin') = pg_temp.answer('one')
          and pg_temp.answer('one manager') = pg_temp.answer('one')
          and pg_temp.answer('one other branch') = pg_temp.answer('one'),
  'W01 the owner, an admin, a manager and a coordinator of another branch see exactly the same');
select pg_temp.call('unknown', 'k', format('public.read_client(%L)', pg_temp.u('no such client')));
select pg_temp.call('other agency', 'k', format('public.read_client(%L)', pg_temp.u('B1')));
select pg_temp.call('from B', 'b', format('public.read_client(%L)', pg_temp.u('A1')));
select pg_temp.call('no id', 'k', 'public.read_client(null)');
select is(pg_temp.refused('unknown') || ' | ' || pg_temp.refused('other agency') || ' | '
          || pg_temp.refused('from B') || ' | ' || pg_temp.refused('no id'),
  'You cannot see this client / 0 logged | You cannot see this client / 0 logged | '
  'You cannot see this client / 0 logged | You cannot see this client / 0 logged',
  'W02 an unknown client, another agency''s client (both ways) and no id: the same words, no log row');

-- ===== G01-G04: the log =====
select is(pg_temp.logged('one'), pg_temp.one_log('k', 'client.viewed', 'client', pg_temp.u('A1'), '{}'),
  'G01 one log row: who and which client, no details');
select is(pg_temp.logged('one owner'), pg_temp.one_log('a', 'client.viewed', 'client', pg_temp.u('A1'), '{}'),
  'G02 the next person''s view is logged as theirs');
select pg_temp.call('again', 'k', format('public.read_client(%L)', pg_temp.u('A1')));
select is(pg_temp.logged('again'), pg_temp.one_log('k', 'client.viewed', 'client', pg_temp.u('A1'), '{}'),
  'G03 looking again is logged again');

-- ===== X: who is refused, and no log means no data =====
select pg_temp.call('rc carer', 'c1', format('public.read_client(%L)', pg_temp.u('A1')));
select pg_temp.call('rc gone', 'kd', format('public.read_client(%L)', pg_temp.u('A1')));
select pg_temp.call('rc invited', 'ki', format('public.read_client(%L)', pg_temp.u('A1')));
select pg_temp.call('rc staff', 'ps', format('public.read_client(%L)', pg_temp.u('A1')));
select pg_temp.call('rc nobody', 'nobody', format('public.read_client(%L)', pg_temp.u('A1')));
select pg_temp.call('rc anon', 'anon', format('public.read_client(%L)', pg_temp.u('A1')));
select pg_temp.call('rc read only', 'k', format('public.read_client(%L)', pg_temp.u('A1')), 'read only');
select pg_temp.call('rc broken log', 'k', format('public.read_client(%L)', pg_temp.u('A1')), 'broken log');
select is(pg_temp.refused('rc carer'), 'Your role cannot see this / 0 logged',
  'X1 read_client: a carer is refused');
select is(pg_temp.refused('rc gone'), 'Your access changed while this request was running / 0 logged',
  'X2 read_client: a deactivated coordinator is refused');
select is(pg_temp.refused('rc staff'), 'You are not a member of an agency / 0 logged',
  'X3 read_client: platform staff are refused');
select is(pg_temp.refused('rc nobody'), 'You must be signed in to see care records / 0 logged',
  'X4 read_client: a signed-out caller is refused');
select is(pg_temp.refused('rc anon'), 'permission denied for function read_client / 0 logged',
  'X5 read_client: anon may not call it');
select matches(pg_temp.refused('rc read only'), '^cannot execute .* in a read-only transaction / 0 logged$',
  'X6 read_client: a read-only request gives no data, because it cannot be logged');
select matches(pg_temp.refused('rc broken log'), 'violates check constraint "kharis_broken_log" / 0 logged$',
  'X7 read_client: when the log cannot be written there is no data');
select is(pg_temp.refused('rc invited'), 'Your access changed while this request was running / 0 logged',
  'X8 read_client: an invited coordinator, not active yet, is refused');

-- ===== N01-N02: the last check, just before the log row =====
-- log_view looks at the caller again after the answer was built, so someone who
-- lost their access in the middle of a read gets nothing. Two connections are
-- needed to show that for real; here log_view is called directly, with the row of
-- a caller who qualified when the read began and no longer does.
create function pg_temp.log_as(who text) returns text language plpgsql as $$
declare
  v_me   public.memberships;
  before bigint := (select count(*) from public.audit_events);
  msg    text;
begin
  select * into v_me from public.memberships m where m.id = pg_temp.mid(who);
  -- The row as it was when the read began: log_view must look again, not trust it.
  v_me.status := 'active';
  v_me.role := 'coordinator';
  perform set_config('request.jwt.claims', json_build_object('sub', pg_temp.u(who))::text, true);
  begin
    perform private.log_view(v_me, 'client.viewed', 'client', pg_temp.u('A1'), '{}'::jsonb);
    msg := 'logged';
  exception when others then
    msg := sqlerrm;
  end;
  perform set_config('request.jwt.claims', '', true);
  return msg || ' / ' || ((select count(*) from public.audit_events) - before) || ' logged';
end $$;
select is(pg_temp.log_as('kd'), 'Your access changed while this request was running / 0 logged',
  'N01 someone deactivated during the read is refused at the last step, and nothing is logged');
select is(pg_temp.log_as('c1') || ' | ' || pg_temp.log_as('k'),
  'Your access changed while this request was running / 0 logged | logged / 1 logged',
  'N02 so is someone who became a carer; an active coordinator passes');

-- ===== E01-E02: erasing a client =====
select private.erase_client(pg_temp.u('A2'), 'ERASE-TEST-001');
select pg_temp.call('erased', 'k', format('public.read_client(%L)', pg_temp.u('A2')));
select is(pg_temp.refused('erased'), 'You cannot see this client / 0 logged',
  'E01 an erased client reads like an unknown one');
select is(
  (select string_agg(e.action || ' ' || e.details::text, ', ' order by e.id) from public.audit_events e
    where e.subject_type = 'client' and e.subject_id = pg_temp.u('A2')),
  'client.viewed {}, client.erased {"request_ref": "ERASE-TEST-001"}',
  'E02 the earlier view stays in the log, with the id only, and does not stop the erasure');

select ok(
  (select count(*) > 0 and not bool_or(e.details::text ~* 'zeb|quillfeather|marmalade|1933|51\.123456|carer|coord')
     from public.audit_events e where e.action like '%.viewed'),
  'G04 no log row holds a name, address, label, date of birth or location');

select * from finish();
rollback;
