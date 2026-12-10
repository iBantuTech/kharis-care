begin;
create extension if not exists pgtap with schema extensions;
select plan(74);

-- ===== Temporary helpers (they disappear when the test ends) =====
-- Fake, deterministic ids from a short name.
create function pg_temp.u(n text) returns uuid language sql immutable as $$
  select md5('kharis-mc-' || n)::uuid
$$;

-- Membership id of a fake user.
create function pg_temp.mid(n text) returns uuid language sql stable as $$
  select m.id from public.memberships m where m.user_id = pg_temp.u(n)
$$;

-- Current full_name of a fake user's membership.
create function pg_temp.name_of(n text) returns text language sql stable as $$
  select m.full_name from public.memberships m where m.user_id = pg_temp.u(n)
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

-- A signed-in actor calls rename_member on a membership id.
create function pg_temp.rename_try(actor text, target uuid, new_name text) returns text
language sql as $$
  select pg_temp.exec_as('authenticated', pg_temp.u(actor),
    format('select public.rename_member(%L, %L)', target, new_name))
$$;

-- role|priority|manager's short name|status, for one fake user.
create function pg_temp.shape(n text) returns text language sql stable as $$
  select m.role::text || '|' || coalesce(m.priority::text, '-') || '|'
         || coalesce(split_part(mu.email, '@', 1), '-') || '|' || m.status
    from public.memberships m
    left join public.memberships mm on mm.id = m.managed_by
    left join auth.users mu on mu.id = mm.user_id
   where m.user_id = pg_temp.u(n)
$$;

-- Run a query as a signed-in actor; returns 'ok:<first value>' or 'error:<message>'.
create function pg_temp.call_as(actor text, q text) returns text
language plpgsql as $$
declare v text; msg text;
begin
  perform set_config('request.jwt.claims',
    json_build_object('sub', pg_temp.u(actor), 'role', 'authenticated')::text, true);
  begin
    set local role authenticated;
    execute q into v;
    msg := 'ok:' || coalesce(v, '');
  exception when others then
    msg := 'error:' || sqlerrm;
  end;
  reset role;
  perform set_config('request.jwt.claims', '', true);
  return msg;
end $$;

-- deactivate_member as a signed-in actor: 'ok:<reports moved>' or 'error:<message>'.
create function pg_temp.deact(actor text, target uuid) returns text language sql as $$
  select pg_temp.call_as(actor, format('select public.deactivate_member(%L)::text', target))
$$;

-- reactivate_member as a signed-in actor: 'ok:done' or 'error:<message>'.
create function pg_temp.react(actor text, target uuid) returns text language sql as $$
  select pg_temp.call_as(actor, format('select ''done'' from public.reactivate_member(%L)', target))
$$;

-- How many members in agencies A and O have a deactivated manager (must be 0).
create function pg_temp.orphans() returns integer language sql stable as $$
  select count(*)::int
    from public.memberships m
    join public.memberships mgr on mgr.id = m.managed_by
   where mgr.status = 'deactivated'
     and m.agency_id in (pg_temp.u('agencyA'), pg_temp.u('agencyO'))
$$;

-- ===== Fake data =====
-- Agency A: owner a manages managers b and d; b manages coordinator c, carer
-- bc1 and coordinator g (deactivated below); c manages carer cc1; d manages
-- coordinator e. Agency X: owner x.
insert into auth.users (id, email)
select pg_temp.u(n), n || '@test.local'
  from unnest(array['a', 'b', 'c', 'd', 'e', 'cc1', 'bc1', 'g', 'x',
                    'o', 'p1', 'p2', 'b_new', 'z_x', 'q', 'q1', 'q2', 'q3']
              || array(select 'z_' || i from generate_series(1, 50) i)) n;

insert into public.agencies (id, name, country_code, time_zone) values
  (pg_temp.u('agencyA'), 'Agency A', 'GB', 'Europe/London'),
  (pg_temp.u('agencyX'), 'Agency X', 'GB', 'Europe/London'),
  (pg_temp.u('agencyO'), 'Agency O', 'GB', 'Europe/London'),
  (pg_temp.u('agencyZ'), 'Agency Z', 'GB', 'Europe/London'),
  (pg_temp.u('agencyQ'), 'Agency Q', 'GB', 'Europe/London');

