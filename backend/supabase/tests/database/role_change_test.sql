-- Task 4: public.change_member_role (promote and demote).
-- Rules: backend/docs/staff-hierarchy.md. Everything rolls back at the end.
begin;
create extension if not exists pgtap with schema extensions;
select plan(53);

-- ===== Temporary helpers (they disappear when the test ends) =====
-- Fake, deterministic ids from a short name.
create function pg_temp.u(n text) returns uuid language sql immutable as $$
  select md5('kharis-rc-' || n)::uuid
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

-- change_member_role as a signed-in actor: 'ok:<members moved>' or 'error:<message>'.
create function pg_temp.chg(actor text, member uuid, new_role text) returns text
language sql as $$
  select pg_temp.call_as(actor,
    format('select public.change_member_role(%L, %L)::text', member, new_role))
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
     and m.agency_id in (pg_temp.u('agencyA'), pg_temp.u('agencyX'),
                         pg_temp.u('agencyZ'), pg_temp.u('agencyQ'))
$$;

-- ===== Fake data =====
-- Agency A: owner a manages managers b, c, e, g, n and admin p1.
--   b manages coordinators c1, c2, c3 and carers bk, bk2.
--     c1 manages carers c1k, c1k2, c1k3; c2 manages carer c2i (invited);
--     c3 manages carers c3k and c3kd (c3kd deactivated).
--   c manages coordinator d; d manages carers dk and dk2 (dk2 deactivated).
--   e manages coordinators e1, e2 and carer ek; e1 manages carer e1k.
--   g has no reports. n is deactivated and has no reports.
--   p1 (admin, priority 2) manages admin p2 (priority 3), managers m and m2,
--     coordinator p1c and carer p1k; p2 manages coordinator p2c.
-- Agency X: owner x manages manager x1.
-- Agency Z: admins z_1 > z_2 > ... > z_50 (z_50 has priority 50); carer zk is
--   planted under z_50 (level 51) for the depth safety net.
-- Agency Q: owner q manages manager q1; manager q2 is planted under q1 (a
--   manager under a manager) for the "outrank" safety net.
insert into auth.users (id, email)
select pg_temp.u(n), n || '@test.local'
  from unnest(array['a', 'b', 'c', 'e', 'g', 'n', 'c1', 'c2', 'c3', 'bk', 'bk2',
                    'c1k', 'c1k2', 'c1k3', 'c2i', 'c3k', 'c3kd', 'd', 'dk', 'dk2',
                    'e1', 'e2', 'ek', 'e1k', 'p1', 'p2', 'p2c', 'm', 'm2', 'p1c', 'p1k',
                    'x', 'x1', 'zk', 'q', 'q1', 'q2']
              || array(select 'z_' || i from generate_series(1, 50) i)) n;

insert into public.agencies (id, name, country_code, time_zone) values
  (pg_temp.u('agencyA'), 'Agency A', 'GB', 'Europe/London'),
  (pg_temp.u('agencyX'), 'Agency X', 'GB', 'Europe/London'),
  (pg_temp.u('agencyZ'), 'Agency Z', 'GB', 'Europe/London'),
  (pg_temp.u('agencyQ'), 'Agency Q', 'GB', 'Europe/London');

