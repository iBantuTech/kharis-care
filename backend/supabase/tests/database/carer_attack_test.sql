-- Task 11: the carer attack test. Proves, table by table, what an ordinary carer,
-- a coordinator and a deactivated member can reach, and that anon reaches nothing.
--
-- THE GUARD: every table and view in the public schema must have a row in
-- pg_temp.carer_expected below. A new table without one fails D01 with
-- "a new table needs a carer attack decision". To fix it, decide with the owner
-- what each kind of person may see, add the row, and say why in the comment.
-- A new RPC or private helper fails F01, F03 or F04 the same way, and a new RPC
-- also needs a kind: logged read, staff read, upload door or write (K01 to K07).
--
-- Every attempt below is undone straight after it runs, so no test changes what
-- the next one sees. Docs: backend/docs/ci.md. Fake data only (@test.local).
-- Everything rolls back.
begin;
create extension if not exists pgtap with schema extensions;
select plan(63);

-- ===== Temporary helpers (they disappear when the test ends) =====
-- Fake, deterministic ids from a short name.
create function pg_temp.u(n text) returns uuid language sql immutable as $$
  select md5('kharis-attack-' || n)::uuid
$$;

-- Membership id of a fake user.
create function pg_temp.mid(n text) returns uuid language sql stable as $$
  select m.id from public.memberships m where m.user_id = pg_temp.u(n)
$$;

-- The one client of an agency ('a' or 'b').
create function pg_temp.client_of(p text) returns uuid language sql stable as $$
  select c.id from public.clients c where c.agency_id = pg_temp.u(p || '.agency')
$$;

-- The held record of an agency ('a' or 'b') that its carer1 wrote.
create function pg_temp.held_of(p text) returns uuid language sql stable as $$
  select h.id from public.held_records h
   where h.agency_id = pg_temp.u(p || '.agency') and h.membership_id = pg_temp.mid(p || '.carer1')
$$;

-- Run a query as a role and user; returns 'ok:<first value>' or 'error:<message>'.
-- For reads only.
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

-- Try a statement as a role and user, then ALWAYS undo it (commit-time checks
-- included). Returns 'ok:<rows affected>' or 'error:<message>'.
create function pg_temp.try_as(r text, uid uuid, q text) returns text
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
    set constraints all immediate;
    raise exception 'kharis-test-undo';
  exception when others then
    msg := case when sqlerrm = 'kharis-test-undo' then 'ok:' || cnt
                else 'error:' || sqlerrm end;
  end;
  reset role;
  set constraints all deferred;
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

-- The insert statement the phone's upload sends to sync_probe.
create function pg_temp.ins(id uuid, ag uuid, mem uuid, note text)
returns text language sql immutable as $$
  select format(
    'insert into public.sync_probe (id, agency_id, membership_id, note, device_created_at) '
    'values (%L, %L, %L, %L, now())', id, ag, mem, note)
$$;

-- Every table and view in public (not sequences; P03 covers those).
create function pg_temp.public_relations() returns table (oid oid, t text)
language sql stable as $$
  select c.oid, c.relname::text from pg_class c
   where c.relnamespace = 'public'::regnamespace and c.relkind in ('r', 'p', 'v', 'm', 'f')
   order by c.relname::text collate "C"
$$;

-- Builds one agency (prefix 'a' or 'b') through the real functions:
--   owner > manager (registered manager);
--   manager > coord (coordinator), deact (coordinator), carer2 (carer);
--   coord > carer1 (carer).
-- Every member sets their own phone (a staff profile and an event each), coord
-- adds one client (responsible: coord), the manager deactivates deact, and
-- every member gets one sync_probe row (operator path). carer1 and coord also
-- get one held record each (operator path, so no event). carer1, carer2 and
-- coord each get one visit to the client (operator path, so no event) and one
-- check-in on it: coord's own rows show that "own" is not simply "nothing". The
-- client has one usual task; each visit has a copy of it, done by the assigned
-- person (operator path, so no event). Each of the three also writes one note on
-- their own visit, and each check-in has one row of extras (the same path).
create function pg_temp.build(p text) returns void
language plpgsql as $$
declare
  ag uuid := pg_temp.u(p || '.agency');
  n  text;
