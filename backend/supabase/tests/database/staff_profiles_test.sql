-- Task 7: the staff_profiles table (migration 14): protection, row checks,
-- and who sees what. Rules: backend/docs/staff-profiles.md.
-- Fake data only (Ofcom drama numbers, @test.local). Everything rolls back.
begin;
create extension if not exists pgtap with schema extensions;
select plan(40);

-- ===== Temporary helpers (they disappear when the test ends) =====
-- Fake, deterministic ids from a short name.
create function pg_temp.u(n text) returns uuid language sql immutable as $$
  select md5('kharis-sp-' || n)::uuid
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

-- Run statements as postgres (the SQL editor), force the deferred checks to
-- run now, then undo everything. Returns 'ok' or 'error:<message>'.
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

-- A valid fake profile in Agency A for carer b1j (who has none yet).
create function pg_temp.base() returns jsonb language sql stable as $$
  select jsonb_build_object(
    'membership_id', pg_temp.mid('b1j'), 'agency_id', pg_temp.u('agencyA'),
    'phone', '+44 7700 900123', 'contracted_hours_per_week', 37.5,
    'weekly_hour_limit', 48, 'created_at', now(), 'updated_at', now())
$$;

-- The insert statement for the base profile with some fields changed.
create function pg_temp.ins(changes jsonb) returns text language sql stable as $$
  select format(
    'insert into public.staff_profiles select * from jsonb_populate_record(null::public.staff_profiles, %L::jsonb)',
    pg_temp.base() || changes)
$$;

-- How many profiles a signed-in user sees through the API.
create function pg_temp.seen(n text) returns text language sql as $$
  select pg_temp.q_as('authenticated', pg_temp.u(n), 'select count(*)::text from public.staff_profiles')
$$;

-- ===== Fake data =====
-- Agency A: owner a manages admin p and managers b and c.
--   b manages coordinators b1 and b2 (deactivated); b1 manages carers b1k
--   and b1j. c manages coordinator c1; c1 manages carer c1k.
-- Agency X: owner x manages coordinator x1.
-- ps is platform staff (no membership).
-- Profiles: everyone in Agency A except b1j (9, the deactivated b2 included);
--   x1 in Agency X (1).
insert into auth.users (id, email)
select pg_temp.u(n), n || '@test.local'
  from unnest(array['a', 'p', 'b', 'c', 'b1', 'b2', 'b1k', 'b1j', 'c1', 'c1k',
                    'x', 'x1', 'ps']) n;

insert into public.agencies (id, name, country_code, time_zone) values
  (pg_temp.u('agencyA'), 'Agency A', 'GB', 'Europe/London'),
  (pg_temp.u('agencyX'), 'Agency X', 'GB', 'Europe/London');

insert into private.platform_staff (user_id) values (pg_temp.u('ps'));

do $$
begin
  perform private.create_owner(pg_temp.u('agencyA'), pg_temp.u('a'), 'A');
  perform pg_temp.add_as('a', 'p', 'admin', 'P');
  perform pg_temp.add_as('a', 'b', 'registered_manager', 'B');
  perform pg_temp.add_as('a', 'c', 'registered_manager', 'C');
  perform pg_temp.add_as('b', 'b1', 'coordinator', 'B1');
  perform pg_temp.add_as('b', 'b2', 'coordinator', 'B2');
  perform pg_temp.add_as('b1', 'b1k', 'carer', 'B1K');
  perform pg_temp.add_as('b1', 'b1j', 'carer', 'B1J');
  perform pg_temp.add_as('c', 'c1', 'coordinator', 'C1');
  perform pg_temp.add_as('c1', 'c1k', 'carer', 'C1K');
  perform private.create_owner(pg_temp.u('agencyX'), pg_temp.u('x'), 'X');
  perform pg_temp.add_as('x', 'x1', 'coordinator', 'X1');
end $$;

-- Operator path: b2 is deactivated (no reports, no clients).
update public.memberships set status = 'deactivated', deactivated_at = now()
 where user_id = pg_temp.u('b2');

-- Fixture profiles, on the operator path (the functions come in migration 15).
insert into public.staff_profiles
  (membership_id, agency_id, phone, contracted_hours_per_week, weekly_hour_limit)
select pg_temp.mid(t.n), pg_temp.u('agencyA'), '+44 7700 900' || lpad(t.i::text, 3, '0'), 37.5, 48
  from unnest(array['a', 'p', 'b', 'c', 'b1', 'b2', 'b1k', 'c1', 'c1k'])
       with ordinality t(n, i);