do $$
begin
  perform private.create_owner(pg_temp.u('agencyA'), pg_temp.u('a'), 'A');
  perform pg_temp.add_as('a', 'b', 'registered_manager', 'B');
  perform pg_temp.add_as('a', 'c', 'registered_manager', 'C');
  perform pg_temp.add_as('a', 'e', 'registered_manager', 'E');
  perform pg_temp.add_as('a', 'g', 'registered_manager', 'G');
  perform pg_temp.add_as('a', 'n', 'registered_manager', 'N');
  perform pg_temp.add_as('a', 'p1', 'admin', 'P1');
  perform pg_temp.add_as('b', 'c1', 'coordinator', 'C1');
  perform pg_temp.add_as('b', 'c2', 'coordinator', 'C2');
  perform pg_temp.add_as('b', 'c3', 'coordinator', 'C3');
  perform pg_temp.add_as('b', 'bk', 'carer', 'BK');
  perform pg_temp.add_as('b', 'bk2', 'carer', 'BK2');
  perform pg_temp.add_as('c1', 'c1k', 'carer', 'C1K');
  perform pg_temp.add_as('c1', 'c1k2', 'carer', 'C1K2');
  perform pg_temp.add_as('c1', 'c1k3', 'carer', 'C1K3');
  perform pg_temp.add_as('c2', 'c2i', 'carer', 'C2I');
  perform pg_temp.add_as('c3', 'c3k', 'carer', 'C3K');
  perform pg_temp.add_as('c3', 'c3kd', 'carer', 'C3KD');
  perform pg_temp.add_as('c', 'd', 'coordinator', 'D');
  perform pg_temp.add_as('d', 'dk', 'carer', 'DK');
  perform pg_temp.add_as('d', 'dk2', 'carer', 'DK2');
  perform pg_temp.add_as('e', 'e1', 'coordinator', 'E1');
  perform pg_temp.add_as('e', 'e2', 'coordinator', 'E2');
  perform pg_temp.add_as('e', 'ek', 'carer', 'EK');
  perform pg_temp.add_as('e1', 'e1k', 'carer', 'E1K');
  perform pg_temp.add_as('p1', 'p2', 'admin', 'P2');
  perform pg_temp.add_as('p1', 'm', 'registered_manager', 'M');
  perform pg_temp.add_as('p1', 'm2', 'registered_manager', 'M2');
  perform pg_temp.add_as('p1', 'p1c', 'coordinator', 'P1C');
  perform pg_temp.add_as('p1', 'p1k', 'carer', 'P1K');
  perform pg_temp.add_as('p2', 'p2c', 'coordinator', 'P2C');
  perform private.create_owner(pg_temp.u('agencyX'), pg_temp.u('x'), 'X');
  perform pg_temp.add_as('x', 'x1', 'registered_manager', 'X1');
  perform private.create_owner(pg_temp.u('agencyZ'), pg_temp.u('z_1'), 'Z1');
  for i in 2..50 loop
    perform pg_temp.add_as('z_' || (i - 1), 'z_' || i, 'admin', 'Z' || i);
  end loop;
  perform private.create_owner(pg_temp.u('agencyQ'), pg_temp.u('q'), 'Q');
  perform pg_temp.add_as('q', 'q1', 'registered_manager', 'Q1');
end $$;

-- Privileged path: dk2, c3kd and n are deactivated (none has reports), and
-- c2i is an invited member.
update public.memberships set status = 'deactivated', deactivated_at = now()
 where user_id in (pg_temp.u('dk2'), pg_temp.u('c3kd'), pg_temp.u('n'));
update public.memberships set status = 'invited'
 where user_id = pg_temp.u('c2i');

-- Safety nets. These two shapes cannot be built legitimately (the structure
-- check refuses them on every path), so the structure trigger is switched off
-- for a moment to plant them, as in member_changes_test.sql (W11). Pending
-- checks must run first: Postgres refuses to alter a table while deferred
-- checks are still waiting.
set constraints all immediate;
alter table public.memberships disable trigger memberships_structure;
insert into public.memberships (user_id, agency_id, role, status, full_name, managed_by, priority)
values
  (pg_temp.u('zk'), pg_temp.u('agencyZ'), 'carer', 'active', 'ZK', pg_temp.mid('z_50'), null),
  (pg_temp.u('q2'), pg_temp.u('agencyQ'), 'registered_manager', 'active', 'Q2', pg_temp.mid('q1'), 3);
alter table public.memberships enable trigger memberships_structure;
set constraints all deferred;

-- ===== R01-R19: refused (the tree as built) =====
select ok(pg_temp.chg('b', pg_temp.mid('dk'), 'coordinator') like '%You cannot change this member%',
  'R01 a manager cannot change someone in another manager''s branch');
select ok(pg_temp.chg('c1', pg_temp.mid('c1k'), 'coordinator') like '%Coordinators cannot change roles%',
  'R02 a coordinator cannot change roles, even for their own carer');
select ok(pg_temp.chg('c1k', pg_temp.mid('bk'), 'coordinator') like '%You cannot change this member%',
  'R03 a carer cannot change anyone''s role');
select ok(pg_temp.chg('b', pg_temp.mid('b'), 'admin') like '%You cannot change your own role%',
  'R04 nobody can change their own role');
select ok(pg_temp.chg('p1', pg_temp.mid('a'), 'registered_manager') like '%You cannot change this member%',
  'R05 nobody can change the owner');
select ok(pg_temp.chg('a', pg_temp.mid('dk2'), 'coordinator')
    like '%This member is deactivated; reactivate them first%',
  'R06 a deactivated member must be reactivated first');
select ok(pg_temp.chg('a', pg_temp.mid('bk'), 'carer') like '%This member already has that role%',
  'R07 the new role must differ from the current one');
select ok(pg_temp.chg('b', pg_temp.mid('c2'), 'registered_manager')
    like '%You cannot give someone that role%',
  'R08 a manager cannot make anyone a manager');