do $$
begin
  perform private.create_owner(pg_temp.u('agencyA'), pg_temp.u('a'), 'A');
  perform pg_temp.add_as('a', 'b', 'registered_manager', 'B');
  perform pg_temp.add_as('a', 'd', 'registered_manager', 'D');
  perform pg_temp.add_as('b', 'c', 'coordinator', 'C');
  perform pg_temp.add_as('d', 'e', 'coordinator', 'E');
  perform pg_temp.add_as('c', 'cc1', 'carer', 'CC1');
  perform pg_temp.add_as('b', 'bc1', 'carer', 'BC1');
  perform pg_temp.add_as('b', 'g', 'coordinator', 'G');
  perform private.create_owner(pg_temp.u('agencyX'), pg_temp.u('x'), 'X');
  perform private.create_owner(pg_temp.u('agencyO'), pg_temp.u('o'), 'O');
  perform pg_temp.add_as('o', 'p1', 'admin', 'P1');
  perform pg_temp.add_as('p1', 'p2', 'admin', 'P2');
end $$;

-- g is deactivated through the privileged path (g has no reports).
update public.memberships set status = 'deactivated', deactivated_at = now()
 where user_id = pg_temp.u('g');

-- ===== R01-R22: rename_member =====
select is(pg_temp.rename_try('b', pg_temp.mid('c'), 'C renamed by B'), 'ok:1',
  'R01 a manager renames their direct report');
select is(pg_temp.rename_try('b', pg_temp.mid('cc1'), 'CC1 renamed by B'), 'ok:1',
  'R02 a manager renames someone two levels down');
select is(pg_temp.rename_try('a', pg_temp.mid('e'), 'E renamed by A'), 'ok:1',
  'R03 the owner renames someone in another branch');
select is(pg_temp.name_of('c') || ' ; ' || pg_temp.name_of('cc1') || ' ; ' || pg_temp.name_of('e'),
  'C renamed by B ; CC1 renamed by B ; E renamed by A',
  'R04 the new names are stored');
select is(pg_temp.rename_try('c', pg_temp.mid('c'), 'C by C'), 'ok:1',
  'R05 a coordinator renames themselves');
select is(pg_temp.rename_try('cc1', pg_temp.mid('cc1'), 'CC1 by CC1'), 'ok:1',
  'R06 a carer renames themselves');
select is(pg_temp.rename_try('a', pg_temp.mid('a'), 'A by A'), 'ok:1',
  'R07 the owner renames themselves');
select ok(pg_temp.rename_try('c', pg_temp.mid('b'), 'x') like '%You cannot change this member%',
  'R08 a member cannot rename their own manager');
select ok(pg_temp.rename_try('b', pg_temp.mid('e'), 'x') like '%You cannot change this member%',
  'R09 a manager cannot rename someone in a sibling branch');
select ok(pg_temp.rename_try('b', pg_temp.mid('d'), 'x') like '%You cannot change this member%',
  'R10 a manager cannot rename a peer');
select ok(pg_temp.rename_try('cc1', pg_temp.mid('bc1'), 'x') like '%You cannot change this member%',
  'R11 a carer cannot rename another carer');
select ok(pg_temp.rename_try('a', pg_temp.mid('x'), 'x') like '%You cannot change this member%',
  'R12 nobody can rename a member of another agency');
select ok(pg_temp.rename_try('a', pg_temp.u('nobody'), 'x') like '%You cannot change this member%',
  'R13 an unknown id gives the generic error');
select is(pg_temp.rename_try('a', pg_temp.mid('x'), 'x'),
          pg_temp.rename_try('a', pg_temp.u('nobody'), 'x'),
  'R14 another agency and an unknown id give the identical message');
select ok(pg_temp.rename_try('a', pg_temp.mid('c'), null) like '%A name is required%'
      and pg_temp.rename_try('a', pg_temp.mid('c'), '   ') like '%A name is required%',
  'R15 a missing or blank name is refused');
select ok(pg_temp.rename_try('a', pg_temp.mid('c'), E'\t\t') like '%A name is required%',
  'R16 a tab-only name is refused');
select ok(pg_temp.rename_try('a', pg_temp.mid('c'), E'\n\n') like '%A name is required%',
  'R17 a newline-only name is refused');
select ok(pg_temp.rename_try('g', pg_temp.mid('g'), 'x')
    like '%Your access changed while this request was running%',
  'R18 a deactivated member cannot rename themselves');
select is(pg_temp.rename_try('b', pg_temp.mid('g'), 'G renamed by B'), 'ok:1',
  'R19 an ancestor can rename a deactivated member');