begin
  insert into auth.users (id, email)
  select pg_temp.u(p || '.' || r), p || '.' || r || '@test.local'
    from unnest(array['owner', 'manager', 'coord', 'deact', 'carer1', 'carer2']) r;

  insert into public.agencies (id, name, country_code, time_zone)
  values (ag, 'Agency ' || upper(p), 'GB', 'Europe/London');

  perform private.create_owner(ag, pg_temp.u(p || '.owner'), 'Owner ' || upper(p));
  perform pg_temp.do_as(p || '.owner', format('select public.add_member(%L, %L, %L)',
    pg_temp.u(p || '.manager'), 'registered_manager', 'Manager ' || upper(p)));
  perform pg_temp.do_as(p || '.manager', format('select public.add_member(%L, %L, %L)',
    pg_temp.u(p || '.coord'), 'coordinator', 'Coord ' || upper(p)));
  perform pg_temp.do_as(p || '.manager', format('select public.add_member(%L, %L, %L)',
    pg_temp.u(p || '.deact'), 'coordinator', 'Deact ' || upper(p)));
  perform pg_temp.do_as(p || '.coord', format('select public.add_member(%L, %L, %L)',
    pg_temp.u(p || '.carer1'), 'carer', 'Carer One ' || upper(p)));
  perform pg_temp.do_as(p || '.manager', format('select public.add_member(%L, %L, %L)',
    pg_temp.u(p || '.carer2'), 'carer', 'Carer Two ' || upper(p)));

  foreach n in array array['owner', 'manager', 'coord', 'deact', 'carer1', 'carer2'] loop
    perform pg_temp.do_as(p || '.' || n, format('select public.update_staff_phone(%L, %L)',
      pg_temp.mid(p || '.' || n), '07700 900123'));
  end loop;

  perform pg_temp.do_as(p || '.coord', format(
    'select public.add_client(%L, null, %L, %L, null, %L, %L, null, null, %L)',
    'Attack Testclient ' || upper(p), '1950-05-05', '1 Test Lane', 'Testville', 'ZZ9 9ZZ',
    pg_temp.mid(p || '.coord')));

  insert into public.visits (agency_id, client_id, assigned_member_id, planned_start, planned_end, created_by)
  select ag, pg_temp.client_of(p), pg_temp.mid(p || '.' || r),
         '2027-01-10 09:00+00', '2027-01-10 10:00+00', pg_temp.mid(p || '.coord')
    from unnest(array['carer1', 'carer2', 'coord']) r;

  insert into public.visit_events
    (id, agency_id, visit_id, membership_id, kind, occurred_at, location_unavailable)
  select pg_temp.u(p || '.event.' || r), ag, v.id, v.assigned_member_id, 'check_in',
         '2027-01-10 09:01+00', true
    from unnest(array['carer1', 'carer2', 'coord']) r
    join public.visits v on v.agency_id = ag and v.assigned_member_id = pg_temp.mid(p || '.' || r);

  insert into public.client_tasks (id, agency_id, client_id, label, area, created_by)
  values (pg_temp.u(p || '.task'), ag, pg_temp.client_of(p), 'Fake task', 'other', pg_temp.mid(p || '.coord'));
  insert into public.visit_tasks (agency_id, visit_id, source_task_id, label, area, created_by)
  select ag, v.id, pg_temp.u(p || '.task'), 'Fake task', 'other', pg_temp.mid(p || '.coord')
    from public.visits v where v.agency_id = ag;
  insert into public.visit_task_results
    (id, agency_id, visit_id, visit_task_id, membership_id, outcome, occurred_at)
  select gen_random_uuid(), ag, v.id, x.id, v.assigned_member_id, 'done', '2027-01-10 09:30+00'
    from public.visits v
    join public.visit_tasks x on x.agency_id = ag and x.visit_id = v.id
   where v.agency_id = ag;
  insert into public.visit_notes (id, agency_id, visit_id, membership_id, body, occurred_at)
  select gen_random_uuid(), ag, v.id, v.assigned_member_id, 'Fake note', '2027-01-10 09:40+00'
    from public.visits v where v.agency_id = ag;
  insert into public.visit_event_extras (event_id, agency_id, device_id)
  select e.id, ag, gen_random_uuid()
    from public.visit_events e where e.agency_id = ag;

  perform pg_temp.do_as(p || '.manager', format('select public.deactivate_member(%L)',
    pg_temp.mid(p || '.deact')));

  insert into public.sync_probe (id, agency_id, membership_id, note, device_created_at)
  select pg_temp.u(p || '.row.' || r), ag, pg_temp.mid(p || '.' || r), 'fixture ' || r, now()
    from unnest(array['owner', 'manager', 'coord', 'deact', 'carer1', 'carer2']) r;

  insert into public.held_records
    (agency_id, membership_id, target_table, record_id, payload, reason_code)
  values
    (ag, pg_temp.mid(p || '.carer1'), 'sync_probe', pg_temp.u(p || '.held'),
     jsonb_build_object('note', 'fixture held', 'device_created_at', now()), 'access_changed'),
    (ag, pg_temp.mid(p || '.coord'), 'sync_probe', pg_temp.u(p || '.held.coord'),
     jsonb_build_object('note', 'fixture held', 'device_created_at', now()), 'access_changed');
end $$;

