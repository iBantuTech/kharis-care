-- Task 6: clients follow their responsible person (migration 13).
-- deactivate_member moves the member's clients to the receiver of their
-- reports; change_member_role does the same when demoting to carer. Nothing
-- else about the two functions changes. The commit-time rule (migration 11)
-- is the safety net. Rules: backend/docs/clients.md. Fake data only.
-- Everything rolls back at the end.
begin;
create extension if not exists pgtap with schema extensions;
select plan(19);

-- ===== Temporary helpers (they disappear when the test ends) =====
-- Fake, deterministic ids from a short name.
create function pg_temp.u(n text) returns uuid language sql immutable as $$
  select md5('kharis-cfw-' || n)::uuid
$$;

-- Membership id of a fake user.
create function pg_temp.mid(n text) returns uuid language sql stable as $$
  select m.id from public.memberships m where m.user_id = pg_temp.u(n)
$$;

-- Id of a fixture client from the first word of its name.
create function pg_temp.cid(k text) returns uuid language sql stable as $$
  select c.id from public.clients c where c.display_name = k || ' Testclient'
$$;

-- Run a query as a role and user (null user: no sub claim), then run the
-- commit-time checks at once. Returns 'ok:<first value>' or 'error:<message>'.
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
    set constraints all immediate;
    set constraints all deferred;
    msg := 'ok:' || coalesce(v, '');
  exception when others then
    msg := 'error:' || sqlerrm;
  end;
  reset role;
  perform set_config('request.jwt.claims', '', true);
  return msg;
end $$;

-- Run statements as postgres with a signed-in user id on the session (so
-- auth.uid() returns it), run the commit-time checks now, then undo
-- everything. Returns 'ok' or 'error:<message>'.
create function pg_temp.try(q text, uid uuid) returns text
language plpgsql as $$
declare msg text;
begin
  begin
    perform set_config('request.jwt.claims',
      json_build_object('sub', uid, 'role', 'authenticated')::text, true);
    execute q;
    set constraints all immediate;
    raise exception 'kharis-test-undo';
  exception when others then
    msg := case when sqlerrm = 'kharis-test-undo' then 'ok' else 'error:' || sqlerrm end;
  end;
  perform set_config('request.jwt.claims', '', true);
  set constraints all deferred;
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

-- add_client as a signed-in actor, fake details. Fails loudly (for fixtures).
create function pg_temp.add_fix(actor text, nm text, resp text) returns uuid
language plpgsql as $$
declare
  v      uuid;
  v_resp uuid := pg_temp.mid(resp);
begin
  perform set_config('request.jwt.claims',
    json_build_object('sub', pg_temp.u(actor), 'role', 'authenticated')::text, true);
  set local role authenticated;
  v := public.add_client(nm || ' Testclient', null, '1950-05-05', '9 Test Lane', null,
                         'Testville', 'ZZ9 9ZZ', null, null, v_resp);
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

-- One expected app event, in the same shape as ev().
create function pg_temp.e(actor uuid, act text, stype text, sid uuid, det jsonb)
returns jsonb language sql immutable as $$
  select jsonb_build_object('source', 'app', 'actor', actor, 'action', act,
                            'subject_type', stype, 'subject_id', sid, 'details', det)
$$;

-- The expected client.responsible_changed events for some clients, in the
-- order the functions write them (client id order).
create function pg_temp.moved(actor uuid, clients uuid[], from_m uuid, to_m uuid)
returns jsonb language sql immutable as $$
  select coalesce(jsonb_agg(pg_temp.e(actor, 'client.responsible_changed', 'client', k,
           jsonb_build_object('from_responsible', from_m, 'to_responsible', to_m)) order by k),
         '[]'::jsonb)
    from unnest(clients) k
$$;

-- What each call returned and which events it wrote.
create temp table runs (label text primary key, result text, events jsonb);

create function pg_temp.act(label text, r text, uid uuid, q text) returns void
language plpgsql as $$
declare v_mark bigint; v_res text;
begin
  select coalesce(max(e.id), 0) into v_mark from public.audit_events e;
  v_res := pg_temp.run_as(r, uid, q);
  insert into pg_temp.runs values (label, v_res, pg_temp.ev(v_mark));
