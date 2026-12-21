-- Task 9: the throwaway sync_probe table (migration 18): the helper, protection,
-- who sees what, who may add what, and the restricted powersync publication;
-- and the writer fence on inserts (migration 19).
-- Docs: backend/docs/sync-probe.md. Fake data only (@test.local). Everything rolls back.
begin;
create extension if not exists pgtap with schema extensions;
select plan(60);

-- ===== Temporary helpers (they disappear when the test ends) =====
-- Fake, deterministic ids from a short name.
create function pg_temp.u(n text) returns uuid language sql immutable as $$
  select md5('kharis-sync-' || n)::uuid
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

-- Same as exec_as, but returns 'ok' or the error's SQLSTATE code.
create function pg_temp.state_as(r text, uid uuid, q text) returns text
language plpgsql as $$
declare msg text;
begin
  perform set_config('request.jwt.claims',
    json_build_object('sub', uid, 'role', r)::text, true);
  begin
    execute 'set local role ' || quote_ident(r);
    execute q;
    msg := 'ok';
  exception when others then
    msg := sqlstate;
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

-- Run statements as postgres (the SQL editor), then undo everything.
-- Returns 'ok' or 'error:<message>'.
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

-- The insert statement the phone's upload sends (created_at left to the server).
create function pg_temp.ins(id uuid, ag uuid, mem uuid, note text, corr uuid default null)
returns text language sql immutable as $$
  select format(
    'insert into public.sync_probe (id, agency_id, membership_id, note, corrects, device_created_at) '
    'values (%L, %L, %L, %L, %L, now())', id, ag, mem, note, corr)
$$;

-- How many rows a signed-in user sees through the API.
create function pg_temp.seen(n text) returns text language sql as $$
  select pg_temp.q_as('authenticated', pg_temp.u(n), 'select count(*)::text from public.sync_probe')
$$;

-- ===== Fake data =====
-- Agency A: owner a manages manager m; m manages coordinator co; co manages
--   carers k1, k2 and kd (kd deactivated on the operator path).
-- Agency B: owner b manages carer bk.
-- ps is platform staff (no membership).
-- Fixture rows (operator path): one each for a, co, k1, k2, kd in Agency A (5);
--   one each for b and bk in Agency B (2). m has none.
insert into auth.users (id, email)
select pg_temp.u(n), n || '@test.local'
  from unnest(array['a', 'm', 'co', 'k1', 'k2', 'kd', 'b', 'bk', 'ps']) n;

insert into public.agencies (id, name, country_code, time_zone) values
  (pg_temp.u('agencyA'), 'Agency A', 'GB', 'Europe/London'),
  (pg_temp.u('agencyB'), 'Agency B', 'GB', 'Europe/London');

insert into private.platform_staff (user_id) values (pg_temp.u('ps'));

do $$
begin
  perform private.create_owner(pg_temp.u('agencyA'), pg_temp.u('a'), 'A');
  perform pg_temp.add_as('a', 'm', 'registered_manager', 'M');
  perform pg_temp.add_as('m', 'co', 'coordinator', 'CO');
  perform pg_temp.add_as('co', 'k1', 'carer', 'K1');
  perform pg_temp.add_as('co', 'k2', 'carer', 'K2');
  perform pg_temp.add_as('co', 'kd', 'carer', 'KD');
  perform private.create_owner(pg_temp.u('agencyB'), pg_temp.u('b'), 'B');
  perform pg_temp.add_as('b', 'bk', 'carer', 'BK');
end $$;

insert into public.sync_probe (id, agency_id, membership_id, note, device_created_at)
select pg_temp.u('row-' || t.n), pg_temp.u(t.ag), pg_temp.mid(t.n), 'fixture ' || t.n, now()
  from (values ('a', 'agencyA'), ('co', 'agencyA'), ('k1', 'agencyA'), ('k2', 'agencyA'),
               ('kd', 'agencyA'), ('b', 'agencyB'), ('bk', 'agencyB')) t(n, ag);

-- Operator path: kd is deactivated (a carer with no reports and no clients).
update public.memberships set status = 'deactivated', deactivated_at = now()
 where user_id = pg_temp.u('kd');