select ok(pg_temp.rename_try('g', pg_temp.mid('c'), 'x')
    like '%Your access changed while this request was running%',
  'R20 a deactivated actor cannot rename anyone');
select is(pg_temp.name_of('b') || ' ; ' || pg_temp.name_of('d') || ' ; ' || pg_temp.name_of('bc1')
          || ' ; ' || pg_temp.name_of('x') || ' ; ' || pg_temp.name_of('c'),
  'B ; D ; BC1 ; X ; C by C',
  'R21 refused renames changed nothing');
select ok(pg_temp.exec_as('anon', null,
    format('select public.rename_member(%L, %L)', pg_temp.mid('c'), 'x'))
    like 'error:permission denied%',
  'R22 anonymous users cannot call rename_member');

-- ===== V01-V22: deactivate_member =====
select ok(pg_temp.deact('b', pg_temp.mid('a')) like '%You cannot change this member%',
  'V01 a manager cannot deactivate the owner above them');
select ok(pg_temp.deact('b', pg_temp.mid('d')) like '%You cannot change this member%',
  'V02 a manager cannot deactivate a sibling');
select ok(pg_temp.deact('b', pg_temp.mid('b')) like '%You cannot deactivate yourself%',
  'V03 nobody can deactivate themselves');
select ok(pg_temp.deact('a', pg_temp.mid('a')) like '%You cannot deactivate yourself%',
  'V04 the owner cannot deactivate themselves');
select ok(pg_temp.deact('a', pg_temp.mid('x')) like '%You cannot change this member%',
  'V05 nobody can deactivate a member of another agency');
select ok(pg_temp.deact('a', pg_temp.u('nobody')) like '%You cannot change this member%',
  'V06 an unknown id gives the generic error');
select is(pg_temp.deact('a', pg_temp.mid('x')), pg_temp.deact('a', pg_temp.u('nobody')),
  'V07 another agency and an unknown id give the identical message');
select ok(pg_temp.deact('bc1', pg_temp.mid('cc1')) like '%You cannot change this member%',
  'V08 a carer cannot deactivate anyone');
select ok(pg_temp.deact('a', pg_temp.mid('g')) like '%This member is already deactivated%',
  'V09 an already-deactivated member gives a clear error');
select is(pg_temp.deact('c', pg_temp.mid('cc1')), 'ok:0',
  'V10 a coordinator deactivates their own carer (no reports to move)');
select ok(pg_temp.shape('cc1') = 'carer|-|c|deactivated'
      and (select deactivated_at is not null from public.memberships where user_id = pg_temp.u('cc1')),
  'V11 the carer is deactivated, stamped, and still under the coordinator');

select is(pg_temp.deact('a', pg_temp.mid('b')), 'ok:3',
  'V12 the owner deactivates a manager; their three direct reports move');
select is(pg_temp.shape('c') || ' ; ' || pg_temp.shape('bc1'),
  'coordinator|2|a|active ; carer|-|a|active',
  'V13 the reports now sit under the owner, priorities one level up');
select is(pg_temp.shape('g'), 'coordinator|2|a|deactivated',
  'V14 a report that was already deactivated moves too');
select ok(pg_temp.shape('b') = 'registered_manager|2|a|deactivated'
      and (select deactivated_at is not null from public.memberships where user_id = pg_temp.u('b')),
  'V15 the manager is deactivated, stamped, and keeps their own manager and priority');
select ok(pg_temp.call_as('b', format('select public.add_member(%L, %L, %L)::text',
      pg_temp.u('b_new'), 'carer', 'x'))
    like '%Your access changed while this request was running%',
  'V16 a deactivated manager cannot add members');
select is(pg_temp.orphans(), 0, 'V17 no member has a deactivated manager');
select lives_ok('set constraints all immediate',
  'V18 the tree passes every structure rule after the deactivation');
set constraints all deferred;

select is(pg_temp.deact('o', pg_temp.mid('p1')), 'ok:1',
  'V19 the owner deactivates an admin who manages an admin');
select is(pg_temp.shape('p2'), 'admin|2|o|active',
  'V20 the lower admin now sits under the owner with priority 2');
select is(pg_temp.orphans(), 0, 'V21 still no member has a deactivated manager');
select lives_ok('set constraints all immediate',
  'V22 the tree passes every structure rule after the admin deactivation');
set constraints all deferred;