end $$;

create function pg_temp.act_as(label text, actor text, q text) returns void
language sql as $$
  select pg_temp.act(label, 'authenticated', pg_temp.u(actor), q)
$$;

-- Store a fact about the data at this moment (as postgres), for a later check.
create function pg_temp.snap(label text, q text) returns void
language plpgsql as $$
declare v text;
begin
  execute q into v;
  insert into pg_temp.runs values (label, v, null);
end $$;

create function pg_temp.got(label text) returns jsonb language sql stable as $$
  select jsonb_build_object('result', r.result, 'events', r.events)
    from pg_temp.runs r where r.label = got.label
$$;
create function pg_temp.want(result text, events jsonb) returns jsonb
language sql immutable as $$
  select jsonb_build_object('result', result, 'events', events)
$$;

-- The calls.
create function pg_temp.deact(m text) returns text language sql stable as $$
  select format('select public.deactivate_member(%L)::text', pg_temp.mid(m))
$$;
create function pg_temp.chg(m text, r text) returns text language sql stable as $$
  select format('select public.change_member_role(%L, %L)::text', pg_temp.mid(m), r)
$$;

-- ===== Fake data =====
-- Agency A: owner a manages admin p and managers b, c and m.
--   b manages coordinators b1, b2 and b3; b1 manages carer b1k; b3 manages carer b3k.
--   c manages coordinator c1; c1 manages carer c1k. c is deactivated (operator path).
--   m manages coordinator m1.
-- Clients: One and Two (responsible b1), Three (c1), Four (b), Five and Six
--   (b3), Seven (m1), Eight (m), Nine (p). b2 has none.
-- Agency Y: owner y manages coordinator y1; client Ten (y1).
insert into auth.users (id, email)
select pg_temp.u(n), n || '@test.local'
  from unnest(array['a', 'p', 'b', 'c', 'm', 'b1', 'b2', 'b3', 'b1k', 'b3k',
                    'c1', 'c1k', 'm1', 'y', 'y1']) n;

insert into public.agencies (id, name, country_code, time_zone) values
  (pg_temp.u('agencyA'), 'Agency A', 'GB', 'Europe/London'),
  (pg_temp.u('agencyY'), 'Agency Y', 'GB', 'Europe/London');

do $$
begin
  perform private.create_owner(pg_temp.u('agencyA'), pg_temp.u('a'), 'A');
  perform pg_temp.add_as('a', 'p', 'admin', 'P');
  perform pg_temp.add_as('a', 'b', 'registered_manager', 'B');
  perform pg_temp.add_as('a', 'c', 'registered_manager', 'C');
  perform pg_temp.add_as('a', 'm', 'registered_manager', 'M');
  perform pg_temp.add_as('b', 'b1', 'coordinator', 'B1');
  perform pg_temp.add_as('b', 'b2', 'coordinator', 'B2');
  perform pg_temp.add_as('b', 'b3', 'coordinator', 'B3');
  perform pg_temp.add_as('b1', 'b1k', 'carer', 'B1K');
  perform pg_temp.add_as('b3', 'b3k', 'carer', 'B3K');
  perform pg_temp.add_as('c', 'c1', 'coordinator', 'C1');
  perform pg_temp.add_as('c1', 'c1k', 'carer', 'C1K');
  perform pg_temp.add_as('m', 'm1', 'coordinator', 'M1');
  perform private.create_owner(pg_temp.u('agencyY'), pg_temp.u('y'), 'Y');
  perform pg_temp.add_as('y', 'y1', 'coordinator', 'Y1');

  perform pg_temp.add_fix('b1', 'One', 'b1');
  perform pg_temp.add_fix('b1', 'Two', 'b1');
  perform pg_temp.add_fix('c1', 'Three', 'c1');
  perform pg_temp.add_fix('b', 'Four', 'b');
  perform pg_temp.add_fix('b3', 'Five', 'b3');
  perform pg_temp.add_fix('b', 'Six', 'b3');
  perform pg_temp.add_fix('m1', 'Seven', 'm1');
  perform pg_temp.add_fix('m', 'Eight', 'm');
  perform pg_temp.add_fix('p', 'Nine', 'p');
  perform pg_temp.add_fix('y', 'Ten', 'y1');