-- ===== The expected-count list (the decisions; the owner reads and owns this) =====
-- One row per table or view in public. 'all' means every row in the table.
-- carer = Carer 1 (a.carer1), coordinator = a.coord, deactivated = a.deact
-- (a coordinator deactivated by the manager). All three are in Agency A.
create table pg_temp.carer_expected (
  tbl         text primary key,
  carer       text not null,
  coordinator text not null,
  deactivated text not null,
  why         text not null
);
insert into pg_temp.carer_expected values
  ('agencies',              '1',   '1',   '0',   'own agency only; nothing once deactivated'),
  ('agency_settings',       '1',   '1',   '0',   'own agency only'),
  ('audit_events',          '1',   '4',   '0',   'events by yourself and your team: carer1 = own phone; coord = added carer1, own phone, carer1 phone, added the client'),
  ('carer_client_details',
   'error:permission denied for table carer_client_details',
   'error:permission denied for table carer_client_details',
   'error:permission denied for table carer_client_details',
   'copy for PowerSync only (migration 25): no API rights for anyone; phones get it through the sync stream'),
  ('client_tasks',
   'error:permission denied for table client_tasks',
   'error:permission denied for table client_tasks',
   'error:permission denied for table client_tasks',
   'usual tasks: no direct read for anyone (migration 41); managers use read_client, which is logged; carers get the copy on their visits'),
  ('clients',
   'error:permission denied for table clients',
   'error:permission denied for table clients',
   'error:permission denied for table clients',
   'no direct read for anyone (migration 41); managers use the logged functions; a carer''s phone gets carer_client_details through the sync stream'),
  ('country_settings',      'all', 'all', 'all', 'reference data any signed-in user may read'),
  ('held_records',          '1',   '1',   '0',   'your own only; people above the author use the logged functions'),
  ('memberships',           '1',   '6',   '0',   'a carer sees only themselves; coordinator and above the whole agency'),
  ('role_surface_settings', '4',   '4',   '0',   'own agency only, one row per role'),
  ('staff_profiles',        '1',   '6',   '0',   'own profile; coordinator and above the whole agency'),
  ('sync_probe',            '1',   '6',   '0',   'own rows; coordinator and above the whole agency (throwaway, dropped after G1)'),
  ('visit_event_extras',    '1',   '1',   '0',   'extras of own events only; managers get the rest from the logged functions; nothing once deactivated'),
  ('visit_events',          '1',   '1',   '0',   'own events only; managers get the rest from the logged functions; nothing once deactivated'),
  ('visit_notes',           '1',   '1',   '0',   'own notes only; managers get the rest from the logged functions; nothing once deactivated'),
  ('visit_task_results',    '1',   '1',   '0',   'own results only; managers get the rest from the logged functions; nothing once deactivated'),
  ('visit_tasks',           '1',   '1',   '0',   'tasks of own visits only; managers get the rest from the logged functions; nothing once deactivated'),
  ('visits',                '1',   '1',   '0',   'own visits only; managers get the rest from the logged functions; nothing once deactivated');

-- Every row in a public table, counted as postgres (for 'all').
create function pg_temp.total(t text) returns text language plpgsql as $$
declare v text;
begin
  execute format('select count(*)::text from public.%I', t) into v;
  return v;
end $$;

-- The expected line for one kind of person: 'agencies=1, agency_settings=1, ...'.
create function pg_temp.expected_line(who text) returns text language sql as $$
  select string_agg(e.tbl || '=' || case when v = 'all' then pg_temp.total(e.tbl) else v end,
                    ', ' order by e.tbl collate "C")
    from (select tbl, case who when 'carer' then carer
                               when 'coordinator' then coordinator
                               else deactivated end as v
            from pg_temp.carer_expected) e
$$;

-- What a signed-in user actually sees, for every table and view in public.
create function pg_temp.seen_line(n text) returns text language sql as $$
  select string_agg(r.t || '=' || replace(pg_temp.q_as('authenticated', pg_temp.u(n),
                      format('select count(*)::text from public.%I', r.t)), 'ok:', ''),
                    ', ' order by r.t collate "C")
    from pg_temp.public_relations() r
$$;

-- Tries one kind of write ('delete', 'update' or 'insert') on every table and view
-- in public as a signed-in user. Returns the attempts that changed something:
-- a delete or update must fail or touch 0 rows; an insert must fail.
create function pg_temp.write_offenders(n text, kind text) returns text[]
language plpgsql as $$
declare
  rel record;
  col text;
  q   text;
  res text;
  bad text[] := '{}';
begin
  for rel in select * from pg_temp.public_relations() loop
    if kind = 'delete' then
      q := format('delete from public.%I', rel.t);
    elsif kind = 'update' then
      -- A column the role may update if there is one, so RLS is what stops it.
      select a.attname::text into col
        from pg_attribute a
       where a.attrelid = rel.oid and a.attnum > 0 and not a.attisdropped
       order by has_column_privilege('authenticated', rel.oid, a.attnum, 'update') desc, a.attnum
       limit 1;
      q := format('update public.%I set %I = %I', rel.t, col, col);
    else
      q := format('insert into public.%I default values', rel.t);
    end if;
    res := pg_temp.try_as('authenticated', pg_temp.u(n), q);
    if res not like 'error:%' and (kind = 'insert' or res <> 'ok:0') then
      bad := bad || (rel.t || ' ' || kind || ' -> ' || res);
    end if;
  end loop;
  return bad;
end $$;

-- ===== Fake data =====
do $$
begin
  perform pg_temp.build('a');
  perform pg_temp.build('b');
end $$;

-- Run every pending deferred check once now, so the tests below start clean.
set constraints all immediate;
set constraints all deferred;

-- ===== D01-D03: the decision guard =====
select is(
  (select coalesce(array_agg(r.t order by r.t collate "C"), '{}')
     from pg_temp.public_relations() r
    where r.t not in (select tbl from pg_temp.carer_expected)),
  '{}'::text[],
  'D01 a new table needs a carer attack decision (add it to pg_temp.carer_expected)');
select is(
  (select coalesce(array_agg(e.tbl order by e.tbl collate "C"), '{}')
     from pg_temp.carer_expected e
    where e.tbl not in (select r.t from pg_temp.public_relations() r)),
  '{}'::text[],
  'D02 the expected list names no table that no longer exists');
select is(
  (select coalesce(array_agg(c.relname::text order by c.relname::text collate "C"), '{}')
     from pg_class c
    where c.relnamespace = 'public'::regnamespace and c.relkind in ('r', 'p')
      and not c.relrowsecurity),
  '{}'::text[],
  'D03 row-level security is on for every public table');

-- ===== R01-R05: reads =====
select is(pg_temp.seen_line('a.carer1'), pg_temp.expected_line('carer'),
  'R01 Carer 1 sees exactly the expected rows in every table');
