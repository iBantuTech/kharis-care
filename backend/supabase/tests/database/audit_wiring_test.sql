-- Task 5: audit wiring (migration 10). Each member and agency function writes
-- exactly one audit event, with the catalogue's details; a refused call writes
-- none; grants are unchanged. Catalogue: backend/docs/audit-events.md.
-- Everything rolls back at the end.
begin;
create extension if not exists pgtap with schema extensions;
select plan(27);

-- ===== Temporary helpers (they disappear when the test ends) =====
-- Fake, deterministic ids from a short name.
create function pg_temp.u(n text) returns uuid language sql immutable as $$
  select md5('kharis-aw-' || n)::uuid
$$;

-- Membership id of a fake user.
create function pg_temp.mid(n text) returns uuid language sql stable as $$
  select m.id from public.memberships m where m.user_id = pg_temp.u(n)
$$;

-- Run a query as a role and user (null user: no sub claim);
-- returns 'ok:<first value>' or 'error:<message>'.
create function pg_temp.run_as(r text, uid uuid, q text) returns text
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

-- Run a query as a signed-in actor.
create function pg_temp.call_as(actor text, q text) returns text language sql as $$
  select pg_temp.run_as('authenticated', pg_temp.u(actor), q)
$$;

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

-- Every audit event written after a given id, oldest first.
create function pg_temp.ev(since bigint) returns jsonb language sql stable as $$
  select coalesce(jsonb_agg(jsonb_build_object(
           'source', e.source, 'actor', e.actor_membership_id, 'action', e.action,
           'subject_type', e.subject_type, 'subject_id', e.subject_id,
           'details', e.details) order by e.id), '[]'::jsonb)
    from public.audit_events e where e.id > since
$$;

-- One expected event, in the same shape as ev().
create function pg_temp.e(src text, actor uuid, act text, stype text, sid uuid, det jsonb)
returns jsonb language sql immutable as $$
  select jsonb_build_object('source', src, 'actor', actor, 'action', act,
                            'subject_type', stype, 'subject_id', sid, 'details', det)
$$;

-- What each call returned and which events it wrote.
create temp table runs (label text primary key, result text, events jsonb);

-- Note the newest event, run the call, store its result and the new events.
create function pg_temp.act(label text, r text, uid uuid, q text) returns void
language plpgsql as $$
declare v_mark bigint; v_res text;
begin
  select coalesce(max(e.id), 0) into v_mark from public.audit_events e;
  v_res := pg_temp.run_as(r, uid, q);
  insert into pg_temp.runs values (label, v_res, pg_temp.ev(v_mark));
end $$;

-- The same, as a signed-in actor.
create function pg_temp.act_as(label text, actor text, q text) returns void
language sql as $$
  select pg_temp.act(label, 'authenticated', pg_temp.u(actor), q)
$$;

-- A stored run, and the expected one, as {result, events}.
create function pg_temp.got(label text) returns jsonb language sql stable as $$
  select jsonb_build_object('result', r.result, 'events', r.events)
    from pg_temp.runs r where r.label = got.label
$$;
create function pg_temp.want(result text, events jsonb) returns jsonb
language sql immutable as $$
  select jsonb_build_object('result', result, 'events', events)
$$;

-- ===== Fake data =====
-- Agency A: owner a manages managers b and c.
--   b manages coordinators b1 and b2 and carer bk; b1 manages carer b1k.
--   c manages coordinator c1 and carer ck.
-- Agency Y: its owner y is created in W11 (create_owner); then y adds
--   manager y1, who adds carer y1k; W12 contains the agency.
-- Every name contains "Test", so K03 can show that no name reaches an event.
insert into auth.users (id, email)
select pg_temp.u(n), n || '@test.local'
  from unnest(array['a', 'b', 'c', 'b1', 'b2', 'bk', 'b1k', 'c1', 'ck', 'd',
                    'newbie', 'y', 'y1', 'y1k']) n;

insert into public.agencies (id, name, country_code, time_zone) values
  (pg_temp.u('agencyA'), 'Agency A', 'GB', 'Europe/London'),
  (pg_temp.u('agencyY'), 'Agency Y', 'GB', 'Europe/London');