end $$;

-- Operator path: manager c is deactivated; c1 still reports to c.
update public.memberships set status = 'deactivated', deactivated_at = now()
 where user_id = pg_temp.u('c');

-- Run every pending deferred check once now, so the calls below start clean.
set constraints all immediate;
set constraints all deferred;

-- Safety-net copies: the live functions with the migration 13 client move
-- cut out (the block that starts with "-- Added in migration 13:"), so they
-- behave like the functions before this task.
do $$
declare v_def text;
begin
  v_def := pg_get_functiondef('public.deactivate_member(uuid)'::regprocedure);
  v_def := regexp_replace(v_def, '-- Added in migration 13:.*?end loop;', '');
  v_def := replace(v_def, 'public.deactivate_member(', 'pg_temp.deactivate_no_move(');
  execute v_def;
  v_def := pg_get_functiondef('public.change_member_role(uuid, public.app_role)'::regprocedure);
  v_def := regexp_replace(v_def, '-- Added in migration 13:.*?end loop;\s*end if;', '');
  v_def := replace(v_def, 'public.change_member_role(', 'pg_temp.change_role_no_move(');
  execute v_def;
end $$;

-- ===== The calls, in order (each stores its result and its events) =====
do $$
begin
  -- Safety net (each undone straight away).
  insert into pg_temp.runs values ('N01', pg_temp.try(
    format('select pg_temp.deactivate_no_move(%L)', pg_temp.mid('b1')), pg_temp.u('b')), null);
  insert into pg_temp.runs values ('N02', pg_temp.try(
    format('select pg_temp.change_role_no_move(%L, ''carer'')', pg_temp.mid('b3')), pg_temp.u('a')), null);
  perform pg_temp.snap('N00', $q$
    select (position('clients' in pg_get_functiondef('pg_temp.deactivate_no_move(uuid)'::regprocedure)) = 0
        and position('clients' in pg_get_functiondef('pg_temp.change_role_no_move(uuid, public.app_role)'::regprocedure)) = 0)::text$q$);

  -- Deactivation.
  perform pg_temp.act_as('D01', 'b', pg_temp.deact('b1'));
  perform pg_temp.snap('D02', format($q$
    select ((select count(*) from public.clients c
              where c.id in (%L, %L) and c.responsible_member_id = %L) = 2
        and (select m.managed_by from public.memberships m where m.id = %L) = %L)::text$q$,
    pg_temp.cid('One'), pg_temp.cid('Two'), pg_temp.mid('b'), pg_temp.mid('b1k'), pg_temp.mid('b')));
  perform pg_temp.act_as('D03', 'a', pg_temp.deact('c1'));
  perform pg_temp.act_as('D04', 'b', pg_temp.deact('b2'));
  perform pg_temp.act_as('D05', 'b', format('select ''done'' from public.reactivate_member(%L)', pg_temp.mid('b1')));
  perform pg_temp.snap('D05s', format($q$
    select (select m.status from public.memberships m where m.id = %L)
        || '/' || (select count(*) from public.clients c where c.responsible_member_id = %L)::text$q$,
    pg_temp.mid('b1'), pg_temp.mid('b1')));

  -- Role changes.
  perform pg_temp.act_as('R01', 'a', pg_temp.chg('b3', 'carer'));
  perform pg_temp.snap('R02', format($q$
    select ((select count(*) from public.clients c
              where c.id in (%L, %L) and c.responsible_member_id = %L) = 2
        and (select m.managed_by from public.memberships m where m.id = %L) = %L)::text$q$,
    pg_temp.cid('Five'), pg_temp.cid('Six'), pg_temp.mid('b'), pg_temp.mid('b3k'), pg_temp.mid('b')));
  perform pg_temp.act_as('R03', 'a', pg_temp.chg('m1', 'registered_manager'));
  perform pg_temp.act_as('R04', 'a', pg_temp.chg('m', 'coordinator'));
  perform pg_temp.act_as('R05', 'a', pg_temp.chg('p', 'registered_manager'));
  perform pg_temp.snap('R06', format($q$
    select ((select c.responsible_member_id from public.clients c where c.id = %L) = %L
        and (select c.responsible_member_id from public.clients c where c.id = %L) = %L
        and (select c.responsible_member_id from public.clients c where c.id = %L) = %L)::text$q$,
    pg_temp.cid('Seven'), pg_temp.mid('m1'), pg_temp.cid('Eight'), pg_temp.mid('m'),
    pg_temp.cid('Nine'), pg_temp.mid('p')));

  -- A manager holding their own and inherited clients.
  perform pg_temp.act_as('D06', 'a', pg_temp.deact('b'));
  perform pg_temp.snap('D07', format($q$
    select (select count(*) from public.clients c where c.responsible_member_id = %L)::text
        || '/' || (select count(*) from public.clients c
                    where c.id in (%L, %L, %L, %L, %L) and c.responsible_member_id = %L)::text$q$,
    pg_temp.mid('b'), pg_temp.cid('One'), pg_temp.cid('Two'), pg_temp.cid('Four'),
    pg_temp.cid('Five'), pg_temp.cid('Six'), pg_temp.mid('a')));

  -- Containment of an agency with clients (operator path).
  perform pg_temp.act('C01', 'service_role', null,
    format('select private.contain_agency(%L)::text', pg_temp.u('agencyY')));
  perform pg_temp.snap('C02', format($q$
    select ((select c.responsible_member_id from public.clients c where c.id = %L) = %L
        and (select m.status from public.memberships m where m.id = %L) = 'deactivated')::text$q$,
    pg_temp.cid('Ten'), pg_temp.mid('y1'), pg_temp.mid('y1')));
