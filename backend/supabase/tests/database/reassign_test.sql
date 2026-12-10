begin;
create extension if not exists pgtap with schema extensions;
select plan(46);

-- ===== Temporary helpers (they disappear when the test ends) =====
-- Fake, deterministic ids from a short name.
create function pg_temp.u(n text) returns uuid language sql immutable as $$
  select md5('kharis-ra-' || n)::uuid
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

-- reassign_member as a signed-in actor: 'ok:done' or 'error:<message>'.
create function pg_temp.move(actor text, member uuid, new_mgr uuid) returns text
language sql as $$
  select pg_temp.call_as(actor,
    format('select ''done'' from public.reassign_member(%L, %L)', member, new_mgr))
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

-- How many members in this file's agencies have a deactivated manager (must be 0).
create function pg_temp.orphans() returns integer language sql stable as $$
  select count(*)::int
    from public.memberships m
    join public.memberships mgr on mgr.id = m.managed_by
   where mgr.status = 'deactivated'
     and m.agency_id in (pg_temp.u('agencyA'), pg_temp.u('agencyX'), pg_temp.u('agencyZ'))
$$;

-- ===== Fake data =====
-- Agency A: owner a manages managers b and c and admin p.
--   c manages coordinator d; d manages carers dk and dk2 (dk2 deactivated).
--   b manages coordinators c1, c2, c2b (c2b deactivated) and carer bk.
--   c1 manages carers c1k and c1i (c1i invited); c2 manages carer c2k.
--   p manages admins p1 and p3; p1 manages admin p2; p2 manages coordinator p2c.
-- Agency X: owner x manages manager x1.
-- Agency Z: admins z_1 > z_2 > ... > z_48 (z_48 has priority 48), and
--   z_1 manages manager y, who manages coordinator y2, who manages carer y3.
insert into auth.users (id, email)
select pg_temp.u(n), n || '@test.local'
  from unnest(array['a', 'b', 'c', 'd', 'dk', 'dk2', 'c1', 'c1k', 'c1i', 'c2', 'c2k',
                    'c2b', 'bk', 'p', 'p1', 'p2', 'p2c', 'p3', 'x', 'x1', 'y', 'y2', 'y3']
              || array(select 'z_' || i from generate_series(1, 48) i)) n;

insert into public.agencies (id, name, country_code, time_zone) values
  (pg_temp.u('agencyA'), 'Agency A', 'GB', 'Europe/London'),
  (pg_temp.u('agencyX'), 'Agency X', 'GB', 'Europe/London'),
  (pg_temp.u('agencyZ'), 'Agency Z', 'GB', 'Europe/London');

do $$
begin
  perform private.create_owner(pg_temp.u('agencyA'), pg_temp.u('a'), 'A');
  perform pg_temp.add_as('a', 'b', 'registered_manager', 'B');
  perform pg_temp.add_as('a', 'c', 'registered_manager', 'C');
  perform pg_temp.add_as('c', 'd', 'coordinator', 'D');
  perform pg_temp.add_as('d', 'dk', 'carer', 'DK');
  perform pg_temp.add_as('d', 'dk2', 'carer', 'DK2');
  perform pg_temp.add_as('b', 'c1', 'coordinator', 'C1');
  perform pg_temp.add_as('b', 'c2', 'coordinator', 'C2');
  perform pg_temp.add_as('b', 'c2b', 'coordinator', 'C2B');
  perform pg_temp.add_as('c1', 'c1k', 'carer', 'C1K');
  perform pg_temp.add_as('c1', 'c1i', 'carer', 'C1I');
  perform pg_temp.add_as('c2', 'c2k', 'carer', 'C2K');
  perform pg_temp.add_as('b', 'bk', 'carer', 'BK');
  perform pg_temp.add_as('a', 'p', 'admin', 'P');
  perform pg_temp.add_as('p', 'p1', 'admin', 'P1');
  perform pg_temp.add_as('p', 'p3', 'admin', 'P3');
  perform pg_temp.add_as('p1', 'p2', 'admin', 'P2');
  perform pg_temp.add_as('p2', 'p2c', 'coordinator', 'P2C');
  perform private.create_owner(pg_temp.u('agencyX'), pg_temp.u('x'), 'X');
  perform pg_temp.add_as('x', 'x1', 'registered_manager', 'X1');
  perform private.create_owner(pg_temp.u('agencyZ'), pg_temp.u('z_1'), 'Z1');
  for i in 2..48 loop
    perform pg_temp.add_as('z_' || (i - 1), 'z_' || i, 'admin', 'Z' || i);
  end loop;
  perform pg_temp.add_as('z_1', 'y', 'registered_manager', 'Y');
  perform pg_temp.add_as('y', 'y2', 'coordinator', 'Y2');
  perform pg_temp.add_as('y2', 'y3', 'carer', 'Y3');
end $$;

