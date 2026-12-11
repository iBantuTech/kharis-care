-- Task 8: cleanup (migration 16): the two unused helpers are gone, the
-- READ COMMITTED message is generic, and a platform-staff login can never
-- also be a member of an agency, on every path.
-- The message at a stricter isolation level is tested in the isolation files
-- (the level is fixed when a transaction starts). Fake data only. Everything
-- rolls back.
begin;
create extension if not exists pgtap with schema extensions;
select plan(25);

-- ===== Temporary helpers (they disappear when the test ends) =====
-- Fake, deterministic ids from a short name.
create function pg_temp.u(n text) returns uuid language sql immutable as $$
  select md5('kharis-cleanup-' || n)::uuid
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

-- Run statements as postgres (the privileged path: no signed-in user), force
-- the deferred checks to run now, then undo everything.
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

-- ===== Fake data =====
-- Agency A: owner o manages coordinator m1; m1 manages carer k1 (deactivated).
-- Agency Z: no owner yet.
-- ps is platform staff (no membership). ps2, fresh and new1 are plain logins.
insert into auth.users (id, email)
select pg_temp.u(n), n || '@test.local'
  from unnest(array['o', 'm1', 'k1', 'ps', 'ps2', 'fresh', 'new1']) n;

insert into public.agencies (id, name, country_code, time_zone) values
  (pg_temp.u('agencyA'), 'Agency A', 'GB', 'Europe/London'),
  (pg_temp.u('agencyZ'), 'Agency Z', 'GB', 'Europe/London');

insert into private.platform_staff (user_id) values (pg_temp.u('ps'));

do $$
declare r text;
begin
  perform private.create_owner(pg_temp.u('agencyA'), pg_temp.u('o'), 'O');
  perform pg_temp.add_as('o', 'm1', 'coordinator', 'M1');
  perform pg_temp.add_as('m1', 'k1', 'carer', 'K1');
  r := pg_temp.exec_as('authenticated', pg_temp.u('o'),
         format('select public.deactivate_member(%L)', pg_temp.mid('k1')));
  if r <> 'ok:1' then
    raise exception 'fixture: deactivating k1 failed: %', r;
  end if;
end $$;

-- ===== Item 1: the unused helpers are gone =====
select is(to_regprocedure('private.nearest_active_ancestor(uuid)'), null,
  '01 nearest_active_ancestor is dropped');
select is(to_regprocedure('private.move_reports_up(uuid)'), null,
  '02 move_reports_up is dropped');
select isnt(to_regprocedure('private.move_reports_to(uuid, uuid)'), null,
  '03 move_reports_to still exists');
select is(
  (select count(*)::int from pg_proc p
    where p.prosrc ilike '%nearest_active_ancestor%'
       or p.prosrc ilike '%move_reports_up%'),
  0,
  '04 no function body mentions either dropped helper');

-- ===== Item 2: the READ COMMITTED message is generic =====
select is(
  (select position('staff tree' in lower(p.prosrc))
     from pg_proc p where p.oid = 'private.assert_read_committed()'::regprocedure),
  0,
  '05 assert_read_committed no longer mentions the staff tree');
select ok(
  (select p.prosrc like '%This request must run under READ COMMITTED, not %'
     from pg_proc p where p.oid = 'private.assert_read_committed()'::regprocedure),
  '06 assert_read_committed carries the new message');
select lives_ok(
  'select private.assert_read_committed()',
  '07 at READ COMMITTED it passes quietly, as before');

-- ===== Item 3: platform staff are never agency members =====
select has_trigger('public', 'memberships', 'memberships_platform_staff_guard',
  '08 the guard trigger exists on memberships');
select has_trigger('private', 'platform_staff', 'platform_staff_member_guard',
  '09 the guard trigger exists on platform_staff');

-- Refused: a platform-staff login cannot become a member.
select is(
  pg_temp.exec_as('authenticated', pg_temp.u('o'),
    format('select public.add_member(%L, %L, %L)', pg_temp.u('ps'), 'carer', 'PS')),
  'error:A platform staff login cannot be a member of an agency',
  '10 add_member refuses a platform-staff login');
select is(
  pg_temp.try(format('select private.create_owner(%L, %L, %L)',
    pg_temp.u('agencyZ'), pg_temp.u('ps'), 'PS')),
  'error:A platform staff login cannot be a member of an agency',
  '11 create_owner (privileged path) refuses a platform-staff login');
select is(
  pg_temp.try(format(
    'insert into public.memberships (user_id, agency_id, role, status, full_name, managed_by, priority)
     values (%L, %L, %L, %L, %L, %L, null)',
    pg_temp.u('ps'), pg_temp.u('agencyA'), 'carer', 'active', 'PS', pg_temp.mid('m1'))),
  'error:A platform staff login cannot be a member of an agency',
  '12 a direct membership insert (privileged path) is refused');
select is(
  pg_temp.try(format('update public.memberships set user_id = %L where id = %L',
    pg_temp.u('ps'), pg_temp.mid('m1'))),
  'error:A platform staff login cannot be a member of an agency',
  '13 moving a membership onto a platform-staff login (privileged path) is refused');
select is(
  (select count(*)::int from public.memberships m where m.user_id = pg_temp.u('ps')),
  0,
  '14 the platform-staff login holds no membership after the refusals');

-- Refused: a member cannot become platform staff.
select is(
  pg_temp.try(format('insert into private.platform_staff (user_id) values (%L)', pg_temp.u('m1'))),
  'error:A member of an agency cannot be made platform staff',
  '15 an active member cannot be made platform staff');
select is(
  pg_temp.try(format('insert into private.platform_staff (user_id) values (%L)', pg_temp.u('k1'))),
  'error:A member of an agency cannot be made platform staff',
  '16 a deactivated member cannot be made platform staff');
select is(
  pg_temp.try(format('update private.platform_staff set user_id = %L where user_id = %L',
    pg_temp.u('m1'), pg_temp.u('ps'))),
  'error:A member of an agency cannot be made platform staff',
  '17 moving a platform-staff row onto a member''s login is refused');

-- Still allowed: normal changes on both sides.
select is(
  pg_temp.exec_as('authenticated', pg_temp.u('o'),
    format('select public.add_member(%L, %L, %L)', pg_temp.u('new1'), 'carer', 'New One')),
  'ok:1',
  '18 add_member still adds a normal login');
select is(
  pg_temp.try(format('insert into private.platform_staff (user_id) values (%L)', pg_temp.u('ps2'))),
  'ok',
  '19 a plain login can still be made platform staff');
select is(
  pg_temp.try(format('update public.memberships set user_id = %L where id = %L',
    pg_temp.u('fresh'), pg_temp.mid('k1'))),
  'ok',
  '20 a membership can still move to a plain login (privileged path)');
select is(
  pg_temp.try(format('delete from private.platform_staff where user_id = %L', pg_temp.u('ps'))),
  'ok',
  '21 a platform-staff row can still be removed');

-- Nobody can run the guard functions through the API.
select ok(not has_function_privilege('authenticated',
  'private.guard_membership_not_platform_staff()', 'execute'),
  '22 authenticated cannot run the memberships guard');
select ok(not has_function_privilege('anon',
  'private.guard_membership_not_platform_staff()', 'execute'),
  '23 anon cannot run the memberships guard');
select ok(not has_function_privilege('authenticated',
  'private.guard_platform_staff_not_member()', 'execute'),
  '24 authenticated cannot run the platform-staff guard');
select ok(not has_function_privilege('anon',
  'private.guard_platform_staff_not_member()', 'execute'),
  '25 anon cannot run the platform-staff guard');

select * from finish();
rollback;