end $$;

-- ===== N01-N02: the safety net =====
select ok(pg_temp.got('N00')->>'result' = 'true'
          and pg_temp.got('N01')->>'result'
              like 'error:A client''s responsible person must be an active member of the agency who is not a carer%',
  'N01 without the client move, deactivating a responsible person is refused at commit');
select ok(pg_temp.got('N02')->>'result'
              like 'error:A client''s responsible person must be an active member of the agency who is not a carer%',
  'N02 without the client move, demoting a responsible person to carer is refused at commit');

-- ===== D01-D07: deactivation =====
select is(pg_temp.got('D01'), pg_temp.want('ok:1',
  pg_temp.moved(pg_temp.mid('b'), array[pg_temp.cid('One'), pg_temp.cid('Two')],
                pg_temp.mid('b1'), pg_temp.mid('b'))
  || jsonb_build_array(pg_temp.e(pg_temp.mid('b'), 'member.deactivated', 'member', pg_temp.mid('b1'),
       jsonb_build_object('reports_moved', 1, 'receiver', pg_temp.mid('b'))))),
  'D01 deactivating a coordinator moves their two clients, one event each by the deactivator; the member event and return value are unchanged');
select is(pg_temp.got('D02')->>'result', 'true',
  'D02 the clients and the carer went to the same receiver');
select is(pg_temp.got('D03'), pg_temp.want('ok:1',
  pg_temp.moved(pg_temp.mid('a'), array[pg_temp.cid('Three')], pg_temp.mid('c1'), pg_temp.mid('a'))
  || jsonb_build_array(pg_temp.e(pg_temp.mid('a'), 'member.deactivated', 'member', pg_temp.mid('c1'),
       jsonb_build_object('reports_moved', 1, 'receiver', pg_temp.mid('a'))))),
  'D03 when the manager is already deactivated, the client goes to the nearest active person above, like the reports');
select is(pg_temp.got('D04'), pg_temp.want('ok:0', jsonb_build_array(
  pg_temp.e(pg_temp.mid('b'), 'member.deactivated', 'member', pg_temp.mid('b2'),
    jsonb_build_object('reports_moved', 0)))),
  'D04 a member with no clients behaves exactly as before: one member event, no client events');