select is(pg_temp.seen_line('a.coord'), pg_temp.expected_line('coordinator'),
  'R02 the coordinator sees exactly the expected rows in every table');
select is(pg_temp.seen_line('a.deact'), pg_temp.expected_line('deactivated'),
  'R03 the deactivated member sees exactly the expected rows in every table');
select is(
  (select coalesce(array_agg(r.t order by r.t collate "C"), '{}')
     from pg_temp.public_relations() r
    where has_table_privilege('anon', r.oid, 'select,insert,update,delete,truncate,references,trigger')
       or has_any_column_privilege('anon', r.oid, 'select,insert,update,references')),
  '{}'::text[],
  'R04 anon holds no privilege on any public table or view');
select is(
  (select coalesce(array_agg(r.t order by r.t collate "C"), '{}')
     from pg_temp.public_relations() r
    where pg_temp.q_as('anon', null, format('select count(*)::text from public.%I', r.t))
          not like 'error:%'),
  '{}'::text[],
  'R05 every select anon tries fails');

-- ===== W01-W16: writes =====
select is(
  (select string_agg(x.entry, '; ' order by x.entry collate "C") from (
     select r.t || ':' || p.priv || '('
            || string_agg(a.attname::text, ',' order by a.attname::text collate "C") || ')' as entry
       from pg_temp.public_relations() r
       join pg_attribute a on a.attrelid = r.oid and a.attnum > 0 and not a.attisdropped
       cross join unnest(array['insert', 'update']) p(priv)
      where has_column_privilege('authenticated', r.oid, a.attnum, p.priv)
      group by r.t, p.priv
     union all
     select r.t || ':' || p.priv
       from pg_temp.public_relations() r
       cross join unnest(array['delete', 'truncate']) p(priv)
      where has_table_privilege('authenticated', r.oid, p.priv)) x),
  'agencies:update(name,time_zone); '
  'agency_settings:update(geo_radius_m,photos_enabled,unrecorded_dose_alert_minutes); '
  'role_surface_settings:update(allow_app,allow_dashboard); '
  'sync_probe:insert(agency_id,corrects,device_created_at,id,membership_id,note)',
  'W01 signed-in users hold exactly the allowed write rights, column by column');

select is(pg_temp.write_offenders('a.carer1', 'delete'), '{}'::text[],
  'W02 Carer 1: no delete removes a row from any table');
select is(pg_temp.write_offenders('a.carer1', 'update'), '{}'::text[],
  'W03 Carer 1: no update changes a row in any table, either agency');
select is(pg_temp.write_offenders('a.carer1', 'insert'), '{}'::text[],
  'W04 Carer 1: no blind insert succeeds in any table');
select is(pg_temp.write_offenders('a.coord', 'delete'), '{}'::text[],
  'W05 coordinator: no delete removes a row from any table');
select is(pg_temp.write_offenders('a.coord', 'update'), '{}'::text[],
  'W06 coordinator: no update changes a row in any table, either agency');
select is(pg_temp.write_offenders('a.coord', 'insert'), '{}'::text[],
  'W07 coordinator: no blind insert succeeds in any table');
select is(pg_temp.write_offenders('a.deact', 'delete'), '{}'::text[],
  'W08 deactivated member: no delete removes a row from any table');
select is(pg_temp.write_offenders('a.deact', 'update'), '{}'::text[],
  'W09 deactivated member: no update changes a row in any table, either agency');
select is(pg_temp.write_offenders('a.deact', 'insert'), '{}'::text[],
  'W10 deactivated member: no blind insert succeeds in any table');

select is(pg_temp.try_as('authenticated', pg_temp.u('a.carer1'),
    pg_temp.ins(pg_temp.u('w11'), pg_temp.u('a.agency'), pg_temp.mid('a.carer1'), 'my note')),
  'ok:1',
  'W11 Carer 1 may add their own sync_probe row (allowed by design)');
select matches(pg_temp.try_as('authenticated', pg_temp.u('a.carer1'),
    pg_temp.ins(pg_temp.u('w12'), pg_temp.u('b.agency'), pg_temp.mid('b.carer1'), 'attack')),
  '^error:',
  'W12 Carer 1 cannot add a sync_probe row in Agency B');
select matches(pg_temp.try_as('authenticated', pg_temp.u('a.carer1'),
    pg_temp.ins(pg_temp.u('w13'), pg_temp.u('a.agency'), pg_temp.mid('a.carer2'), 'attack')),
  '^error:',
  'W13 Carer 1 cannot add a sync_probe row as Carer 2');
select matches(pg_temp.try_as('authenticated', pg_temp.u('a.deact'),
    pg_temp.ins(pg_temp.u('w14'), pg_temp.u('a.agency'), pg_temp.mid('a.deact'), 'late note')),
  '^error:',
  'W14 the deactivated member cannot add a sync_probe row');
select is(pg_temp.try_as('authenticated', pg_temp.u('a.carer1'),
    format('update public.agencies set name = %L where id = %L', 'Renamed', pg_temp.u('a.agency'))),
  'ok:0',
  'W15 Carer 1 cannot rename their own agency (0 rows)');
select is(pg_temp.try_as('authenticated', pg_temp.u('a.carer1'),
    format('update public.agencies set name = %L where id = %L', 'Renamed', pg_temp.u('b.agency'))),
  'ok:0',
  'W16 Carer 1 cannot rename Agency B (0 rows)');