do $$
begin
  perform private.create_owner(pg_temp.u('agencyA'), pg_temp.u('a'), 'Alpha Test');
  perform pg_temp.add_as('a', 'b', 'registered_manager', 'Bravo Test');
  perform pg_temp.add_as('a', 'c', 'registered_manager', 'Charlie Test');
  perform pg_temp.add_as('b', 'b1', 'coordinator', 'Bravo One Test');
  perform pg_temp.add_as('b', 'b2', 'coordinator', 'Bravo Two Test');
  perform pg_temp.add_as('b', 'bk', 'carer', 'Bravo Carer Test');
  perform pg_temp.add_as('b1', 'b1k', 'carer', 'Bravo One Carer Test');
  perform pg_temp.add_as('c', 'c1', 'coordinator', 'Charlie One Test');
  perform pg_temp.add_as('c', 'ck', 'carer', 'Charlie Carer Test');
end $$;

-- ===== The calls, in order (each stores its result and its events) =====
do $$
begin
  perform pg_temp.act_as('W01', 'a', format(
    $q$select public.add_member(%L, 'registered_manager', 'Delta Test')::text$q$, pg_temp.u('d')));
  perform pg_temp.act_as('W02', 'b', format(
    $q$select 'done' from public.rename_member(%L, 'Renamed Test Person')$q$, pg_temp.mid('b1k')));
  perform pg_temp.act_as('W03', 'b1k', format(
    $q$select 'done' from public.rename_member(%L, 'Self Renamed Test')$q$, pg_temp.mid('b1k')));
  perform pg_temp.act_as('W04', 'a', format(
    $q$select 'done' from public.rename_member(%L, 'Alpha Renamed Test')$q$, pg_temp.mid('a')));
  perform pg_temp.act_as('W05', 'b', format(
    $q$select public.deactivate_member(%L)::text$q$, pg_temp.mid('b1')));
  perform pg_temp.act_as('W06', 'b', format(
    $q$select public.deactivate_member(%L)::text$q$, pg_temp.mid('b2')));
  perform pg_temp.act_as('W07', 'b', format(
    $q$select 'done' from public.reactivate_member(%L)$q$, pg_temp.mid('b1')));
  perform pg_temp.act_as('W08', 'a', format(
    $q$select 'done' from public.reassign_member(%L, %L)$q$, pg_temp.mid('b1'), pg_temp.mid('c')));
  perform pg_temp.act_as('W09', 'b', format(
    $q$select public.change_member_role(%L, 'coordinator')::text$q$, pg_temp.mid('bk')));
  perform pg_temp.act_as('W10', 'a', format(
    $q$select public.change_member_role(%L, 'coordinator')::text$q$, pg_temp.mid('c')));
  perform pg_temp.act('W11', 'service_role', null, format(
    $q$select private.create_owner(%L, %L, 'Yankee Test')::text$q$,
    pg_temp.u('agencyY'), pg_temp.u('y')));
  perform pg_temp.add_as('y', 'y1', 'registered_manager', 'Yankee One Test');
  perform pg_temp.add_as('y1', 'y1k', 'carer', 'Yankee Carer Test');
  perform pg_temp.act('W12', 'service_role', null, format(
    $q$select private.contain_agency(%L)::text$q$, pg_temp.u('agencyY')));
  perform pg_temp.act('W13', 'service_role', null, format(
    $q$select private.contain_agency(%L)::text$q$, pg_temp.u('agencyNone')));

  -- Refused calls.
  perform pg_temp.act_as('F01', 'b1k', format(
    $q$select public.deactivate_member(%L)::text$q$, pg_temp.mid('ck')));
  perform pg_temp.act_as('F02', 'b', format(
    $q$select 'done' from public.rename_member(%L, 'Nobody Test')$q$, pg_temp.u('nobody')));
  perform pg_temp.act_as('F03', 'b2', format(
    $q$select public.add_member(%L, 'carer', 'Newbie Test')::text$q$, pg_temp.u('newbie')));
  perform pg_temp.act_as('F04', 'a', format(
    $q$select 'done' from public.reassign_member(%L, %L)$q$, pg_temp.mid('c1'), pg_temp.mid('a')));
  perform pg_temp.act_as('F05', 'b', format(
    $q$select public.change_member_role(%L, 'admin')::text$q$, pg_temp.mid('b')));
  perform pg_temp.act_as('F06', 'b', format(
    $q$select 'done' from public.reactivate_member(%L)$q$, pg_temp.mid('bk')));
end $$;

-- ===== W: one event per action =====
select is(pg_temp.got('W01'), pg_temp.want('ok:' || pg_temp.mid('d'), jsonb_build_array(
  pg_temp.e('app', pg_temp.mid('a'), 'member.added', 'member', pg_temp.mid('d'),
    jsonb_build_object('role', 'registered_manager', 'managed_by', pg_temp.mid('a'))))),
  'W01 add_member writes one member.added event with role and managed_by');