-- Run every pending deferred check once now, so the tests below start clean.
set constraints all immediate;
set constraints all deferred;

-- ===== H01-H05: the helper current_membership_id =====
select is(pg_temp.q_as('authenticated', pg_temp.u('k1'), 'select private.current_membership_id()::text'),
  'ok:' || pg_temp.mid('k1'),
  'H01 a carer gets their own membership id');
select is(pg_temp.q_as('authenticated', pg_temp.u('co'), 'select private.current_membership_id()::text'),
  'ok:' || pg_temp.mid('co'),
  'H02 a coordinator gets their own membership id');
select is(pg_temp.q_as('authenticated', pg_temp.u('kd'), 'select private.current_membership_id()::text'),
  'ok:',
  'H03 a deactivated member gets nothing');
select is(pg_temp.q_as('authenticated', pg_temp.u('ps'), 'select private.current_membership_id()::text'),
  'ok:',
  'H04 platform staff (no membership) get nothing');
select ok(has_function_privilege('authenticated', 'private.current_membership_id()', 'execute')
      and not has_function_privilege('anon', 'private.current_membership_id()', 'execute'),
  'H05 signed-in users may call the helper, anon may not');

-- ===== P01-P15: protection =====
select ok((select c.relrowsecurity from pg_class c where c.oid = 'public.sync_probe'::regclass),
  'P01 row-level security is on for sync_probe');
select ok(has_column_privilege('authenticated', 'public.sync_probe', 'note', 'insert')
      and has_column_privilege('authenticated', 'public.sync_probe', 'created_at', 'select')
      and not has_column_privilege('authenticated', 'public.sync_probe', 'created_at', 'insert')
      and not has_any_column_privilege('authenticated', 'public.sync_probe', 'update')
      and not has_table_privilege('authenticated', 'public.sync_probe', 'delete')
      and not has_table_privilege('authenticated', 'public.sync_probe', 'truncate'),
  'P02 signed-in users may read and add (not created_at), never update, delete or truncate');
select ok(not has_any_column_privilege('anon', 'public.sync_probe', 'select')
      and not has_any_column_privilege('anon', 'public.sync_probe', 'insert'),
  'P03 anon has nothing');
select ok(has_table_privilege('service_role', 'public.sync_probe', 'select')
      and not has_any_column_privilege('service_role', 'public.sync_probe', 'insert')
      and not has_any_column_privilege('service_role', 'public.sync_probe', 'update')
      and not has_table_privilege('service_role', 'public.sync_probe', 'delete')
      and not has_table_privilege('service_role', 'public.sync_probe', 'truncate'),
  'P04 the service role may read only');
select ok(pg_temp.exec_as('authenticated', pg_temp.u('k1'),
    format('update public.sync_probe set note = %L where id = %L', 'changed', pg_temp.u('row-k1')))
    like '%permission denied%',
  'P05 a carer cannot update their own row');
select ok(pg_temp.exec_as('authenticated', pg_temp.u('a'), 'delete from public.sync_probe')
    like '%permission denied%',
  'P06 the owner cannot delete rows');
select ok(pg_temp.exec_as('service_role', null,
    format('update public.sync_probe set note = %L where id = %L', 'changed', pg_temp.u('row-k1')))
    like '%permission denied%',
  'P07 the service role cannot update a row');
select ok(pg_temp.exec_as('service_role', null,
    format('delete from public.sync_probe where id = %L', pg_temp.u('row-k1')))
    like '%permission denied%',
  'P08 the service role cannot delete a row');
select ok(pg_temp.exec_as('service_role', null,
    pg_temp.ins(pg_temp.u('new-sr'), pg_temp.u('agencyA'), pg_temp.mid('k1'), 'from the service role'))
    like '%permission denied%',
  'P09 the service role cannot insert a row');
select ok(pg_temp.exec_as('service_role', null, 'truncate public.sync_probe')
    like '%permission denied%',
  'P10 the service role cannot truncate');
select is(pg_temp.try(format('update public.sync_probe set note = %L where id = %L',
                             'changed', pg_temp.u('row-k1'))),
  'error:Sync probe rows cannot be changed or deleted',
  'P11 postgres (the SQL editor) cannot update a row: the trigger refuses');