-- ===== F01-F29: functions =====
select is(
  (select string_agg(p.proname::text, ', ' order by p.proname::text collate "C")
     from pg_proc p
    where p.pronamespace = 'public'::regnamespace
      and has_function_privilege('authenticated', p.oid, 'execute')),
  'accept_held_record, add_client, add_client_task, add_member, add_visit, add_visit_task, cancel_visit, '
  'change_client_responsible, change_member_role, deactivate_member, dismiss_held_record, list_clients, '
  'list_clients_to_schedule, list_held_records, list_visits, my_team, reactivate_member, read_client, '
  'read_held_record, read_visit, reassign_member, rename_member, retire_client_task, set_client_status, '
  'submit_probe_note, submit_task_result, submit_visit_event, submit_visit_note, update_client_details, '
  'update_staff_hours, update_staff_phone, withdraw_visit_task',
  'F01 signed-in users may call exactly the 32 known RPCs (a new one needs a decision)');
select is(
  (select coalesce(string_agg(p.proname::text, ', ' order by p.proname::text collate "C"), '')
     from pg_proc p
    where p.pronamespace = 'public'::regnamespace
      and has_function_privilege('anon', p.oid, 'execute')),
  '',
  'F02 anon may call no public function');
select is(
  (select string_agg(p.proname::text, ', ' order by p.proname::text collate "C")
     from pg_proc p
    where p.pronamespace = 'private'::regnamespace
      and p.prorettype <> 'trigger'::regtype
      and has_function_privilege('authenticated', p.oid, 'execute')),
  'current_agency_id, current_app_role, current_membership_id, is_platform_staff, my_team_ids',
  'F03 in private, signed-in users may call only the five policy helpers');
-- Known since migration 1: these trigger functions still carry the default
-- PUBLIC execute right. Harmless (a trigger function cannot be called directly,
-- F05), recorded here so a new one is noticed. Revoking it is a later decision.
select is(
  (select string_agg(p.proname::text, ', ' order by p.proname::text collate "C")
     from pg_proc p
    where p.pronamespace = 'private'::regnamespace
      and p.prorettype = 'trigger'::regtype
      and has_function_privilege('authenticated', p.oid, 'execute')),
  'agencies_after_insert, lock_actor_agency, lock_agency_on_membership_insert, '
  'recheck_admin_authority, set_updated_at, validate_time_zone',
  'F04 the known private trigger functions with execute rights, and no others');
select is(pg_temp.try_as('authenticated', pg_temp.u('a.carer1'),
    'select private.set_updated_at()'),
  'error:trigger functions can only be called as triggers',
  'F05 calling a private trigger function directly fails');
select ok(not has_schema_privilege('anon', 'private', 'usage'),
  'F06 anon cannot use the private schema');

select matches(pg_temp.try_as('authenticated', pg_temp.u('a.carer1'),
    format('select private.erase_client(%L, %L)', pg_temp.client_of('a'), 'ERASE-TEST-001')),
  '^error:permission denied',
  'F07 Carer 1 cannot call erase_client');
select matches(pg_temp.try_as('authenticated', pg_temp.u('a.carer1'),
    format('select private.discharge_client(%L, %L)', pg_temp.client_of('a'), 'DISCH-TEST-001')),
  '^error:permission denied',
  'F08 Carer 1 cannot call discharge_client');
select matches(pg_temp.try_as('authenticated', pg_temp.u('a.carer1'),
    format('select private.contain_agency(%L)', pg_temp.u('a.agency'))),
  '^error:permission denied',
  'F09 Carer 1 cannot call contain_agency');
select matches(pg_temp.try_as('authenticated', pg_temp.u('a.carer1'),
    format('select private.create_owner(%L, %L, %L)', pg_temp.u('b.agency'), pg_temp.u('a.carer1'), 'Takeover')),
  '^error:permission denied',
  'F10 Carer 1 cannot call create_owner');
select matches(pg_temp.try_as('authenticated', pg_temp.u('a.carer1'),
    format('select private.record_audit(%L, %L, %L, %L, %L, %L, %L)',
      pg_temp.u('a.agency'), 'app', pg_temp.mid('a.carer1'), 'test.attack', 'member',
      pg_temp.mid('a.carer1'), '{}')),
  '^error:permission denied',
  'F11 Carer 1 cannot call record_audit');

select matches(pg_temp.try_as('authenticated', pg_temp.u('a.carer1'),
    format('select public.add_member(%L, %L, %L)', pg_temp.u('a.newbie'), 'carer', 'New Person')),
  '^error:',
  'F12 Carer 1 cannot add a member');
select matches(pg_temp.try_as('authenticated', pg_temp.u('a.carer1'),
    format('select public.add_client(%L, null, %L, %L, null, %L, %L, null, null, %L)',
      'Attack Second', '1950-01-01', '2 Test Lane', 'Testville', 'ZZ9 9ZZ', pg_temp.mid('a.carer1'))),
  '^error:',
  'F13 Carer 1 cannot add a client');
select matches(pg_temp.try_as('authenticated', pg_temp.u('a.carer1'),
    format('select public.update_staff_hours(%L, %s, %s)', pg_temp.mid('a.carer1'), 37.5, 48)),
  '^error:',
  'F14 Carer 1 cannot set their own hours');
select matches(pg_temp.try_as('authenticated', pg_temp.u('a.carer1'),
    format('select public.deactivate_member(%L)', pg_temp.mid('a.carer2'))),
  '^error:',
  'F15 Carer 1 cannot deactivate Carer 2');
