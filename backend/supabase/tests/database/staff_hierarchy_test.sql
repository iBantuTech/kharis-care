begin;
create extension if not exists pgtap with schema extensions;
select plan(72);

-- ===== Temporary helpers (they disappear when the test ends) =====
-- Fake, deterministic ids from a short name.
create function pg_temp.u(n text) returns uuid language sql immutable as $$
  select md5('kharis-test-' || n)::uuid
$$;

-- Membership id of a fake user.
create function pg_temp.mid(n text) returns uuid language sql stable as $$
  select m.id from public.memberships m where m.user_id = pg_temp.u(n)
$$;

-- role|priority|manager's short name|status|agency name, for one fake user.
create function pg_temp.shape(n text) returns text language sql stable as $$
  select m.role::text || '|' || coalesce(m.priority::text, '-') || '|'
         || coalesce(split_part(mu.email, '@', 1), '-') || '|' || m.status || '|' || a.name
    from public.memberships m
    join public.agencies a on a.id = m.agency_id
    left join public.memberships mm on mm.id = m.managed_by
    left join auth.users mu on mu.id = mm.user_id
   where m.user_id = pg_temp.u(n)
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

-- A signed-in actor calls add_member; returns 'ok:1' or 'error:<message>'.
create function pg_temp.add_try(actor text, newbie text, r text, name text) returns text
language sql as $$
  select pg_temp.exec_as('authenticated', pg_temp.u(actor),
    format('select public.add_member(%L, %L, %L)', pg_temp.u(newbie), r, name))
$$;

-- Same, but fails loudly (for fixtures).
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

-- Privileged path: run a write, then check the deferred structure rules at
-- once. Returns 'ok' or 'error:<message>'; a failed write is rolled back.
create function pg_temp.try_struct(q text) returns text
language plpgsql as $$
declare msg text;
begin
  begin
    execute q;
    execute 'set constraints all immediate';
    msg := 'ok';
  exception when others then
    msg := 'error:' || sqlerrm;
  end;
  execute 'set constraints all deferred';
  return msg;
end $$;

-- Privileged insert of a membership, by short names.
create function pg_temp.ins(n text, agency text, r text, mgr text, prio int) returns text
language sql as $$
  select format(
    'insert into public.memberships (user_id, agency_id, role, full_name, managed_by, priority) values (%L, %L, %L, %L, %L, %L)',
    pg_temp.u(n), pg_temp.u(agency), r, n, pg_temp.mid(mgr), prio)
$$;