select is(pg_temp.try(format('delete from public.sync_probe where id = %L', pg_temp.u('row-k1'))),
  'error:Sync probe rows cannot be changed or deleted',
  'P12 postgres cannot delete a row: the trigger refuses');
select is(pg_temp.try('truncate public.sync_probe'),
  'error:Sync probe rows cannot be changed or deleted',
  'P13 postgres cannot truncate: the trigger refuses');
select ok(pg_temp.exec_as('anon', null,
    pg_temp.ins(pg_temp.u('new-anon'), pg_temp.u('agencyA'), pg_temp.mid('k1'), 'from anon'))
    like '%permission denied%',
  'P14 anon cannot insert');
select is(pg_temp.q_as('service_role', null,
    format('select count(*)::text from public.sync_probe where agency_id in (%L, %L)',
           pg_temp.u('agencyA'), pg_temp.u('agencyB'))),
  'ok:7',
  'P15 the service role can read every row');

-- ===== V01-V10: who sees what (fixture rows only; nothing added yet) =====
select is(pg_temp.seen('a'), 'ok:5', 'V01 the owner sees all of their agency''s rows');
select is(pg_temp.seen('m'), 'ok:5', 'V02 a manager sees all of their agency''s rows');
select is(pg_temp.seen('co'), 'ok:5', 'V03 a coordinator sees all of their agency''s rows');
select is(pg_temp.q_as('authenticated', pg_temp.u('k1'),
    'select string_agg(id::text, '','') from public.sync_probe'),
  'ok:' || pg_temp.u('row-k1'),
  'V04 a carer sees only their own row');
select is(pg_temp.q_as('authenticated', pg_temp.u('k2'),
    'select string_agg(id::text, '','') from public.sync_probe'),
  'ok:' || pg_temp.u('row-k2'),
  'V05 another carer sees only their own row');
select is(pg_temp.seen('kd'), 'ok:0', 'V06 a deactivated member sees none, not even their own');
select is(pg_temp.seen('b'), 'ok:2', 'V07 the other agency''s owner sees only their own agency''s rows');
select is(pg_temp.q_as('authenticated', pg_temp.u('bk'),
    'select string_agg(id::text, '','') from public.sync_probe'),
  'ok:' || pg_temp.u('row-bk'),
  'V08 the other agency''s carer sees only their own row');
select is(pg_temp.seen('ps'), 'ok:0', 'V09 platform staff see nothing');
select ok(pg_temp.q_as('anon', null, 'select count(*)::text from public.sync_probe')
    like '%permission denied%',
  'V10 anon sees nothing');