select matches(pg_temp.try_as('authenticated', pg_temp.u('a.carer1'),
    format('select public.change_member_role(%L, %L)', pg_temp.mid('a.carer2'), 'coordinator')),
  '^error:',
  'F16 Carer 1 cannot change Carer 2''s role');
select matches(pg_temp.try_as('authenticated', pg_temp.u('a.carer1'),
    format('select public.reassign_member(%L, %L)', pg_temp.mid('a.carer2'), pg_temp.mid('a.coord'))),
  '^error:',
  'F17 Carer 1 cannot reassign Carer 2');
select matches(pg_temp.try_as('authenticated', pg_temp.u('a.carer1'),
    format('select public.set_client_status(%L, %L)', pg_temp.client_of('a'), 'on_hold')),
  '^error:',
  'F18 Carer 1 cannot change a client''s status');
select matches(pg_temp.try_as('authenticated', pg_temp.u('a.carer1'),
    format('select public.update_staff_phone(%L, %L)', pg_temp.mid('b.carer1'), '07700 900999')),
  '^error:',
  'F19 Carer 1 cannot set the phone of an Agency B member');
select matches(pg_temp.try_as('authenticated', pg_temp.u('a.carer1'),
    format('select public.rename_member(%L, %L)', pg_temp.mid('a.carer2'), 'Renamed Person')),
  '^error:',
  'F20 Carer 1 cannot rename Carer 2');

select is(pg_temp.try_as('authenticated', pg_temp.u('a.carer1'),
    format('select ''done'' from public.rename_member(%L, %L)', pg_temp.mid('a.carer1'), 'Carer One Renamed')),
  'ok:1',
  'F21 Carer 1 may rename themselves (self-service)');
select is(pg_temp.try_as('authenticated', pg_temp.u('a.carer1'),
    format('select ''done'' from public.update_staff_phone(%L, %L)', pg_temp.mid('a.carer1'), '07700 900456')),
  'ok:1',
  'F22 Carer 1 may set their own phone (self-service)');
select is(pg_temp.q_as('authenticated', pg_temp.u('a.carer1'),
    'select count(*)::text from public.my_team()'),
  'ok:1',
  'F23 Carer 1''s my_team holds only themselves');

select is(pg_temp.try_as('authenticated', pg_temp.u('a.carer1'),
    format('select public.accept_held_record(%L)', pg_temp.held_of('a'))),
  'error:You cannot decide this record',
  'F24 Carer 1 cannot accept their own held record');
select is(pg_temp.try_as('authenticated', pg_temp.u('a.carer1'),
    format('select public.submit_probe_note(%L, %L, %L, %L, null, now())',
      pg_temp.u('f25'), pg_temp.u('a.agency'), pg_temp.mid('a.carer2'), 'attack')),
  'error:You can only send records as yourself, in your own agency',
  'F25 Carer 1 cannot send a note as Carer 2');
select is(pg_temp.try_as('authenticated', pg_temp.u('a.coord'),
    format('select public.accept_held_record(%L)', pg_temp.held_of('b'))),
  'error:You cannot decide this record',
  'F26 the coordinator cannot accept Agency B''s held record');
select is(pg_temp.try_as('authenticated', pg_temp.u('a.carer1'),
    format('select public.submit_visit_event(%L, %L, %L, %L, %L, now(), null, null, null, true)',
      pg_temp.u('f27'), pg_temp.u('a.agency'), pg_temp.mid('a.carer2'),
      (select v.id from public.visits v where v.assigned_member_id = pg_temp.mid('a.carer2')),
      'check_out')),
  'error:You can only send records as yourself, in your own agency',
  'F27 Carer 1 cannot send a visit event as Carer 2');
select is(pg_temp.try_as('authenticated', pg_temp.u('a.carer1'),
    (select format('select public.submit_task_result(%L, %L, %L, %L, %L, %L, null, null, now())',
              pg_temp.u('f28'), pg_temp.u('a.agency'), pg_temp.mid('a.carer2'), x.visit_id, x.id, 'done')
       from public.visit_tasks x join public.visits v on v.id = x.visit_id
      where v.assigned_member_id = pg_temp.mid('a.carer2'))),
  'error:You can only send records as yourself, in your own agency',
  'F28 Carer 1 cannot send a task result as Carer 2');
select is(pg_temp.try_as('authenticated', pg_temp.u('a.carer1'),
    format('select public.submit_visit_note(%L, %L, %L, %L, %L, null, now())',
      pg_temp.u('f29'), pg_temp.u('a.agency'), pg_temp.mid('a.carer2'),
      (select v.id from public.visits v where v.assigned_member_id = pg_temp.mid('a.carer2')),
      'attack')),
  'error:You can only send records as yourself, in your own agency',
  'F29 Carer 1 cannot send a visit note as Carer 2');