select is(pg_temp.got('W02'), pg_temp.want('ok:done', jsonb_build_array(
  pg_temp.e('app', pg_temp.mid('b'), 'member.renamed', 'member', pg_temp.mid('b1k'),
    jsonb_build_object('by_self', false)))),
  'W02 renaming someone below writes one member.renamed event, by_self false');

select is(pg_temp.got('W03'), pg_temp.want('ok:done', jsonb_build_array(
  pg_temp.e('app', pg_temp.mid('b1k'), 'member.renamed', 'member', pg_temp.mid('b1k'),
    jsonb_build_object('by_self', true)))),
  'W03 a carer renaming themselves (no-lock path) writes one event, by_self true');

select is(pg_temp.got('W04'), pg_temp.want('ok:done', jsonb_build_array(
  pg_temp.e('app', pg_temp.mid('a'), 'member.renamed', 'member', pg_temp.mid('a'),
    jsonb_build_object('by_self', true)))),
  'W04 the owner renaming themselves (normal path) writes one event, by_self true');

select is(pg_temp.got('W05'), pg_temp.want('ok:1', jsonb_build_array(
  pg_temp.e('app', pg_temp.mid('b'), 'member.deactivated', 'member', pg_temp.mid('b1'),
    jsonb_build_object('reports_moved', 1, 'receiver', pg_temp.mid('b'))))),
  'W05 deactivating a member with a report writes reports_moved and receiver');

select is(pg_temp.got('W06'), pg_temp.want('ok:0', jsonb_build_array(
  pg_temp.e('app', pg_temp.mid('b'), 'member.deactivated', 'member', pg_temp.mid('b2'),
    jsonb_build_object('reports_moved', 0)))),
  'W06 deactivating a member with no reports writes reports_moved 0 and no receiver');

select is(pg_temp.got('W07'), pg_temp.want('ok:done', jsonb_build_array(
  pg_temp.e('app', pg_temp.mid('b'), 'member.reactivated', 'member', pg_temp.mid('b1'),
    jsonb_build_object('manager', pg_temp.mid('b'))))),
  'W07 reactivate_member writes one member.reactivated event with the new manager');

select is(pg_temp.got('W08'), pg_temp.want('ok:done', jsonb_build_array(
  pg_temp.e('app', pg_temp.mid('a'), 'member.reassigned', 'member', pg_temp.mid('b1'),
    jsonb_build_object('from_manager', pg_temp.mid('b'), 'to_manager', pg_temp.mid('c'))))),
  'W08 reassign_member writes one member.reassigned event with the old and new manager');

select is(pg_temp.got('W09'), pg_temp.want('ok:0', jsonb_build_array(
  pg_temp.e('app', pg_temp.mid('b'), 'member.role_changed', 'member', pg_temp.mid('bk'),
    jsonb_build_object('from_role', 'carer', 'to_role', 'coordinator', 'moved', 0)))),
  'W09 a promotion that stays writes one member.role_changed event, moved 0');

select is(pg_temp.got('W10'), pg_temp.want('ok:2', jsonb_build_array(
  pg_temp.e('app', pg_temp.mid('a'), 'member.role_changed', 'member', pg_temp.mid('c'),
    jsonb_build_object('from_role', 'registered_manager', 'to_role', 'coordinator', 'moved', 2)))),
  'W10 a demotion that moves two reports writes one member.role_changed event, moved 2');

select is(pg_temp.got('W11'), pg_temp.want('ok:' || pg_temp.mid('y'), jsonb_build_array(
  pg_temp.e('operator', null, 'member.owner_created', 'member', pg_temp.mid('y'), '{}'::jsonb))),
  'W11 create_owner writes one member.owner_created event, source operator, no actor');

select is(pg_temp.got('W12'), pg_temp.want('ok:3', jsonb_build_array(
  pg_temp.e('operator', null, 'agency.contained', 'agency', pg_temp.u('agencyY'),
    jsonb_build_object('members_deactivated', 3)))),
  'W12 contain_agency writes one agency.contained event, source operator');

select is(pg_temp.got('W13'), pg_temp.want('ok:0', '[]'::jsonb),
  'W13 contain_agency on an unknown agency still returns 0 and writes no event');