select ok(pg_temp.chg('b', pg_temp.mid('c2'), 'admin') like '%You cannot give someone that role%',
  'R09 a manager cannot make anyone an admin');
select ok(pg_temp.chg('q1', pg_temp.mid('q2'), 'coordinator')
    like '%You cannot change the role of someone at this level%',
  'R10 the actor must outrank the member''s current role (planted manager under a manager)');
select ok(pg_temp.chg('a', pg_temp.mid('x1'), 'coordinator') like '%You cannot change this member%',
  'R11 nobody can change a member of another agency');
select ok(pg_temp.chg('a', pg_temp.u('nobody'), 'coordinator') like '%You cannot change this member%',
  'R12 an unknown member gives the generic error');
select is(pg_temp.chg('a', pg_temp.mid('x1'), 'coordinator'),
          pg_temp.chg('a', pg_temp.u('nobody'), 'coordinator'),
  'R13 a member in another agency and an unknown member give the identical message');
select ok(pg_temp.chg('n', pg_temp.mid('bk'), 'coordinator')
    like '%Your access changed while this request was running%',
  'R14 a deactivated actor cannot change anyone');
select ok(pg_temp.call_as('a',
    format('select public.change_member_role(%L, null)::text', pg_temp.mid('bk')))
    like '%A new role is required%',
  'R15 a new role is required');
select ok(pg_temp.exec_as('anon', null,
    format('select public.change_member_role(%L, %L)', pg_temp.mid('bk'), 'coordinator'))
    like 'error:permission denied%',
  'R16 anonymous users cannot call change_member_role');
select ok(pg_temp.chg('z_1', pg_temp.mid('zk'), 'coordinator')
    like '%The staff tree cannot be deeper than 50 levels, so this member cannot be moved there%',
  'R17 a promotion that would leave someone below level 50 is refused');
select is(pg_temp.shape('dk') || ' ; ' || pg_temp.shape('dk2') || ' ; ' || pg_temp.shape('c1k')
          || ' ; ' || pg_temp.shape('bk') || ' ; ' || pg_temp.shape('c2') || ' ; ' || pg_temp.shape('b')
          || ' ; ' || pg_temp.shape('x1') || ' ; ' || pg_temp.shape('q2'),
  'carer|-|d|active ; carer|-|d|deactivated ; carer|-|c1|active ; carer|-|b|active ; '
  || 'coordinator|3|b|active ; registered_manager|2|a|active ; registered_manager|2|x|active ; '
  || 'registered_manager|3|q1|active',
  'R18 the refused changes changed nothing');
select is(pg_temp.shape('zk'), 'carer|-|z_50|active',
  'R19 the refused deep promotion changed nothing');

-- ===== Allowed: demotions (first, while b is still a manager) =====
select is(pg_temp.chg('b', pg_temp.mid('c3'), 'carer'), 'ok:2',
  'D01 B demotes coordinator C3 to carer; both of C3''s carers move');
select is(pg_temp.shape('c3') || ' ; ' || pg_temp.shape('c3k') || ' ; ' || pg_temp.shape('c3kd'),
  'carer|-|b|active ; carer|-|b|active ; carer|-|b|deactivated',
  'D02 C3 is a carer with no priority; their carers, the deactivated one too, now report to B');
select lives_ok('set constraints all immediate',
  'D03 the tree passes every structure rule after D01');
set constraints all deferred;

select is(pg_temp.chg('a', pg_temp.mid('e'), 'coordinator'), 'ok:2',
  'D04 A demotes manager E to coordinator; E''s two coordinators move');
select is(pg_temp.shape('e') || ' ; ' || pg_temp.shape('e1') || ' ; ' || pg_temp.shape('e1k')
          || ' ; ' || pg_temp.shape('e2') || ' ; ' || pg_temp.shape('ek'),
  'coordinator|2|a|active ; coordinator|2|a|active ; carer|-|e1|active ; '
  || 'coordinator|2|a|active ; carer|-|e|active',
  'D05 E''s coordinators (with their carers) move to A; E keeps their carer and priority 2');
select lives_ok('set constraints all immediate',
  'D06 the tree passes every structure rule after D04');
set constraints all deferred;

select is(pg_temp.chg('p1', pg_temp.mid('m'), 'admin'), 'ok:0',
  'D07 P1 promotes manager M to admin');
select is(pg_temp.shape('m'), 'admin|3|p1|active',
  'D08 M stays under P1 (an admin may manage an admin below them)');
select lives_ok('set constraints all immediate',
  'D09 the tree passes every structure rule after D07');
