begin;
create extension if not exists pgtap with schema extensions;
select plan(46);

-- ===== Temporary helpers (they disappear when the test ends) =====
create function pg_temp.u(n text) returns uuid language sql immutable as $$
  select (case n
    when 'adminA1'  then 'a1a1a1a1-0000-4000-8000-000000000001'
    when 'adminA2'  then 'a1a1a1a1-0000-4000-8000-000000000002'
    when 'coordA'   then 'a1a1a1a1-0000-4000-8000-000000000003'
    when 'carerA'   then 'a1a1a1a1-0000-4000-8000-000000000004'
    when 'adminB'   then 'b1b1b1b1-0000-4000-8000-000000000001'
    when 'carerB'   then 'b1b1b1b1-0000-4000-8000-000000000002'
    when 'outsider' then 'c0c0c0c0-0000-4000-8000-000000000001'
    when 'staff'    then 'd0d0d0d0-0000-4000-8000-000000000001'
    when 'agencyA'  then 'aaaaaaaa-0000-4000-8000-00000000000a'
    when 'agencyB'  then 'bbbbbbbb-0000-4000-8000-00000000000b'
  end)::uuid
$$;

create function pg_temp.n(i int) returns jsonb language sql immutable as $$
  select jsonb_build_array(jsonb_build_object('n', i))
$$;

-- Run a SELECT as a role and user; returns the rows as json, or {"error": ...}.
create function pg_temp.sel_as(r text, uid uuid, q text) returns jsonb
language plpgsql as $$
declare result jsonb;
begin
  perform set_config('request.jwt.claims',
    case when uid is null then json_build_object('role', r)::text
         else json_build_object('sub', uid, 'role', r)::text end, true);
  begin
    execute 'set local role ' || quote_ident(r);
    execute 'select coalesce(jsonb_agg(t), ''[]''::jsonb) from (' || q || ') t' into result;
  exception when others then
    result := jsonb_build_object('error', sqlerrm);
  end;
  reset role;
  perform set_config('request.jwt.claims', '', true);
  return result;
end $$;

-- Run a write as a role and user; returns 'ok:<rows changed>' or 'error:<message>'.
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

-- ===== Fake data: two agencies, their people, one platform staff member =====
insert into auth.users (id, email) values
  (pg_temp.u('adminA1'),  'admin.a1@test.local'),
  (pg_temp.u('adminA2'),  'admin.a2@test.local'),
  (pg_temp.u('coordA'),   'coord.a@test.local'),
  (pg_temp.u('carerA'),   'carer.a@test.local'),
  (pg_temp.u('adminB'),   'admin.b@test.local'),
  (pg_temp.u('carerB'),   'carer.b@test.local'),
  (pg_temp.u('outsider'), 'outsider@test.local'),
  (pg_temp.u('staff'),    'staff@test.local');

insert into public.agencies (id, name, country_code, time_zone) values
  (pg_temp.u('agencyA'), 'Agency A', 'GB', 'Europe/London'),
  (pg_temp.u('agencyB'), 'Agency B', 'GB', 'Europe/London');

insert into public.memberships (user_id, agency_id, role, full_name) values
  (pg_temp.u('adminA1'), pg_temp.u('agencyA'), 'admin', 'Admin A1'),
  (pg_temp.u('adminA2'), pg_temp.u('agencyA'), 'admin', 'Admin A2'),
  (pg_temp.u('coordA'),  pg_temp.u('agencyA'), 'coordinator', 'Coordinator A'),
  (pg_temp.u('carerA'),  pg_temp.u('agencyA'), 'carer', 'Carer A'),
  (pg_temp.u('adminB'),  pg_temp.u('agencyB'), 'admin', 'Admin B'),
  (pg_temp.u('carerB'),  pg_temp.u('agencyB'), 'carer', 'Carer B');

insert into private.platform_staff (user_id) values (pg_temp.u('staff'));