-- Privileged path: dk2 and c2b are deactivated (neither has reports), and
-- c1i is an invited member.
update public.memberships set status = 'deactivated', deactivated_at = now()
 where user_id in (pg_temp.u('dk2'), pg_temp.u('c2b'));
update public.memberships set status = 'invited'
 where user_id = pg_temp.u('c1i');

-- ===== H01-H25: refused (the tree as built) =====
select ok(pg_temp.move('b', pg_temp.mid('dk'), pg_temp.mid('c1')) like '%You cannot change this member%',
  'H01 a manager cannot move someone in another manager''s branch');
select ok(pg_temp.move('c1', pg_temp.mid('c2k'), pg_temp.mid('c1')) like '%You cannot change this member%',
  'H02 a coordinator cannot move a carer from outside their branch');
select ok(pg_temp.move('c1', pg_temp.mid('c1k'), pg_temp.mid('c2')) like '%That person is not in your branch%',
  'H03 a coordinator cannot move even their own carer out of their branch');
select ok(pg_temp.move('c1k', pg_temp.mid('dk'), pg_temp.mid('c1')) like '%You cannot change this member%',
  'H04 a carer cannot move anyone');
select ok(pg_temp.move('b', pg_temp.mid('bk'), pg_temp.mid('d')) like '%That person is not in your branch%',
  'H05 B cannot move their carer under D, who is not below B');
select ok(pg_temp.move('a', pg_temp.mid('c'), pg_temp.mid('b'))
    like '%That person cannot manage someone of this role%',
  'H06 a manager cannot go under a manager');
select ok(pg_temp.move('b', pg_temp.mid('c1'), pg_temp.mid('c2'))
    like '%That person cannot manage someone of this role%',
  'H07 a coordinator cannot go under a coordinator');
select ok(pg_temp.move('b', pg_temp.mid('bk'), pg_temp.mid('c1k'))
    like '%That person cannot manage someone of this role%',
  'H08 nobody can go under a carer');
select ok(pg_temp.move('a', pg_temp.mid('p3'), pg_temp.mid('p2'))
    like '%That person cannot manage someone of this role%',
  'H09 an admin cannot go under an admin with a higher priority number');
select ok(pg_temp.move('a', pg_temp.mid('d'), pg_temp.mid('d'))
    like '%A member cannot report to themselves%',
  'H10 a member cannot become their own manager');
select ok(pg_temp.move('a', pg_temp.mid('c'), pg_temp.mid('d'))
    like '%That person reports to this member, so they cannot become their manager%',
  'H11 a member cannot go under someone in their own team (no cycles)');
select ok(pg_temp.move('b', pg_temp.mid('c1k'), pg_temp.mid('c1'))
    like '%This member already reports to that person%',
  'H12 moving a member to their current manager gives a clear error');
select ok(pg_temp.move('b', pg_temp.mid('bk'), pg_temp.mid('c2b'))
    like '%That person is not active, so they cannot manage anyone%',
  'H13 a deactivated person cannot become a manager');
select ok(pg_temp.move('a', pg_temp.mid('bk'), pg_temp.mid('x1')) like '%You cannot change this member%',
  'H14 a new manager in another agency gives the generic error');
select ok(pg_temp.move('a', pg_temp.mid('bk'), pg_temp.u('nobody')) like '%You cannot change this member%',
  'H15 an unknown new manager gives the generic error');
select is(pg_temp.move('a', pg_temp.mid('bk'), pg_temp.mid('x1')),
          pg_temp.move('a', pg_temp.mid('bk'), pg_temp.u('nobody')),
  'H16 a new manager in another agency and an unknown one give the identical message');
select ok(pg_temp.move('b', pg_temp.mid('a'), pg_temp.mid('c1')) like '%You cannot change this member%',
  'H17 nobody can move the owner');
select ok(pg_temp.move('b', pg_temp.mid('b'), pg_temp.mid('c1')) like '%You cannot move yourself%',
  'H18 nobody can move themselves');
select ok(pg_temp.move('a', pg_temp.mid('dk2'), pg_temp.mid('c1'))
    like '%This member is deactivated; reactivate them first%',
  'H19 a deactivated member must be reactivated first');
select ok(pg_temp.move('a', pg_temp.mid('x1'), pg_temp.mid('b')) like '%You cannot change this member%',
  'H20 nobody can move a member of another agency');
select is(pg_temp.move('a', pg_temp.mid('x1'), pg_temp.mid('b')),
          pg_temp.move('a', pg_temp.u('nobody'), pg_temp.mid('b')),
  'H21 a member in another agency and an unknown member give the identical message');
select ok(pg_temp.move('c2b', pg_temp.mid('c2k'), pg_temp.mid('c2'))
    like '%Your access changed while this request was running%',
  'H22 a deactivated actor cannot move anyone');