-- ===== K01-K07: the kind of every function (the owner decides; Task 19a) =====
-- THE GUARD for a new function that signed-in users may call:
--   logged read: client or care data. One json document, and exactly one audit
--     event for each call, written by private.log_view. Add its call below too.
--   staff read: staff data only, not logged for now.
--   upload door: a phone sends one record; the answer is an outcome and a reason
--     code, nothing else.
--   write: changes something; returns nothing, a new id or a number. Never data.
create table pg_temp.rpc_kinds (fn text primary key, kind text not null, returns text not null);
insert into pg_temp.rpc_kinds values
  ('accept_held_record', 'write', 'void'),
  ('add_client', 'write', 'uuid'),
  ('add_client_task', 'write', 'uuid'),
  ('add_member', 'write', 'uuid'),
  ('add_visit', 'write', 'uuid'),
  ('add_visit_task', 'write', 'uuid'),
  ('cancel_visit', 'write', 'void'),
  ('change_client_responsible', 'write', 'void'),
  ('change_member_role', 'write', 'integer'),
  ('deactivate_member', 'write', 'integer'),
  ('dismiss_held_record', 'write', 'void'),
  ('list_clients', 'logged read', 'jsonb'),
  ('list_clients_to_schedule', 'logged read', 'jsonb'),
  ('list_held_records', 'logged read', 'jsonb'),
  ('list_visits', 'logged read', 'jsonb'),
  ('my_team', 'staff read', 'TABLE(membership_id uuid, user_id uuid, full_name text, role app_role, status text, priority integer, managed_by uuid, depth integer, path text)'),
  ('reactivate_member', 'write', 'void'),
  ('read_client', 'logged read', 'jsonb'),
  ('read_held_record', 'logged read', 'jsonb'),
  ('read_visit', 'logged read', 'jsonb'),
  ('reassign_member', 'write', 'void'),
  ('rename_member', 'write', 'void'),
  ('retire_client_task', 'write', 'void'),
  ('set_client_status', 'write', 'void'),
  ('submit_probe_note', 'upload door', 'jsonb'),
  ('submit_task_result', 'upload door', 'jsonb'),
  ('submit_visit_event', 'upload door', 'jsonb'),
  ('submit_visit_note', 'upload door', 'jsonb'),
  ('update_client_details', 'write', 'void'),
  ('update_staff_hours', 'write', 'void'),
  ('update_staff_phone', 'write', 'void'),
  ('withdraw_visit_task', 'write', 'void');

select is(
  (select string_agg(coalesce(p.proname::text, '(gone) ' || k.fn), ', ' order by p.proname::text collate "C", k.fn)
     from (select * from pg_proc where pronamespace = 'public'::regnamespace
              and has_function_privilege('authenticated', oid, 'execute')) p
     full join pg_temp.rpc_kinds k on k.fn = p.proname::text
    where p.oid is null or k.fn is null),
  null,
  'K01 every function signed-in users may call has a kind (a new one needs a decision: add it to pg_temp.rpc_kinds)');
select is(
  (select string_agg(p.proname || ' -> ' || pg_get_function_result(p.oid), '; ' order by p.proname::text collate "C")
     from pg_proc p join pg_temp.rpc_kinds k on k.fn = p.proname::text
    where p.pronamespace = 'public'::regnamespace
      and (pg_get_function_result(p.oid) <> k.returns
           or (k.kind = 'write' and k.returns not in ('void', 'uuid', 'integer')))),
  null,
  'K02 every return type is the decided one, and a write returns nothing, an id or a number');

-- Call a function as somebody, look at what it gave and logged, and ALWAYS undo it.
-- broken: the log refuses every view.
create function pg_temp.look(n text, q text, broken boolean default false) returns jsonb language plpgsql as $$
declare v jsonb; msg text; before bigint; rows jsonb;
begin
  select coalesce(max(e.id), 0) into before from public.audit_events e;
  perform set_config('request.jwt.claims',
    json_build_object('sub', pg_temp.u(n), 'role', 'authenticated')::text, true);
  begin
    if broken then
      alter table public.audit_events add constraint kharis_broken_log
        check (action not like '%.viewed') not valid;
    end if;
    set local role authenticated;
    execute 'select ' || q into v;
    reset role;
    select jsonb_agg(jsonb_build_object('actor', e.actor_membership_id, 'action', e.action,
             'subject_type', e.subject_type, 'subject_id', e.subject_id, 'details', e.details) order by e.id)
      into rows from public.audit_events e where e.id > before;
    raise exception 'kharis-test-undo';
  exception when others then
    if sqlerrm <> 'kharis-test-undo' then msg := sqlerrm; end if;
  end;
  reset role;
  perform set_config('request.jwt.claims', '', true);
  return jsonb_build_object('answer', v, 'error', msg, 'log', rows);
end $$;

-- One call for each upload door, as Carer 1, about a visit that does not exist
-- (so it is held; the probe note is stored).
select is(
  (select string_agg(d.fn || ': ' || coalesce((select string_agg(x, ', ' order by x) from jsonb_object_keys(d.r -> 'answer') x),
                                              d.r ->> 'error'), '; ' order by d.fn)
     from (select k.fn, pg_temp.look('a.carer1', format('public.%I(%L, %L, %L, %s)', k.fn, gen_random_uuid(),
                    pg_temp.u('a.agency'), pg_temp.mid('a.carer1'), c.rest)) as r
             from pg_temp.rpc_kinds k
             left join (values
               ('submit_probe_note',  $$'Fake', null, now()$$),
               ('submit_visit_event', $$gen_random_uuid(), 'check_in', now(), null, null, null, true$$),
               ('submit_task_result', $$gen_random_uuid(), gen_random_uuid(), 'done', null, null, now()$$),
               ('submit_visit_note',  $$gen_random_uuid(), 'Fake', null, now()$$)) c(fn, rest) on c.fn = k.fn
            where k.kind = 'upload door') d),
  'submit_probe_note: outcome, reason_code; submit_task_result: outcome, reason_code; '
  'submit_visit_event: outcome, reason_code; submit_visit_note: outcome, reason_code',
  'K03 an upload door answers with the outcome and the reason code, nothing else');