-- ===== 1-3: setup behaviour =====
select is((select count(*)::int from public.role_surface_settings
           where agency_id = pg_temp.u('agencyA')), 4,
  '01 a new agency gets four role surface rows');
select is((select allow_dashboard from public.role_surface_settings
           where agency_id = pg_temp.u('agencyA') and role = 'carer'), false,
  '02 carers default to app only');
select throws_ok($$insert into public.agencies (name, country_code, time_zone)
                   values ('Zone test', 'GB', 'Mars/Olympus')$$,
  'P0001', 'Unknown time zone: Mars/Olympus', '03 an invalid time zone is rejected');

-- ===== 4-15: reads cannot cross the agency boundary =====
select is(pg_temp.sel_as('authenticated', pg_temp.u('adminA1'),
    'select id from public.agencies order by id'),
  jsonb_build_array(jsonb_build_object('id', pg_temp.u('agencyA'))),
  '04 admin A sees only agency A');
select is(pg_temp.sel_as('authenticated', pg_temp.u('carerB'),
    format('select id from public.agencies where id = %L', pg_temp.u('agencyA'))),
  '[]'::jsonb, '05 carer B cannot see agency A');
select is(pg_temp.sel_as('authenticated', pg_temp.u('adminB'),
    format('select id from public.memberships where agency_id = %L', pg_temp.u('agencyA'))),
  '[]'::jsonb, '06 admin B cannot read agency A memberships');
select is(pg_temp.sel_as('authenticated', pg_temp.u('carerA'),
    'select count(*)::int as n from public.memberships'),
  pg_temp.n(1), '07 a carer sees only their own membership');
select is(pg_temp.sel_as('authenticated', pg_temp.u('coordA'),
    'select count(*)::int as n from public.memberships'),
  pg_temp.n(4), '08 a coordinator sees all four memberships of agency A');
select is(pg_temp.sel_as('authenticated', pg_temp.u('adminA1'),
    format('select count(*)::int as n from public.agency_settings where agency_id = %L', pg_temp.u('agencyB'))),
  pg_temp.n(0), '09 admin A cannot see agency B settings');
select is(pg_temp.sel_as('authenticated', pg_temp.u('adminA1'),
    format('select count(*)::int as n from public.role_surface_settings where agency_id = %L', pg_temp.u('agencyB'))),
  pg_temp.n(0), '10 admin A cannot see agency B surface settings');
select is(pg_temp.sel_as('authenticated', pg_temp.u('outsider'),
    'select count(*)::int as n from public.agencies'),
  pg_temp.n(0), '11 a user with no membership sees no agencies');
select is(pg_temp.sel_as('authenticated', pg_temp.u('outsider'),
    'select count(*)::int as n from public.memberships'),
  pg_temp.n(0), '12 a user with no membership sees no memberships');
select is(pg_temp.sel_as('authenticated', pg_temp.u('outsider'),
    $q$select count(*)::int as n from public.country_settings where country_code = 'GB'$q$),
  pg_temp.n(1), '13 any signed-in user can read country settings');
select ok(coalesce(pg_temp.sel_as('anon', null,
    'select count(*) from public.agencies') ->> 'error', '') like 'permission denied%',
  '14 anonymous users cannot read agencies');
select ok(coalesce(pg_temp.sel_as('anon', null,
    'select private.current_agency_id()') ->> 'error', '') like 'permission denied%',
  '15 anonymous users cannot call the private helpers');

-- ===== 16-28: writes and privilege escalation =====
select is(pg_temp.exec_as('authenticated', pg_temp.u('adminB'),
    format($q$update public.agencies set name = 'hacked' where id = %L$q$, pg_temp.u('agencyA'))),
  'ok:0', '16 admin B cannot rename agency A');
select is((select name from public.agencies where id = pg_temp.u('agencyA')),
  'Agency A', '17 agency A name is unchanged');