set constraints all deferred;

select is(pg_temp.chg('a', pg_temp.mid('p1'), 'registered_manager'), 'ok:3',
  'D10 A demotes admin P1 to manager; P1''s admins and manager move');
select is(pg_temp.shape('p1') || ' ; ' || pg_temp.shape('p2') || ' ; ' || pg_temp.shape('p2c')
          || ' ; ' || pg_temp.shape('m') || ' ; ' || pg_temp.shape('m2')
          || ' ; ' || pg_temp.shape('p1c') || ' ; ' || pg_temp.shape('p1k'),
  'registered_manager|2|a|active ; admin|2|a|active ; coordinator|3|p2|active ; '
  || 'admin|2|a|active ; registered_manager|2|a|active ; coordinator|3|p1|active ; carer|-|p1|active',
  'D11 P2 (with their team), M and M2 move to A; P1 keeps their coordinator and carer');
select lives_ok('set constraints all immediate',
  'D12 the tree passes every structure rule after D10');
set constraints all deferred;

select is(pg_temp.chg('a', pg_temp.mid('g'), 'coordinator'), 'ok:0',
  'D13 A demotes manager G, who has no reports');
select is(pg_temp.shape('g'), 'coordinator|2|a|active',
  'D14 G is a coordinator in the same place');
select lives_ok('set constraints all immediate',
  'D15 the tree passes every structure rule after D13');
set constraints all deferred;

-- ===== Allowed: promotions =====
select is(pg_temp.chg('b', pg_temp.mid('c1k'), 'coordinator'), 'ok:1',
  'P01 B promotes a carer under coordinator C1 to coordinator');
select is(pg_temp.shape('c1k'), 'coordinator|3|b|active',
  'P02 the new coordinator moves under B (C1 cannot manage a coordinator) with priority 3');
select lives_ok('set constraints all immediate',
  'P03 the tree passes every structure rule after P01');
set constraints all deferred;

select is(pg_temp.chg('a', pg_temp.mid('c1k2'), 'coordinator'), 'ok:1',
  'P04 the owner promotes another carer under C1 to coordinator');
select is(pg_temp.shape('c1k2'), 'coordinator|3|b|active',
  'P05 they land under B, the nearest person who can manage them, not under the owner');
select lives_ok('set constraints all immediate',
  'P06 the tree passes every structure rule after P04');
set constraints all deferred;

select is(pg_temp.chg('a', pg_temp.mid('bk'), 'coordinator'), 'ok:0',
  'P07 the owner promotes a carer who reports directly to B');
select is(pg_temp.shape('bk'), 'coordinator|3|b|active',
  'P08 they stay under B and get a priority');
select lives_ok('set constraints all immediate',
  'P09 the tree passes every structure rule after P07');
set constraints all deferred;

select is(pg_temp.chg('b', pg_temp.mid('c2i'), 'coordinator'), 'ok:1',
  'P10 B promotes an invited carer under C2');
select is(pg_temp.shape('c2i'), 'coordinator|3|b|invited',
  'P11 they move under B and are still invited');
select lives_ok('set constraints all immediate',
  'P12 the tree passes every structure rule after P10');
set constraints all deferred;

select is(pg_temp.chg('a', pg_temp.mid('c1'), 'registered_manager'), 'ok:1',
  'P13 the owner promotes coordinator C1 to manager');
select is(pg_temp.shape('c1') || ' ; ' || pg_temp.shape('c1k3'),
  'registered_manager|2|a|active ; carer|-|c1|active',
  'P14 C1 moves under the owner (B cannot manage a manager) and keeps their carer');
select lives_ok('set constraints all immediate',
  'P15 the tree passes every structure rule after P13');
set constraints all deferred;

select is(pg_temp.chg('a', pg_temp.mid('b'), 'admin'), 'ok:0',
  'P16 the owner promotes manager B to admin');
select is(pg_temp.shape('b') || ' ; ' || pg_temp.shape('c2') || ' ; ' || pg_temp.shape('c1k')
          || ' ; ' || pg_temp.shape('c3') || ' ; ' || pg_temp.shape('bk2'),
  'admin|2|a|active ; coordinator|3|b|active ; coordinator|3|b|active ; '
  || 'carer|-|b|active ; carer|-|b|active',
  'P17 B stays under the owner with priority 2, and B''s team stays with correct priorities');
select lives_ok('set constraints all immediate',
  'P18 the tree passes every structure rule after P16');
set constraints all deferred;

select is(pg_temp.orphans(), 0,
  'F01 after every change, no member has a deactivated manager');

select * from finish();
rollback;