insert into public.staff_profiles
  (membership_id, agency_id, phone, contracted_hours_per_week, weekly_hour_limit)
values (pg_temp.mid('x1'), pg_temp.u('agencyX'), '+44 7700 900999', 20, 30);

-- Run every pending deferred check once now, so the tests below start clean.
set constraints all immediate;
set constraints all deferred;

-- ===== P01-P11: protection =====
select ok(pg_temp.exec_as('authenticated', pg_temp.u('a'),
    format('insert into public.staff_profiles (membership_id, agency_id) values (%L, %L)',
           pg_temp.mid('b1j'), pg_temp.u('agencyA'))) like '%permission denied%',
  'P01 a signed-in user (the owner) cannot insert a profile directly');
select ok(pg_temp.exec_as('authenticated', pg_temp.u('a'),
    'update public.staff_profiles set phone = null') like '%permission denied%',
  'P02 a signed-in user cannot update profiles directly');
select ok(pg_temp.exec_as('authenticated', pg_temp.u('a'),
    'delete from public.staff_profiles') like '%permission denied%',
  'P03 a signed-in user (the owner) cannot delete profiles');
select ok(pg_temp.exec_as('anon', null, 'select 1 from public.staff_profiles') like '%permission denied%',
  'P04 anon cannot read profiles');
select ok(pg_temp.exec_as('service_role', null,
    format('delete from public.staff_profiles where membership_id = %L', pg_temp.mid('b1k')))
    like '%permission denied%',
  'P05 the service role cannot delete a profile');
select ok(pg_temp.exec_as('service_role', null, 'truncate public.staff_profiles') like '%permission denied%',
  'P06 the service role cannot truncate profiles');
select is(pg_temp.q_as('service_role', null,
    format('select count(*)::text from public.staff_profiles where agency_id in (%L, %L)',
           pg_temp.u('agencyA'), pg_temp.u('agencyX'))),
  'ok:10',
  'P07 the service role can read every profile');
select ok(has_table_privilege('service_role', 'public.staff_profiles', 'select')
      and has_table_privilege('service_role', 'public.staff_profiles', 'insert')
      and has_table_privilege('service_role', 'public.staff_profiles', 'update'),
  'P08 the service role keeps select, insert and update for operator repairs');
select ok((select c.relrowsecurity from pg_class c where c.oid = 'public.staff_profiles'::regclass),
  'P09 row-level security is on for staff_profiles');
select ok(not has_table_privilege('authenticated', 'public.staff_profiles', 'insert')
      and not has_table_privilege('authenticated', 'public.staff_profiles', 'delete')
      and not has_any_column_privilege('authenticated', 'public.staff_profiles', 'update')
      and not has_any_column_privilege('anon', 'public.staff_profiles', 'select'),
  'P10 no insert, update or delete grant for signed-in users, nothing for anon');
select ok(pg_temp.exec_as('service_role', null,
    format('update public.staff_profiles set membership_id = %L where membership_id = %L',
           pg_temp.mid('b1j'), pg_temp.mid('b1k')))
    like '%A staff profile''s member cannot be changed%'
      and pg_temp.try(format('update public.staff_profiles set membership_id = %L where membership_id = %L',
                             pg_temp.mid('b1j'), pg_temp.mid('b1k')))
          = 'error:A staff profile''s member cannot be changed',
  'P11 a profile''s member cannot be changed, by the service role or in the SQL editor');

-- ===== C01-C15: row checks =====
select ok(pg_temp.try(pg_temp.ins('{"phone": "07700 9OO123"}')) like '%staff_profiles_phone_check%',
  'C01 a phone with letters is refused');
select ok(pg_temp.try(pg_temp.ins('{"phone": "770090"}')) like '%staff_profiles_phone_check%',
  'C02 a phone of 6 characters is refused');
select ok(pg_temp.try(pg_temp.ins('{"phone": "+44 7700 900123 45678"}')) like '%staff_profiles_phone_check%',
  'C03 a phone of 21 characters is refused');
select ok(pg_temp.try(pg_temp.ins('{"phone": "770 090"}')) like '%staff_profiles_phone_check%',
  'C04 a phone of 7 characters with only 6 digits is refused');
select ok(pg_temp.try(pg_temp.ins('{"phone": " 07700 900123"}')) like '%staff_profiles_phone_check%',
  'C05 a phone starting with a space is refused');
select ok(pg_temp.try(pg_temp.ins('{"phone": "07700 900123 "}')) like '%staff_profiles_phone_check%',
  'C06 a phone ending with a space is refused');