select is(pg_temp.exec_as('authenticated', pg_temp.u('coordA'),
    format($q$update public.agencies set name = 'renamed' where id = %L$q$, pg_temp.u('agencyA'))),
  'ok:0', '18 a coordinator cannot rename their own agency');
select is(pg_temp.exec_as('authenticated', pg_temp.u('carerA'),
    format($q$update public.memberships set role = 'admin' where user_id = %L$q$, pg_temp.u('carerA'))),
  'ok:0', '19 a carer cannot promote themselves');
select is((select role::text from public.memberships where user_id = pg_temp.u('carerA')),
  'carer', '20 the carer is still a carer');
select ok(pg_temp.exec_as('authenticated', pg_temp.u('adminA1'),
    format($q$update public.memberships set agency_id = %L where user_id = %L$q$,
           pg_temp.u('agencyB'), pg_temp.u('carerA'))) like 'error:permission denied%',
  '21 an admin cannot move a membership to another agency');
select ok(pg_temp.exec_as('authenticated', pg_temp.u('adminA1'),
    format($q$update public.memberships set user_id = %L where user_id = %L$q$,
           pg_temp.u('outsider'), pg_temp.u('carerA'))) like 'error:permission denied%',
  '22 an admin cannot reassign a membership to another login');
select ok(pg_temp.exec_as('authenticated', pg_temp.u('adminA1'),
    format($q$insert into public.memberships (user_id, agency_id, role) values (%L, %L, 'admin')$q$,
           pg_temp.u('outsider'), pg_temp.u('agencyA'))) like 'error:permission denied%',
  '23 nobody can insert memberships through the API');
select ok(pg_temp.exec_as('authenticated', pg_temp.u('adminA1'),
    format($q$delete from public.memberships where user_id = %L$q$, pg_temp.u('carerA')))
    like 'error:permission denied%',
  '24 nobody can delete memberships through the API');
select ok(pg_temp.exec_as('authenticated', pg_temp.u('adminA1'),
    $q$insert into public.agencies (name, country_code, time_zone) values ('X', 'GB', 'Europe/London')$q$)
    like 'error:permission denied%',
  '25 nobody can create agencies through the API');
select is(pg_temp.exec_as('authenticated', pg_temp.u('adminA1'),
    format($q$update public.memberships set role = 'carer' where agency_id = %L$q$, pg_temp.u('agencyB'))),
  'ok:0', '26 admin A cannot change agency B memberships');
select is((select role::text || '/' || status from public.memberships where user_id = pg_temp.u('adminB')),
  'admin/active', '27 admin B is unchanged');
select ok(coalesce(pg_temp.sel_as('authenticated', pg_temp.u('adminA1'),
    'select count(*) from private.platform_staff') ->> 'error', '') like 'permission denied%',
  '28 the platform staff table is unreachable from the API');

-- ===== 29-31: platform staff =====
select is(pg_temp.sel_as('authenticated', pg_temp.u('staff'),
    format('select count(*)::int as n from public.agencies where id in (%L, %L)',
           pg_temp.u('agencyA'), pg_temp.u('agencyB'))),
  pg_temp.n(2), '29 platform staff can read agency configuration');
select is(pg_temp.sel_as('authenticated', pg_temp.u('staff'),
    'select count(*)::int as n from public.memberships'),
  pg_temp.n(0), '30 platform staff cannot read membership records');
select is(pg_temp.exec_as('authenticated', pg_temp.u('staff'),
    format($q$update public.agencies set name = 'staff edit' where id = %L$q$, pg_temp.u('agencyA'))),
  'ok:0', '31 platform staff cannot edit an agency');

-- ===== 32-37: the last-admin guard (these change data, so they run last) =====
select ok(pg_temp.exec_as('authenticated', pg_temp.u('adminB'),
    format($q$update public.memberships set role = 'coordinator' where user_id = %L$q$, pg_temp.u('adminB')))
    like '%at least one active admin%',
  '32 the only admin cannot demote themselves');