select is(
  (select string_agg(p.proname::text, ', ' order by p.proname::text collate "C")
     from pg_proc p join pg_temp.rpc_kinds k on k.fn = p.proname::text
    where p.pronamespace = 'public'::regnamespace and k.kind = 'logged read'
      and not (p.provolatile = 'v' and p.prosecdef and p.proconfig = array['search_path=""']
               and p.prosrc ~ 'private\.log_view\(' and p.prosrc !~ 'record_audit')),
  null,
  'K04 every logged read can write (volatile), logs through log_view, which checks the caller again, and never past it');

-- One call for each logged read, as the coordinator: an id the answer must hold,
-- and exactly the log row it must leave (backend/docs/audit-events.md).
create table pg_temp.logged_calls as
select c.fn, c.q, c.holds,
       jsonb_build_array(jsonb_build_object('actor', pg_temp.mid('a.coord'), 'action', c.action,
         'subject_type', c.subject_type, 'subject_id', c.subject_id, 'details', c.details)) as log
  from (select v.id as visit, v.client_id as client, pg_temp.held_of('a') as held, v.agency_id as agency
          from public.visits v where v.assigned_member_id = pg_temp.mid('a.carer1')) f
 cross join lateral (values
   ('list_visits', 'public.list_visits(''2027-01-10'', 1)', f.visit, 'visit_list.viewed', 'agency', f.agency,
    '{"from": "2027-01-10", "days": 1, "rows": 3}'::jsonb),
   ('read_visit', format('public.read_visit(%L)', f.visit), f.visit, 'visit.viewed', 'client', f.client,
    jsonb_build_object('visit', f.visit)),
   ('read_client', format('public.read_client(%L)', f.client), f.client, 'client.viewed', 'client', f.client, '{}'),
   ('list_clients', 'public.list_clients()', f.client, 'client_list.viewed', 'agency', f.agency,
    '{"kind": "all", "rows": 1}'),
   ('list_clients_to_schedule', 'public.list_clients_to_schedule()', f.client, 'client_list.viewed', 'agency', f.agency,
    '{"kind": "schedule", "rows": 1}'),
   ('list_held_records', 'public.list_held_records()', f.held, 'held_record_list.viewed', 'agency', f.agency,
    '{"status": "held", "page": "first", "rows": 1}'),
   ('read_held_record', format('public.read_held_record(%L)', f.held), f.held, 'held_record.viewed', 'held_record', f.held,
    jsonb_build_object('held_record', f.held, 'target_table', 'sync_probe', 'client', 'not_known'))
 ) c(fn, q, holds, action, subject_type, subject_id, details);
create table pg_temp.looked as
select k.fn, c.holds, c.log, pg_temp.look('a.coord', c.q) as r, pg_temp.look('a.coord', c.q, true) as broken
  from pg_temp.rpc_kinds k left join pg_temp.logged_calls c on c.fn = k.fn
 where k.kind = 'logged read';

select is(
  (select string_agg(l.fn || ': ' || coalesce(l.r ->> 'error', 'no call or no data'), '; ' order by l.fn)
     from pg_temp.looked l where coalesce(strpos(l.r ->> 'answer', l.holds::text), 0) = 0),
  null,
  'K05 every logged read is called here and returns data (a new one needs a call in pg_temp.logged_calls)');
select is(
  (select jsonb_object_agg(l.fn, l.r -> 'log') from pg_temp.looked l),
  (select jsonb_object_agg(l.fn, l.log) from pg_temp.looked l),
  'K06 each call leaves exactly one log row, with exactly the decided action, subject and details');
select is(
  (select string_agg(l.fn, ', ' order by l.fn) from pg_temp.looked l
    where l.broken ->> 'answer' is not null
       or coalesce(l.broken ->> 'error', '') !~ 'violates check constraint "kharis_broken_log"'),
  null,
  'K07 when the log cannot be written, no logged read gives data');

-- ===== P01-P03: private objects and sequences =====
select is(
  (select coalesce(array_agg(c.relname::text || ' (' || g.role || ')'
                             order by c.relname::text collate "C", g.role), '{}')
     from pg_class c
     cross join unnest(array['anon', 'authenticated']) g(role)
    where c.relnamespace = 'private'::regnamespace
      and c.relkind in ('r', 'p', 'v', 'm', 'f', 'S')
      and case when c.relkind = 'S'
               then has_sequence_privilege(g.role, c.oid, 'usage,select,update')
               else has_table_privilege(g.role, c.oid, 'select,insert,update,delete,truncate,references,trigger')
                    or has_any_column_privilege(g.role, c.oid, 'select,insert,update,references')
          end),
  '{}'::text[],
  'P01 anon and signed-in users hold no privilege on any private table');
select matches(pg_temp.q_as('authenticated', pg_temp.u('a.carer1'),
    'select count(*)::text from private.platform_staff'),
  '^error:permission denied',
  'P02 Carer 1 cannot read private.platform_staff');
select is(
  (select coalesce(array_agg(c.relname::text || ' (' || g.role || ')'
                             order by c.relname::text collate "C", g.role), '{}')
     from pg_class c
     cross join unnest(array['anon', 'authenticated']) g(role)
    where c.relnamespace = 'public'::regnamespace and c.relkind = 'S'
      and has_sequence_privilege(g.role, c.oid, 'usage,select,update')),
  '{}'::text[],
  'P03 anon and signed-in users hold no privilege on any public sequence');

select * from finish();
rollback;