select ok(pg_temp.try(pg_temp.ins('{"contracted_hours_per_week": -0.5}'))
    like '%staff_profiles_contracted_hours_check%',
  'C07 contracted hours below 0 are refused');
select ok(pg_temp.try(pg_temp.ins('{"contracted_hours_per_week": 168.5}'))
    like '%staff_profiles_contracted_hours_check%',
  'C08 contracted hours above 168 are refused');
select ok(pg_temp.try(pg_temp.ins('{"weekly_hour_limit": 0}'))
    like '%staff_profiles_weekly_hour_limit_check%',
  'C09 a weekly hour limit of 0 is refused');
select ok(pg_temp.try(pg_temp.ins('{"weekly_hour_limit": -1}'))
    like '%staff_profiles_weekly_hour_limit_check%',
  'C10 a negative weekly hour limit is refused');
select ok(pg_temp.try(pg_temp.ins('{"weekly_hour_limit": 168.5}'))
    like '%staff_profiles_weekly_hour_limit_check%',
  'C11 a weekly hour limit above 168 is refused');
select ok(pg_temp.try(pg_temp.ins(jsonb_build_object('membership_id', pg_temp.mid('x'))))
    like '%staff_profiles_membership_same_agency_fkey%',
  'C12 a profile in Agency A for a member of another agency is refused');
select is(pg_temp.try(pg_temp.ins(
    '{"phone": "+44 (0)7700-900123", "contracted_hours_per_week": 40, "weekly_hour_limit": 20}')),
  'ok',
  'C13 a valid profile is accepted, with a limit below the contracted hours (they are not tied)');
select is(pg_temp.try(pg_temp.ins(
    '{"phone": "7700900", "contracted_hours_per_week": 0, "weekly_hour_limit": 168}')),
  'ok',
  'C14 a 7-digit phone, zero contracted hours and a limit of 168 are accepted');
select is(pg_temp.try(pg_temp.ins(
    '{"phone": null, "contracted_hours_per_week": null, "weekly_hour_limit": null}')),
  'ok',
  'C15 a profile with nothing recorded yet is accepted');

-- ===== U01: housekeeping =====
update public.staff_profiles set updated_at = '2000-01-01' where membership_id = pg_temp.mid('b');
select is((select s.updated_at from public.staff_profiles s where s.membership_id = pg_temp.mid('b')), now(),
  'U01 updated_at is stamped by the trigger, not by the writer');

-- ===== V01-V13: who sees what =====
select is(pg_temp.seen('a'), 'ok:9', 'V01 the owner sees all nine of the agency''s profiles');
select is(pg_temp.seen('p'), 'ok:9', 'V02 an admin sees all of the agency''s profiles');
select is(pg_temp.seen('b'), 'ok:9', 'V03 a manager sees all profiles, including another manager''s branch');
select is(pg_temp.seen('c'), 'ok:9', 'V04 the other manager sees all profiles too');
select is(pg_temp.seen('b1'), 'ok:9', 'V05 a coordinator sees all of the agency''s profiles');
select is(pg_temp.q_as('authenticated', pg_temp.u('c1'),
    format('select count(*)::text from public.staff_profiles where membership_id = %L', pg_temp.mid('b1'))),
  'ok:1',
  'V06 a coordinator sees the profile of a sibling branch''s coordinator');
select is(pg_temp.q_as('authenticated', pg_temp.u('b1k'),
    'select string_agg(membership_id::text, '','') from public.staff_profiles'),
  'ok:' || pg_temp.mid('b1k')::text,
  'V07 a carer sees exactly one profile: their own');
select is(pg_temp.seen('b1j'), 'ok:0', 'V08 a carer with no profile sees none');
select is(pg_temp.seen('b2'), 'ok:0', 'V09 a deactivated member sees none, not even their own');
select is(pg_temp.seen('x'), 'ok:1', 'V10 another agency''s owner sees only their own agency''s profile');
select is(pg_temp.q_as('authenticated', pg_temp.u('x1'),
    format('select count(*)::text from public.staff_profiles where agency_id = %L', pg_temp.u('agencyA'))),
  'ok:0',
  'V11 another agency''s coordinator sees none of Agency A''s profiles');
select ok(pg_temp.q_as('anon', null, 'select count(*)::text from public.staff_profiles') like '%permission denied%',
  'V12 anon sees nothing');
select is(pg_temp.seen('ps'), 'ok:0', 'V13 platform staff see no profiles');

select * from finish();
rollback;