select ok(pg_temp.exec_as('authenticated', pg_temp.u('adminB'),
    format($q$update public.memberships set status = 'deactivated' where user_id = %L$q$, pg_temp.u('adminB')))
    like '%at least one active admin%',
  '33 the only admin cannot deactivate themselves');
select is(pg_temp.exec_as('authenticated', pg_temp.u('adminA1'),
    format($q$update public.memberships set status = 'deactivated' where user_id = %L$q$, pg_temp.u('adminA2'))),
  'ok:1', '34 an admin can deactivate another admin while a second one remains');
select ok(pg_temp.exec_as('authenticated', pg_temp.u('adminA1'),
    format($q$update public.memberships set status = 'deactivated' where user_id = %L$q$, pg_temp.u('adminA1')))
    like '%at least one active admin%',
  '35 the last remaining admin cannot deactivate themselves');
select lives_ok(format($q$update public.memberships set status = 'deactivated' where user_id = %L$q$,
                       pg_temp.u('adminB')),
  '36 the privileged path can still deactivate the last admin (recovery)');
select is(pg_temp.sel_as('authenticated', pg_temp.u('adminB'),
    'select count(*)::int as n from public.agencies'),
  pg_temp.n(0), '37 a deactivated member loses access at once');

-- ===== 38-45: stale authority, settings fencing, containment =====
-- (adminA2 was deactivated in test 34; adminA1 is the last active admin of A.)
-- These run as 'postgres' so row-level security is bypassed: they prove the
-- triggers hold even when a policy decision was made from an old snapshot.
select ok(
  pg_temp.exec_as('postgres', pg_temp.u('adminA2'),
    format($q$update public.memberships set status = 'active' where user_id = %L$q$, pg_temp.u('adminA2')))
    like '%admin access changed%',
  '38 a deactivated admin cannot reactivate themselves, even with RLS bypassed');

select ok(
  pg_temp.exec_as('postgres', pg_temp.u('adminA1'),
    format($q$update public.memberships set full_name = 'x' where user_id = %L$q$, pg_temp.u('carerB')))
    like 'error:%',
  '39 an admin of A cannot write agency B rows, even with RLS bypassed');

select is(
  pg_temp.exec_as('postgres', pg_temp.u('adminA1'),
    format($q$update public.memberships set full_name = 'x' where user_id = %L$q$, pg_temp.u('carerA'))),
  'ok:1', '40 a legitimate admin write is unaffected');

select ok(
  pg_temp.exec_as('postgres', pg_temp.u('adminA2'),
    format($q$update public.agency_settings set geo_radius_m = 200 where agency_id = %L$q$, pg_temp.u('agencyA')))
    like '%admin access changed%',
  '41 a deactivated admin cannot change agency settings');

select is(
  pg_temp.exec_as('postgres', pg_temp.u('adminA1'),
    format($q$update public.agency_settings set geo_radius_m = 200 where agency_id = %L$q$, pg_temp.u('agencyA'))),
  'ok:1', '42 an active admin can change agency settings');

select is(private.contain_agency(pg_temp.u('agencyA')), 3,
  '43 containment deactivates every remaining member of the agency');

select is(pg_temp.sel_as('authenticated', pg_temp.u('adminA1'),
    'select count(*)::int as n from public.agencies'),
  pg_temp.n(0), '44 a contained agency loses access at once');

select ok(coalesce(pg_temp.sel_as('authenticated', pg_temp.u('adminA1'),
    format('select private.contain_agency(%L)', pg_temp.u('agencyA'))) ->> 'error', '')
    like 'permission denied%',
  '45 signed-in users cannot call containment');

select is(pg_temp.sel_as('service_role', null,
    format('select private.contain_agency(%L)', pg_temp.u('agencyB'))),
  jsonb_build_array(jsonb_build_object('contain_agency', 1)),
  '46 the service role can run containment');

select * from finish();
rollback;