-- my_team as a signed-in user: names in returned order ('?' for no name).
-- An error comes back as its message, so it can never pass for an empty team.
create function pg_temp.team(n text) returns text language sql as $$
  select coalesce(r ->> 'error', r -> 0 ->> 's', '') from (select pg_temp.sel_as('authenticated', pg_temp.u(n),
    'select string_agg(coalesce(full_name, ''?''), '','' order by ord) as s
       from public.my_team() with ordinality
         as x(membership_id, user_id, full_name, role, status, priority, managed_by, depth, path, ord)') as r) q
$$;

-- my_team as a signed-in user: depth:path in returned order.
create function pg_temp.team_paths(n text) returns text language sql as $$
  select coalesce(r ->> 'error', r -> 0 ->> 's', '') from (select pg_temp.sel_as('authenticated', pg_temp.u(n),
    'select string_agg(depth || '':'' || path, '','' order by ord) as s
       from public.my_team() with ordinality
         as x(membership_id, user_id, full_name, role, status, priority, managed_by, depth, path, ord)') as r) q
$$;

-- ===== Fake data =====
insert into auth.users (id, email)
select pg_temp.u(n), n || '@test.local'
  from unnest(array[
    'h_owner', 'h_admin2', 'h_admin3', 'h_mgr', 'h_coord', 'h_carer', 'h_x1', 'h_x2',
    'k_owner', 'k_new',
    'm_owner', 'm_admin2', 'm_admin3', 'm_mgr', 'm_coord', 'm_carer',
    'mm_coord', 'mm_carer', 'mc_carer', 'm_x1', 'm_x2',
    't_a', 't_b', 't_c', 't_d', 't_e', 't_f', 't_g',
    'outsider']
    || array(select 'd_' || i from generate_series(1, 50) i)
    || array['d_x1', 'd_x2', 'd_x3']) n;

insert into public.agencies (id, name, country_code, time_zone) values
  (pg_temp.u('agencyH'), 'Agency H', 'GB', 'Europe/London'),
  (pg_temp.u('agencyK'), 'Agency K', 'GB', 'Europe/London'),
  (pg_temp.u('agencyM'), 'Agency M', 'GB', 'Europe/London'),
  (pg_temp.u('agencyT'), 'Agency T', 'GB', 'Europe/London'),
  (pg_temp.u('agencyD'), 'Agency D', 'GB', 'Europe/London');

do $$
begin
  perform private.create_owner(pg_temp.u('agencyK'), pg_temp.u('k_owner'), 'k_owner');
  perform private.create_owner(pg_temp.u('agencyM'), pg_temp.u('m_owner'), 'm_owner');
end $$;

-- ===== S01-S17: structure rules, on the privileged path =====
select lives_ok(
  format('select private.create_owner(%L, %L, %L)',
         pg_temp.u('agencyH'), pg_temp.u('h_owner'), 'h_owner'),
  'S01 create_owner runs on the privileged path');
select is(pg_temp.shape('h_owner'), 'admin|1|-|active|Agency H',
  'S02 create_owner makes the root: admin, priority 1, no manager, active');
select ok(pg_temp.try_struct(
    format('insert into public.memberships (user_id, agency_id, role, full_name, managed_by, priority) values (%L, %L, ''admin'', ''x'', null, 1)',
           pg_temp.u('h_x1'), pg_temp.u('agencyH')))
    like '%memberships_one_owner_per_agency%',
  'S03 a second owner in the same agency is rejected');
select throws_ok(
  format('select private.create_owner(%L, %L, %L)',
         pg_temp.u('agencyH'), pg_temp.u('h_x1'), 'h_x1'),
  'This agency already has an owner',
  'S04 create_owner refuses a second owner with a clear message');
select ok(pg_temp.try_struct(
    format('insert into public.memberships (user_id, agency_id, role, full_name, managed_by, priority) values (%L, %L, ''coordinator'', ''x'', null, 2)',
           pg_temp.u('h_x1'), pg_temp.u('agencyH')))
    like '%memberships_owner_is_root_check%',
  'S05 a non-owner without a manager is rejected');
select ok(pg_temp.try_struct(pg_temp.ins('h_x1', 'agencyH', 'coordinator', 'k_owner', 2))
    like '%memberships_manager_same_agency_fkey%',
  'S06 a manager from another agency is rejected');
select is(pg_temp.try_struct(pg_temp.ins('h_admin2', 'agencyH', 'admin', 'h_owner', 2)),
  'ok', 'S07 an admin under the owner is accepted');
select is(pg_temp.try_struct(pg_temp.ins('h_admin3', 'agencyH', 'admin', 'h_admin2', 3)),
  'ok', 'S08 an admin under a non-owner admin is accepted');
select is(pg_temp.try_struct(
    pg_temp.ins('h_mgr', 'agencyH', 'registered_manager', 'h_owner', 2) || ';'
    || pg_temp.ins('h_coord', 'agencyH', 'coordinator', 'h_owner', 2) || ';'
    || pg_temp.ins('h_carer', 'agencyH', 'carer', 'h_owner', null)),
  'ok', 'S09 a manager, a coordinator and a carer under the owner are accepted');
select ok(pg_temp.try_struct(pg_temp.ins('h_x1', 'agencyH', 'carer', 'h_carer', null))
    like '%A carer cannot manage anyone%',
  'S10 a carer cannot be a manager');
select ok(pg_temp.try_struct(pg_temp.ins('h_x1', 'agencyH', 'coordinator', 'h_coord', 3))
    like '%must outrank%',
  'S11 a coordinator under a coordinator is rejected');
select ok(pg_temp.try_struct(pg_temp.ins('h_x1', 'agencyH', 'registered_manager', 'h_mgr', 3))
    like '%must outrank%',
  'S12 a manager under a manager is rejected');
select ok(pg_temp.try_struct(pg_temp.ins('h_x1', 'agencyH', 'coordinator', 'h_owner', 3))
    like '%Priority must be the manager''s priority plus one%',
  'S13 a priority that is not manager + 1 is rejected');
select ok(pg_temp.try_struct(pg_temp.ins('h_x1', 'agencyH', 'carer', 'h_owner', 2))
    like '%memberships_carer_priority_check%',
  'S14 a carer with a priority is rejected');
select ok(pg_temp.try_struct(pg_temp.ins('h_x1', 'agencyH', 'coordinator', 'h_owner', null))
    like '%memberships_carer_priority_check%',
  'S15 a non-carer without a priority is rejected');
select ok(pg_temp.try_struct(
    format('update public.memberships set managed_by = %L, priority = 4 where id = %L',
           pg_temp.mid('h_admin3'), pg_temp.mid('h_admin2')))
    like 'error:%'
  and pg_temp.try_struct(
    format('update public.memberships set managed_by = case when id = %1$L then %2$L else managed_by end,
                                          priority   = case when id = %1$L then 4 else 5 end
             where id in (%1$L, %2$L)',
           pg_temp.mid('h_admin2'), pg_temp.mid('h_admin3')))
    like 'error:%'
  and pg_temp.try_struct(
    format('update public.memberships set managed_by = %L where id = %L',
           pg_temp.mid('h_admin3'), pg_temp.mid('h_owner')))
    like 'error:%',
  'S16 no cycle can be made: an ancestor cannot become a child of its descendant');
select is(pg_temp.shape('h_admin2') || ' ; ' || pg_temp.shape('h_admin3'),
  'admin|2|h_owner|active|Agency H ; admin|3|h_admin2|active|Agency H',
  'S17 the rejected cycle left the tree unchanged');

-- ===== A01-A32: add_member, as signed-in users =====
select is(pg_temp.add_try('m_owner', 'm_admin2', 'admin', 'm_admin2'), 'ok:1',
  'A01 an admin adds an admin');
select is(pg_temp.shape('m_admin2'), 'admin|2|m_owner|active|Agency M',
  'A02 the new admin sits below the actor with priority actor + 1');
select is(pg_temp.add_try('m_owner', 'm_mgr', 'registered_manager', 'm_mgr'), 'ok:1',
  'A03 an admin adds a manager');
select is(pg_temp.add_try('m_owner', 'm_coord', 'coordinator', 'm_coord'), 'ok:1',
  'A04 an admin adds a coordinator');
select is(pg_temp.add_try('m_owner', 'm_carer', 'carer', 'm_carer'), 'ok:1',
  'A05 an admin adds a carer');
select is(pg_temp.shape('m_mgr') || ' ; ' || pg_temp.shape('m_coord') || ' ; ' || pg_temp.shape('m_carer'),
  'registered_manager|2|m_owner|active|Agency M ; coordinator|2|m_owner|active|Agency M ; carer|-|m_owner|active|Agency M',
  'A06 the admin''s new members are managed by the admin with the right priorities');
select is(pg_temp.add_try('m_admin2', 'm_admin3', 'admin', 'm_admin3'), 'ok:1',
  'A07 a sub-admin adds an admin');
select is(pg_temp.shape('m_admin3'), 'admin|3|m_admin2|active|Agency M',
  'A07b the new admin sits below the sub-admin');
select is(pg_temp.add_try('m_mgr', 'mm_coord', 'coordinator', 'mm_coord'), 'ok:1',
  'A08 a manager adds a coordinator');
select is(pg_temp.add_try('m_mgr', 'mm_carer', 'carer', 'mm_carer'), 'ok:1',
  'A09 a manager adds a carer');
select is(pg_temp.shape('mm_coord') || ' ; ' || pg_temp.shape('mm_carer'),
  'coordinator|3|m_mgr|active|Agency M ; carer|-|m_mgr|active|Agency M',
  'A10 the manager''s coordinator has priority manager + 1, the carer none');
select ok(pg_temp.add_try('m_mgr', 'm_x1', 'registered_manager', 'x') like '%Your role cannot add that role%',
  'A11 a manager cannot add a manager');
select ok(pg_temp.add_try('m_mgr', 'm_x1', 'admin', 'x') like '%Your role cannot add that role%',
  'A12 a manager cannot add an admin');
select is(pg_temp.add_try('m_coord', 'mc_carer', 'carer', 'mc_carer'), 'ok:1',
  'A13 a coordinator adds a carer');
select is(pg_temp.shape('mc_carer'), 'carer|-|m_coord|active|Agency M',
  'A14 the carer is managed by the coordinator, with no priority');
select ok(pg_temp.add_try('m_coord', 'm_x1', 'coordinator', 'x') like '%Your role cannot add that role%',
  'A15 a coordinator cannot add a coordinator');
select ok(pg_temp.add_try('m_coord', 'm_x1', 'registered_manager', 'x') like '%Your role cannot add that role%',
  'A16 a coordinator cannot add a manager');
select ok(pg_temp.add_try('m_coord', 'm_x1', 'admin', 'x') like '%Your role cannot add that role%',
  'A17 a coordinator cannot add an admin');
select ok(pg_temp.add_try('m_carer', 'm_x1', 'carer', 'x') like '%Your role cannot add that role%',
  'A18 a carer cannot add anyone');
select ok(pg_temp.add_try('outsider', 'm_x1', 'carer', 'x') like '%You are not a member of an agency%',
  'A19 a user with no membership cannot add');

-- Deactivate m_admin3 through the privileged path (Task 2 adds the function).
update public.memberships set status = 'deactivated', deactivated_at = now()
 where user_id = pg_temp.u('m_admin3');

select ok(pg_temp.add_try('m_admin3', 'm_x1', 'carer', 'x')
    like '%Your access changed while this request was running%',
  'A20 a deactivated actor cannot add');
select ok(pg_temp.exec_as('postgres', pg_temp.u('m_admin3'),
    format('select public.add_member(%L, %L, %L)', pg_temp.u('m_x1'), 'carer', 'x'))
    like '%Your access changed while this request was running%',
  'A21 a deactivated actor cannot add, even with row-level security bypassed');
select ok(pg_temp.add_try('m_owner', 'm_carer', 'carer', 'again') like '%That user already belongs to an agency%',
  'A22 adding a user who already has a membership gives a clear error');
select ok(pg_temp.add_try('m_owner', 'k_owner', 'carer', 'x') like '%That user already belongs to an agency%',
  'A23 a member of another agency cannot be pulled in');
select ok(pg_temp.add_try('m_owner', 'no_such_login', 'carer', 'x') like '%No login exists for that user%',
  'A24 a user id with no login gives a clear error');
select is(pg_temp.add_try('k_owner', 'k_new', 'coordinator', 'k_new'), 'ok:1',
  'A25 an owner of another agency adds a member');
select is(pg_temp.shape('k_new'), 'coordinator|2|k_owner|active|Agency K',
  'A25b the new member always lands in the actor''s agency');
select ok(coalesce(pg_temp.sel_as('anon', null,
    format('select public.add_member(%L, %L, %L)', pg_temp.u('m_x2'), 'carer', 'x')) ->> 'error', '')
    like 'permission denied%',
  'A26 anonymous users cannot call add_member');
select ok(coalesce(pg_temp.sel_as('authenticated', pg_temp.u('m_owner'),
    format('select private.create_owner(%L, %L, %L)', pg_temp.u('agencyM'), pg_temp.u('m_x2'), 'x')) ->> 'error', '')
    like 'permission denied%',
  'A27 signed-in users cannot call create_owner');
select ok(pg_temp.add_try('m_owner', 'm_x2', 'carer', null) like '%A name is required%',
  'A29 add_member refuses a member with no name');
select ok(pg_temp.add_try('m_owner', 'm_x2', 'carer', '   ') like '%A name is required%',
  'A30 add_member refuses a blank name');
select ok(pg_temp.add_try('m_owner', 'm_x2', 'carer', E'\t\t') like '%A name is required%',
  'A31 add_member refuses a tab-only name');
select ok(pg_temp.add_try('m_owner', 'm_x2', 'carer', E'\n\n') like '%A name is required%',
  'A32 add_member refuses a newline-only name');
select lives_ok('set constraints all immediate',
  'A28 every tree built by add_member passes the structure rules');
set constraints all deferred;

-- ===== T01-T11: my_team =====
-- t_a (owner) manages t_b and t_d (managers) and carers t_f and t_g (no name);
-- t_b manages t_c (coordinator); t_d manages t_e (coordinator).
do $$
begin
  perform private.create_owner(pg_temp.u('agencyT'), pg_temp.u('t_a'), 'A');
  perform pg_temp.add_as('t_a', 't_b', 'registered_manager', 'B');
  perform pg_temp.add_as('t_a', 't_d', 'registered_manager', 'D');
  perform pg_temp.add_as('t_b', 't_c', 'coordinator', 'C');
  perform pg_temp.add_as('t_d', 't_e', 'coordinator', 'E');
  perform pg_temp.add_as('t_a', 't_f', 'carer', 'F');
  -- t_g has no name. add_member now requires one, so t_g is added through the
  -- privileged path (still allowed there) to keep the "no name" path tests.
  insert into public.memberships (user_id, agency_id, role, full_name, managed_by, priority)
  values (pg_temp.u('t_g'), pg_temp.u('agencyT'), 'carer', null, pg_temp.mid('t_a'), null);
end $$;

select is(pg_temp.team('t_a'), 'A,B,D,F,?,C,E',
  'T01 the owner sees everyone, by depth, then priority (none last), then name');
select is(pg_temp.team('t_b'), 'B,C', 'T02 B sees B and C only');
select is(pg_temp.team('t_d'), 'D,E', 'T03 D sees D and E only');
select is(pg_temp.team('t_c'), 'C', 'T04 C sees only C');
select ok(pg_temp.team('t_b') !~ '[DE]' and pg_temp.team('t_d') !~ '[BC]',
  'T05 B and D do not see each other''s branches');
select is(pg_temp.team_paths('t_b'), '0:B,1:B > C',
  'T06 depth and path start at the caller');
select ok(pg_temp.team_paths('t_a') like '%2:A > D > E%'
      and pg_temp.team_paths('t_a') like '%1:A > ' || pg_temp.mid('t_g')::text || '%',
  'T07 path joins names down the tree, using the membership id when a name is missing');
select is(pg_temp.team('t_f'), 'F', 'T08 a carer sees only themselves');

update public.memberships set status = 'deactivated', deactivated_at = now()
 where user_id = pg_temp.u('t_e');

select is(pg_temp.team('t_e'), '', 'T09 a deactivated caller sees nothing');
select is(pg_temp.team('outsider'), '', 'T10 a user with no membership sees nothing');
select ok(coalesce(pg_temp.sel_as('anon', null, 'select * from public.my_team()') ->> 'error', '')
    like 'permission denied%',
  'T11 anonymous users cannot call my_team');

-- ===== L01-L07: the tree is at most 50 levels deep (S8) =====
-- d_1 (owner, level 1) manages admin d_2, who manages d_3, and so on down to d_50.
do $$
begin
  perform private.create_owner(pg_temp.u('agencyD'), pg_temp.u('d_1'), 'D1');
  for i in 2..50 loop
    perform pg_temp.add_as('d_' || (i - 1), 'd_' || i, 'admin', 'D' || i);
  end loop;
end $$;

select is((select priority from public.memberships where user_id = pg_temp.u('d_50')), 50,
  'L01 the tree can reach level 50');
select ok(pg_temp.add_try('d_50', 'd_x1', 'carer', 'x') like '%cannot be deeper than 50 levels%',
  'L02 a member at level 50 cannot add a carer below them');
select ok(pg_temp.add_try('d_50', 'd_x1', 'admin', 'x') like '%cannot be deeper than 50 levels%',
  'L03 a member at level 50 cannot add an admin below them');
select is(pg_temp.add_try('d_49', 'd_x2', 'carer', 'x'), 'ok:1',
  'L04 a member at level 49 can still add a carer (who sits at level 50)');
select ok(pg_temp.try_struct(pg_temp.ins('d_x3', 'agencyD', 'carer', 'd_50', null))
    like '%cannot be deeper than 50 levels%',
  'L05 the privileged path cannot go below level 50 either');
select is(pg_temp.sel_as('authenticated', pg_temp.u('d_1'),
    'select count(*)::int as n from public.my_team()'),
  jsonb_build_array(jsonb_build_object('n', 51)),
  'L06 my_team from the owner reaches every level: 50 staff and the carer at level 50');
select lives_ok('set constraints all immediate',
  'L07 the 50-level tree passes every structure rule');
set constraints all deferred;

-- ===== D01-D03: no direct writes to memberships =====
select ok(pg_temp.exec_as('authenticated', pg_temp.u('m_owner'),
    format($q$update public.memberships set full_name = 'x' where user_id = %L$q$, pg_temp.u('m_carer')))
    like 'error:permission denied%',
  'D01 a signed-in user cannot update memberships directly');
select ok(pg_temp.exec_as('authenticated', pg_temp.u('m_owner'),
    format($q$insert into public.memberships (user_id, agency_id, role, managed_by) values (%L, %L, 'carer', %L)$q$,
           pg_temp.u('m_x2'), pg_temp.u('agencyM'), pg_temp.mid('m_owner')))
    like 'error:permission denied%',
  'D02 a signed-in user cannot insert memberships directly');
select ok(pg_temp.exec_as('authenticated', pg_temp.u('m_owner'),
    format($q$delete from public.memberships where user_id = %L$q$, pg_temp.u('m_carer')))
    like 'error:permission denied%',
  'D03 a signed-in user cannot delete memberships directly');

select * from finish();
rollback;