select is((pg_temp.got('D05')->>'result') || ' ' || (pg_temp.got('D05s')->>'result'), 'ok:done active/0',
  'D05 reactivating a member works, and does not move their clients back');
select is(pg_temp.got('D06'), pg_temp.want('ok:5',
  pg_temp.moved(pg_temp.mid('a'),
                array[pg_temp.cid('One'), pg_temp.cid('Two'), pg_temp.cid('Four'),
                      pg_temp.cid('Five'), pg_temp.cid('Six')],
                pg_temp.mid('b'), pg_temp.mid('a'))
  || jsonb_build_array(pg_temp.e(pg_temp.mid('a'), 'member.deactivated', 'member', pg_temp.mid('b'),
       jsonb_build_object('reports_moved', 5, 'receiver', pg_temp.mid('a'))))),
  'D06 deactivating a manager moves all five of their clients, own and inherited, one event each, then the member event');
select is(pg_temp.got('D07')->>'result', '0/5',
  'D07 the manager holds no clients afterwards; all five are with the owner');

-- ===== R01-R06: role changes =====
select is(pg_temp.got('R01'), pg_temp.want('ok:1',
  pg_temp.moved(pg_temp.mid('a'), array[pg_temp.cid('Five'), pg_temp.cid('Six')],
                pg_temp.mid('b3'), pg_temp.mid('b'))
  || jsonb_build_array(pg_temp.e(pg_temp.mid('a'), 'member.role_changed', 'member', pg_temp.mid('b3'),
       jsonb_build_object('from_role', 'coordinator', 'to_role', 'carer', 'moved', 1)))),
  'R01 demoting a coordinator to carer moves their clients, one event each; moved still counts members only');
select is(pg_temp.got('R02')->>'result', 'true',
  'R02 the clients and the carer went to the same person');
select is(pg_temp.got('R03'), pg_temp.want('ok:1', jsonb_build_array(
  pg_temp.e(pg_temp.mid('a'), 'member.role_changed', 'member', pg_temp.mid('m1'),
    jsonb_build_object('from_role', 'coordinator', 'to_role', 'registered_manager', 'moved', 1)))),
  'R03 promoting a responsible coordinator moves no clients');
select is(pg_temp.got('R04'), pg_temp.want('ok:0', jsonb_build_array(
  pg_temp.e(pg_temp.mid('a'), 'member.role_changed', 'member', pg_temp.mid('m'),
    jsonb_build_object('from_role', 'registered_manager', 'to_role', 'coordinator', 'moved', 0)))),
  'R04 demoting a responsible manager to coordinator moves no clients');
select is(pg_temp.got('R05'), pg_temp.want('ok:0', jsonb_build_array(
  pg_temp.e(pg_temp.mid('a'), 'member.role_changed', 'member', pg_temp.mid('p'),
    jsonb_build_object('from_role', 'admin', 'to_role', 'registered_manager', 'moved', 0)))),
  'R05 demoting a responsible admin to manager moves no clients');
select is(pg_temp.got('R06')->>'result', 'true',
  'R06 after those three changes every client is still with the same person');

-- ===== C01-C02: containment =====
select is(pg_temp.got('C01')->>'result', 'ok:2',
  'C01 containing an agency with clients still works');
select is(pg_temp.got('C02')->>'result', 'true',
  'C02 ... and the client keeps its now-deactivated responsible person');

-- ===== G01-G02: grants unchanged =====
select ok(not has_function_privilege('anon', 'public.deactivate_member(uuid)', 'execute')
      and not has_function_privilege('anon', 'public.change_member_role(uuid, public.app_role)', 'execute'),
  'G01 anon still cannot call deactivate_member or change_member_role');
select ok(has_function_privilege('authenticated', 'public.deactivate_member(uuid)', 'execute')
      and has_function_privilege('authenticated', 'public.change_member_role(uuid, public.app_role)', 'execute'),
  'G02 signed-in users can still call both');

select * from finish();
rollback;