-- ===== W01-W12: reactivate_member =====
select ok(pg_temp.react('c', pg_temp.mid('b')) like '%You cannot change this member%',
  'W01 someone who is not above the member cannot reactivate them');
select ok(pg_temp.react('a', pg_temp.mid('c')) like '%This member is not deactivated%',
  'W02 an active member cannot be reactivated');
select ok(pg_temp.react('a', pg_temp.mid('x')) like '%You cannot change this member%',
  'W03 nobody can reactivate a member of another agency');
select ok(pg_temp.react('bc1', pg_temp.mid('cc1')) like '%You cannot change this member%',
  'W04 a carer cannot reactivate anyone');
select is(pg_temp.react('a', pg_temp.mid('b')), 'ok:done',
  'W05 the owner reactivates the manager');
select ok(pg_temp.shape('b') = 'registered_manager|2|a|active'
      and (select deactivated_at is null from public.memberships where user_id = pg_temp.u('b')),
  'W06 the manager is active under their recorded manager, priority right, stamp cleared');
select is(pg_temp.shape('c'), 'coordinator|2|a|active',
  'W07 the old reports are not moved back');

-- Privileged path: deactivate d and e directly, so e's recorded manager (d) is inactive.
update public.memberships set status = 'deactivated', deactivated_at = now()
 where user_id in (pg_temp.u('d'), pg_temp.u('e'));

select is(pg_temp.react('a', pg_temp.mid('e')), 'ok:done',
  'W08 the owner reactivates a member whose recorded manager is inactive');
select is(pg_temp.shape('e'), 'coordinator|2|a|active',
  'W09 the member attaches to the nearest active ancestor');
select lives_ok('set constraints all immediate',
  'W10 the tree passes every structure rule after the reactivations');
set constraints all deferred;

-- S8 safety net. A tree deeper than 50 levels cannot be built legitimately (the
-- structure check refuses it on every path), so this test switches the
-- structure trigger off for a moment to plant one. Everything rolls back at
-- the end of the file. Pending checks must run first: Postgres refuses to
-- alter a table while deferred checks are still waiting.
do $$
begin
  perform private.create_owner(pg_temp.u('agencyZ'), pg_temp.u('z_1'), 'Z1');
  for i in 2..50 loop
    perform pg_temp.add_as('z_' || (i - 1), 'z_' || i, 'admin', 'Z' || i);
  end loop;
end $$;
set constraints all immediate;
alter table public.memberships disable trigger memberships_structure;
insert into public.memberships (user_id, agency_id, role, status, full_name, managed_by, priority, deactivated_at)
values (pg_temp.u('z_x'), pg_temp.u('agencyZ'), 'admin', 'deactivated', 'ZX', pg_temp.mid('z_50'), 51, now());
alter table public.memberships enable trigger memberships_structure;
set constraints all deferred;

select ok(pg_temp.react('z_1', pg_temp.mid('z_x')) like '%cannot be deeper than 50 levels%',
  'W11 a reactivation that would go below level 50 is refused');
select is(pg_temp.shape('z_x'), 'admin|51|z_50|deactivated',
  'W12 the refused reactivation changed nothing');

-- ===== X01-X02: anonymous users =====
select ok(pg_temp.exec_as('anon', null,
    format('select public.deactivate_member(%L)', pg_temp.mid('c')))
    like 'error:permission denied%',
  'X01 anonymous users cannot call deactivate_member');
select ok(pg_temp.exec_as('anon', null,
    format('select public.reactivate_member(%L)', pg_temp.mid('c')))
    like 'error:permission denied%',
  'X02 anonymous users cannot call reactivate_member');

-- ===== Y01-Y03: the team never goes to a deactivated manager =====
-- Agency Q: owner q manages admin q1, who manages admin q2, who manages
-- coordinator q3. q1 is deactivated through the privileged path, so q2 is
-- left under a deactivated manager. When q deactivates q2, q3 must go to q
-- (the nearest active person above q2), not to q1.
do $$
begin
  perform private.create_owner(pg_temp.u('agencyQ'), pg_temp.u('q'), 'Q');
  perform pg_temp.add_as('q', 'q1', 'admin', 'Q1');
  perform pg_temp.add_as('q1', 'q2', 'admin', 'Q2');
  perform pg_temp.add_as('q2', 'q3', 'coordinator', 'Q3');
end $$;
update public.memberships set status = 'deactivated', deactivated_at = now()
 where user_id = pg_temp.u('q1');