-- ===== I01-I22: adding rows (what the phone's upload does) =====
select is(pg_temp.exec_as('authenticated', pg_temp.u('k1'),
    pg_temp.ins(pg_temp.u('new-k1'), pg_temp.u('agencyA'), pg_temp.mid('k1'), 'first note from the phone')),
  'ok:1',
  'I01 a carer adds a row for their own agency and membership');
select ok(pg_temp.seen('k1') = 'ok:2' and pg_temp.seen('co') = 'ok:6',
  'I02 the carer sees their new row, and so does their coordinator');
select ok(pg_temp.exec_as('authenticated', pg_temp.u('k1'),
    pg_temp.ins(pg_temp.u('bad-1'), pg_temp.u('agencyA'), pg_temp.mid('k2'), 'as someone else'))
    like '%only add notes as yourself%',
  'I03 a carer cannot add a row under another member''s id');
select ok(pg_temp.exec_as('authenticated', pg_temp.u('k1'),
    pg_temp.ins(pg_temp.u('bad-2'), pg_temp.u('agencyB'), pg_temp.mid('k1'), 'wrong agency'))
    like '%only add notes as yourself%',
  'I04 a carer cannot add a row with another agency''s id');
select ok(pg_temp.exec_as('authenticated', pg_temp.u('k1'),
    pg_temp.ins(pg_temp.u('bad-3'), pg_temp.u('agencyB'), pg_temp.mid('bk'), 'into the other agency'))
    like '%only add notes as yourself%',
  'I05 a carer cannot add a row as a member of another agency');
select ok(pg_temp.exec_as('authenticated', pg_temp.u('co'),
    pg_temp.ins(pg_temp.u('bad-4'), pg_temp.u('agencyA'), pg_temp.mid('k1'), 'for my carer'))
    like '%only add notes as yourself%',
  'I06 a coordinator cannot add a row under their carer''s id');
select ok(pg_temp.exec_as('authenticated', pg_temp.u('kd'),
    pg_temp.ins(pg_temp.u('bad-5'), pg_temp.u('agencyA'), pg_temp.mid('kd'), 'after deactivation'))
    like '%Your access changed while this request was running%',
  'I07 a deactivated member cannot add a row');
select ok(pg_temp.exec_as('authenticated', pg_temp.u('ps'),
    pg_temp.ins(pg_temp.u('bad-6'), pg_temp.u('agencyA'), pg_temp.mid('k1'), 'from platform staff'))
    like '%You are not a member of an agency%',
  'I08 platform staff cannot add a row');
select ok(pg_temp.exec_as('authenticated', pg_temp.u('k1'),
    pg_temp.ins(pg_temp.u('bad-7'), pg_temp.u('agencyA'), pg_temp.mid('k1'), '   '))
    like '%sync_probe_note_check%',
  'I09 a note of spaces only is refused');
select ok(pg_temp.exec_as('authenticated', pg_temp.u('k1'),
    pg_temp.ins(pg_temp.u('bad-8'), pg_temp.u('agencyA'), pg_temp.mid('k1'), ''))
    like '%sync_probe_note_check%',
  'I10 an empty note is refused');
select ok(pg_temp.exec_as('authenticated', pg_temp.u('k1'),
    pg_temp.ins(pg_temp.u('bad-9'), pg_temp.u('agencyA'), pg_temp.mid('k1'), repeat('x', 201)))
    like '%sync_probe_note_check%',
  'I11 a note of 201 characters is refused');
select is(pg_temp.exec_as('authenticated', pg_temp.u('k1'),
    pg_temp.ins(pg_temp.u('new-200'), pg_temp.u('agencyA'), pg_temp.mid('k1'), repeat('x', 200))),
  'ok:1',
  'I12 a note of exactly 200 characters is accepted');
select ok(pg_temp.exec_as('authenticated', pg_temp.u('k1'),
    pg_temp.ins(pg_temp.u('bad-10'), pg_temp.u('agencyA'), pg_temp.mid('k1'), E'\t\n '))
    like '%sync_probe_note_check%',
  'I13 a note of tabs and line breaks only is refused');
select ok(pg_temp.exec_as('authenticated', pg_temp.u('k1'),
    format('insert into public.sync_probe (id, agency_id, membership_id, note, device_created_at, created_at) '
           'values (%L, %L, %L, %L, now(), now())',
           pg_temp.u('bad-11'), pg_temp.u('agencyA'), pg_temp.mid('k1'), 'with a server time'))
    like '%permission denied%',
  'I14 a signed-in user cannot set created_at');
select is(pg_temp.state_as('authenticated', pg_temp.u('k1'),
    pg_temp.ins(pg_temp.u('new-k1'), pg_temp.u('agencyA'), pg_temp.mid('k1'), 'first note from the phone')),
  '23505',
  'I15 uploading the same id again fails cleanly with 23505 (the phone treats it as done)');
select is((select count(*)::int from public.sync_probe where id = pg_temp.u('new-k1')), 1,
  'I16 the repeated upload made no second row');
select is(pg_temp.exec_as('authenticated', pg_temp.u('k1'),
    pg_temp.ins(pg_temp.u('fix-own'), pg_temp.u('agencyA'), pg_temp.mid('k1'), 'correction',
                pg_temp.u('row-k1'))),
  'ok:1',
  'I17 a carer adds a correction pointing at their own row');
select is(pg_temp.exec_as('authenticated', pg_temp.u('k1'),
    pg_temp.ins(pg_temp.u('fix-k2'), pg_temp.u('agencyA'), pg_temp.mid('k1'), 'correction',
                pg_temp.u('row-k2'))),
  'ok:1',
  'I18 a correction may point at another row of the same agency');
select ok(pg_temp.exec_as('authenticated', pg_temp.u('k1'),
    pg_temp.ins(pg_temp.u('bad-12'), pg_temp.u('agencyA'), pg_temp.mid('k1'), 'correction',
                pg_temp.u('row-bk')))
    like '%sync_probe_corrects_same_agency_fkey%',
  'I19 a correction cannot point at another agency''s row');
select ok(pg_temp.exec_as('authenticated', pg_temp.u('k1'),
    pg_temp.ins(pg_temp.u('bad-13'), pg_temp.u('agencyA'), pg_temp.mid('k1'), 'correction',
                pg_temp.u('no-such-row')))
    like '%sync_probe_corrects_same_agency_fkey%',
  'I20 a correction cannot point at a row that does not exist');
select ok(pg_temp.exec_as('authenticated', pg_temp.u('k1'),
    pg_temp.ins(pg_temp.u('bad-14'), pg_temp.u('agencyA'), pg_temp.mid('k1'), 'correction',
                pg_temp.u('bad-14')))
    like '%sync_probe_not_own_correction_check%',
  'I21 a row cannot correct itself');
select ok((select created_at = now() from public.sync_probe where id = pg_temp.u('new-k1')),
  'I22 created_at is set by the server');

-- ===== F01-F06: the writer fence (migration 19) =====
-- The race itself (a deactivation at the same moment as an insert) needs two
-- connections and is not covered by any test in the repository yet. The
-- planned two-connection concurrency check script (a later task) should cover it.
-- The fence refuses writers who do not qualify itself (I03-I08 above check
-- its messages); the insert policy stays as a second wall.
select ok(exists (select 1 from information_schema.triggers t
                   where t.event_object_schema = 'public'
                     and t.event_object_table = 'sync_probe'
                     and t.trigger_name = 'sync_probe_fence_writer'
                     and t.action_timing = 'BEFORE'
                     and t.event_manipulation = 'INSERT'
                     and t.action_orientation = 'ROW'),
  'F01 the fence trigger runs before each insert on sync_probe');
select ok((select p.prosecdef and 'search_path=""' = any(p.proconfig)
             from pg_proc p
            where p.oid = 'private.sync_probe_fence_writer()'::regprocedure),
  'F02 the fence function is security definer with an empty search path');
select ok(not has_function_privilege('anon', 'private.sync_probe_fence_writer()', 'execute')
      and not has_function_privilege('authenticated', 'private.sync_probe_fence_writer()', 'execute'),
  'F03 nobody can call the fence function through the API');
select is(pg_temp.exec_as('authenticated', pg_temp.u('co'),
    pg_temp.ins(pg_temp.u('fence-co'), pg_temp.u('agencyA'), pg_temp.mid('co'), 'from a coordinator')),
  'ok:1',
  'F04 a coordinator (agency lock path) still adds their own row');
select is(pg_temp.exec_as('authenticated', pg_temp.u('a'),
    pg_temp.ins(pg_temp.u('fence-a'), pg_temp.u('agencyA'), pg_temp.mid('a'), 'from the owner')),
  'ok:1',
  'F05 the owner (agency lock path) still adds their own row');
select is(pg_temp.try(pg_temp.ins(pg_temp.u('fence-op'), pg_temp.u('agencyA'), pg_temp.mid('kd'),
                                  'operator repair')),
  'ok',
  'F06 the privileged path is not fenced (an operator can add a row for a deactivated member)');

-- ===== B01-B02: the publication =====
select is((select array_agg(t.schemaname || '.' || t.tablename order by t.tablename)
             from pg_publication_tables t where t.pubname = 'powersync'),
  array['public.carer_client_details', 'public.memberships', 'public.sync_probe', 'public.visit_events',
        'public.visit_notes', 'public.visit_task_results', 'public.visit_tasks', 'public.visits']::text[],
  'B01 the powersync publication lists only carer_client_details, memberships, sync_probe, visit_events, '
  'visit_notes, visit_task_results, visit_tasks and visits');
select ok((select not p.puballtables from pg_publication p where p.pubname = 'powersync'),
  'B02 the powersync publication is not for all tables');

select * from finish();
rollback;