select ok(pg_temp.exec_as('anon', null,
    format('select public.reassign_member(%L, %L)', pg_temp.mid('bk'), pg_temp.mid('c1')))
    like 'error:permission denied%',
  'H23 anonymous users cannot call reassign_member');
select ok(pg_temp.move('z_1', pg_temp.mid('y'), pg_temp.mid('z_48'))
    like '%The staff tree cannot be deeper than 50 levels, so this member cannot be moved there%',
  'H24 a move that would put someone below level 50 is refused');
select is(pg_temp.shape('dk') || ' ; ' || pg_temp.shape('bk') || ' ; ' || pg_temp.shape('c1k')
          || ' ; ' || pg_temp.shape('c') || ' ; ' || pg_temp.shape('p3') || ' ; ' || pg_temp.shape('y'),
  'carer|-|d|active ; carer|-|b|active ; carer|-|c1|active ; '
  || 'registered_manager|2|a|active ; admin|3|p|active ; registered_manager|2|z_1|active',
  'H25 the refused moves changed nothing');

-- ===== G01-G21: allowed =====
-- The user's example: A moves D from C to B, then to A.
select is(pg_temp.move('a', pg_temp.mid('d'), pg_temp.mid('b')), 'ok:done',
  'G01 the owner moves coordinator D from manager C to manager B');
select is(pg_temp.shape('d') || ' ; ' || pg_temp.shape('dk') || ' ; ' || pg_temp.shape('dk2'),
  'coordinator|3|b|active ; carer|-|d|active ; carer|-|d|deactivated',
  'G02 D now reports to B, and all of D''s reports came with D');
select is(pg_temp.move('a', pg_temp.mid('d'), pg_temp.mid('a')), 'ok:done',
  'G03 the owner moves D to report to the owner directly');
select is(pg_temp.shape('d') || ' ; ' || pg_temp.shape('dk') || ' ; ' || pg_temp.shape('dk2'),
  'coordinator|2|a|active ; carer|-|d|active ; carer|-|d|deactivated',
  'G04 D reports to A with priority 2, and D''s reports are still with D');
select lives_ok('set constraints all immediate',
  'G05 the tree passes every structure rule after D''s moves');
set constraints all deferred;

select is(pg_temp.move('b', pg_temp.mid('c1k'), pg_temp.mid('c2')), 'ok:done',
  'G06 B moves a carer from coordinator C1 to coordinator C2');
select is(pg_temp.shape('c1k'), 'carer|-|c2|active',
  'G07 the carer now reports to C2');
select is(pg_temp.move('b', pg_temp.mid('bk'), pg_temp.mid('c1')), 'ok:done',
  'G08 B moves a carer who reports directly to B under coordinator C1');
select is(pg_temp.shape('bk'), 'carer|-|c1|active',
  'G09 the carer now reports to C1');
select is(pg_temp.move('b', pg_temp.mid('c1i'), pg_temp.mid('c2')), 'ok:done',
  'G10 B moves an invited carer');
select is(pg_temp.shape('c1i'), 'carer|-|c2|invited',
  'G11 the invited carer now reports to C2 and is still invited');
select lives_ok('set constraints all immediate',
  'G12 the tree passes every structure rule after the carer moves');
set constraints all deferred;

select is(pg_temp.move('p', pg_temp.mid('p2'), pg_temp.mid('p3')), 'ok:done',
  'G13 an admin moves an admin below them under a different admin in their branch');
select is(pg_temp.shape('p2') || ' ; ' || pg_temp.shape('p2c'),
  'admin|4|p3|active ; coordinator|5|p2|active',
  'G14 the admin reports to P3, and their coordinator came with them');
select is(pg_temp.move('a', pg_temp.mid('p2'), pg_temp.mid('a')), 'ok:done',
  'G15 the owner moves that admin up to report to the owner');
select is(pg_temp.shape('p2') || ' ; ' || pg_temp.shape('p2c'),
  'admin|2|a|active ; coordinator|3|p2|active',
  'G16 the priorities of the whole moved team are recomputed');
select lives_ok('set constraints all immediate',
  'G17 the tree passes every structure rule after the admin moves');
set constraints all deferred;

select is(pg_temp.move('z_1', pg_temp.mid('y'), pg_temp.mid('z_47')), 'ok:done',
  'G18 a move that puts the deepest report exactly on level 50 is allowed');
select is(pg_temp.shape('y') || ' ; ' || pg_temp.shape('y2') || ' ; ' || pg_temp.shape('y3'),
  'registered_manager|48|z_47|active ; coordinator|49|y|active ; carer|-|y2|active',
  'G19 the moved team sits at levels 48, 49 and 50');
select lives_ok('set constraints all immediate',
  'G20 the tree passes every structure rule after the deep move');
set constraints all deferred;

select is(pg_temp.orphans(), 0,
  'G21 after every move, no member has a deactivated manager');

select * from finish();
rollback;