select is(pg_temp.deact('q', pg_temp.mid('q2')), 'ok:1',
  'Y01 the owner deactivates a manager whose own manager was deactivated by an operator');
select is(pg_temp.shape('q3'), 'coordinator|2|q|active',
  'Y02 the report goes to the nearest active person above, not the deactivated manager');
select lives_ok('set constraints all immediate',
  'Y03 the tree passes every structure rule after the move');
set constraints all deferred;

-- ===== N01-N13: authority comes from the locked chain (migration 6) =====
-- Agency M: owner m manages managers m1 and m2; m1 manages coordinator mc,
-- who manages carer mcc. An operator then moves mc (mcc stays under mc) from
-- m1 to m2 by hand. From then on m1 must be refused and m2 allowed: every
-- decision is taken from the rows as they are now.
insert into auth.users (id, email)
select pg_temp.u(n), n || '@test.local'
  from unnest(array['m', 'm1', 'm2', 'mc', 'mcc']) n;
insert into public.agencies (id, name, country_code, time_zone) values
  (pg_temp.u('agencyM'), 'Agency M', 'GB', 'Europe/London');
do $$
begin
  perform private.create_owner(pg_temp.u('agencyM'), pg_temp.u('m'), 'M');
  perform pg_temp.add_as('m', 'm1', 'registered_manager', 'M1');
  perform pg_temp.add_as('m', 'm2', 'registered_manager', 'M2');
  perform pg_temp.add_as('m1', 'mc', 'coordinator', 'MC');
  perform pg_temp.add_as('mc', 'mcc', 'carer', 'MCC');
end $$;

-- The operator's hand edit (privileged path), taking the agency lock first as
-- staff-hierarchy.md asks. mc keeps priority 3, because m2 is also at 2.
do $$
begin
  perform pg_advisory_xact_lock(hashtextextended(pg_temp.u('agencyM')::text, 0));
  update public.memberships set managed_by = pg_temp.mid('m2')
   where id = pg_temp.mid('mc');
end $$;
select lives_ok('set constraints all immediate',
  'N01 the operator''s move passes every structure rule');
set constraints all deferred;

select ok(pg_temp.rename_try('m1', pg_temp.mid('mc'), 'x') like '%You cannot change this member%',
  'N02 after the move, the old manager cannot rename the member');
select ok(pg_temp.deact('m1', pg_temp.mid('mc')) like '%You cannot change this member%',
  'N03 after the move, the old manager cannot deactivate the member');
select is(pg_temp.rename_try('m2', pg_temp.mid('mc'), 'MC renamed by M2'), 'ok:1',
  'N04 after the move, the new manager can rename the member');
select is(pg_temp.deact('m2', pg_temp.mid('mc')), 'ok:1',
  'N05 after the move, the new manager can deactivate the member');
select is(pg_temp.shape('mcc') || ' ; ' || pg_temp.shape('mc'),
  'carer|-|m2|active ; coordinator|3|m2|deactivated',
  'N06 the team goes to the new manager, never to the old one');
select ok(pg_temp.react('m1', pg_temp.mid('mc')) like '%You cannot change this member%',
  'N07 after the move, the old manager cannot reactivate the member');
select is(pg_temp.react('m2', pg_temp.mid('mc')), 'ok:done',
  'N08 after the move, the new manager can reactivate the member');
select is(pg_temp.shape('mc'), 'coordinator|3|m2|active',
  'N09 the reactivated member is back under the new manager');

select is(
  (select array_agg(c.membership_id order by c.depth)
     from private.lock_chain(pg_temp.mid('mcc')) c),
  array[pg_temp.mid('mcc'), pg_temp.mid('m2'), pg_temp.mid('m')],
  'N10 lock_chain returns the member first and the owner last');
select is((select count(*)::int from private.lock_chain(pg_temp.u('nobody'))), 0,
  'N11 lock_chain returns no rows for an unknown id');
select ok(not has_function_privilege('authenticated', 'private.lock_chain(uuid)', 'execute')
      and not has_function_privilege('anon', 'private.lock_chain(uuid)', 'execute')
      and not has_function_privilege('authenticated', 'private.move_reports_to(uuid, uuid)', 'execute')
      and not has_function_privilege('anon', 'private.move_reports_to(uuid, uuid)', 'execute'),
  'N12 signed-in and anonymous users cannot call the new helpers');
select lives_ok('set constraints all immediate',
  'N13 the tree passes every structure rule after these changes');
set constraints all deferred;

select * from finish();
rollback;