-- ===== F: refused calls write no event =====
select is(pg_temp.got('F01'), pg_temp.want('error:You cannot change this member', '[]'::jsonb),
  'F01 a carer refused deactivating someone writes no event');
select is(pg_temp.got('F02'), pg_temp.want('error:You cannot change this member', '[]'::jsonb),
  'F02 a rename of an unknown member (generic error) writes no event');
select is(pg_temp.got('F03'),
  pg_temp.want('error:Your access changed while this request was running', '[]'::jsonb),
  'F03 a deactivated (stale) actor refused adding a member writes no event');
select is(pg_temp.got('F04'),
  pg_temp.want('error:This member already reports to that person', '[]'::jsonb),
  'F04 a reassign refused after the locks are taken writes no event');
select is(pg_temp.got('F05'), pg_temp.want('error:You cannot change your own role', '[]'::jsonb),
  'F05 a refused role change writes no event');
select is(pg_temp.got('F06'), pg_temp.want('error:This member is not deactivated', '[]'::jsonb),
  'F06 a refused reactivation writes no event');

-- ===== K: the catalogue (every event of this file's agencies) =====
select is((
  select coalesce(string_agg(x.action || ':' || x.keys, '; '), '')
    from (select e.action,
                 coalesce((select string_agg(k, ',' order by k collate "C")
                             from jsonb_object_keys(e.details) k), '') as keys
            from public.audit_events e
           where e.agency_id in (pg_temp.u('agencyA'), pg_temp.u('agencyY'))) x
   where (x.action, x.keys) not in (values
     ('member.added', 'managed_by,role'),
     ('member.renamed', 'by_self'),
     ('member.deactivated', 'reports_moved'),
     ('member.deactivated', 'receiver,reports_moved'),
     ('member.reactivated', 'manager'),
     ('member.reassigned', 'from_manager,to_manager'),
     ('member.role_changed', 'from_role,moved,to_role'),
     ('member.owner_created', ''),
     ('agency.contained', 'members_deactivated'))),
  '', 'K01 every event has exactly the details keys its catalogue row lists');

select is((
  select string_agg(distinct e.action collate "C", ',' order by e.action collate "C")
    from public.audit_events e
   where e.agency_id in (pg_temp.u('agencyA'), pg_temp.u('agencyY'))),
  'agency.contained,member.added,member.deactivated,member.owner_created,'
  || 'member.reactivated,member.reassigned,member.renamed,member.role_changed',
  'K02 all eight catalogue actions were written');

select is((
  select count(*)::int from public.audit_events e
   where e.agency_id in (pg_temp.u('agencyA'), pg_temp.u('agencyY'))
     and e.details::text ilike '%test%'),
  0, 'K03 no event details contain a name');

-- ===== G: grants unchanged =====
create function pg_temp.lacking(r text, sigs text[], want boolean) returns text
language sql stable as $$
  select coalesce(string_agg(s, '; '), '') from unnest(sigs) s
   where has_function_privilege(r, s, 'execute') is distinct from want
$$;

select is(pg_temp.lacking('anon', array[
    'public.add_member(uuid, public.app_role, text)', 'public.rename_member(uuid, text)',
    'public.deactivate_member(uuid)', 'public.reactivate_member(uuid)',
    'public.reassign_member(uuid, uuid)', 'public.change_member_role(uuid, public.app_role)'],
    false), '',
  'G01 anon still cannot call any of the six member functions');
select is(pg_temp.lacking('authenticated', array[
    'public.add_member(uuid, public.app_role, text)', 'public.rename_member(uuid, text)',
    'public.deactivate_member(uuid)', 'public.reactivate_member(uuid)',
    'public.reassign_member(uuid, uuid)', 'public.change_member_role(uuid, public.app_role)'],
    true), '',
  'G02 signed-in users can still call all six member functions');
select is(pg_temp.lacking('authenticated', array[
    'private.create_owner(uuid, uuid, text)', 'private.contain_agency(uuid)'], false), '',
  'G03 signed-in users still cannot call create_owner or contain_agency');
select is(pg_temp.lacking('service_role', array[
    'private.create_owner(uuid, uuid, text)', 'private.contain_agency(uuid)'], true), '',
  'G04 the service role can still call create_owner and contain_agency');

-- ===== S: a real event through the read rule =====
select is(pg_temp.call_as('b1k',
    $q$select string_agg(e.action, ',') from public.audit_events e$q$),
  'ok:member.renamed',
  'S01 a carer sees exactly one event through the API: their own rename');

select * from finish();
rollback;
