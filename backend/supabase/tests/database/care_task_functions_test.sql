-- Task 18: the managers' side of care tasks (migration 31): add_client_task,
-- retire_client_task, add_visit_task, withdraw_visit_task, and add_visit
-- copying the client's usual tasks. Who may call them, what they refuse, which
-- visits change, and the audit events.
-- Rules: backend/docs/care-tasks.md. Fake data only. Everything rolls back.
begin;
create extension if not exists pgtap with schema extensions;
select plan(62);

-- ===== Temporary helpers (they disappear when the test ends) =====
-- Fake, deterministic ids from a short name.
create function pg_temp.u(n text) returns uuid language sql immutable as $$
  select md5('kharis-ctf-' || n)::uuid
$$;

-- Membership id of a fake user.
create function pg_temp.mid(n text) returns uuid language sql stable as $$
  select m.id from public.memberships m where m.user_id = pg_temp.u(n)
$$;

-- Run a query as a role and user and keep its effects; returns
-- 'ok:<first value>' or 'error:<message>' (a refused call changes nothing).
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

-- The same for a signed-in fake user.
create function pg_temp.as_user(n text, q text) returns text language sql as $$
  select pg_temp.q_as('authenticated', pg_temp.u(n), q)
$$;

-- Run a statement as a signed-in user and keep it. Fails loudly (for fixtures).
create function pg_temp.do_as(actor text, q text) returns void
language plpgsql as $$
begin
  perform set_config('request.jwt.claims',
    json_build_object('sub', pg_temp.u(actor), 'role', 'authenticated')::text, true);
  set local role authenticated;
  execute q;
  reset role;
  perform set_config('request.jwt.claims', '', true);
end $$;

-- The four calls. Each returns the new id or 'done'.
create function pg_temp.add_ct(cl text, label text, area text default 'other', ord integer default 0)
returns text language sql stable as $$
  select format('select public.add_client_task(%L, %L, %L, %L)::text', pg_temp.u(cl), label, area, ord)
$$;
create function pg_temp.retire_ct(task uuid) returns text language sql stable as $$
  select format('select ''done'' from public.retire_client_task(%L)', task)
$$;
create function pg_temp.add_vt(v text, label text, area text default 'other', ord integer default 0)
returns text language sql stable as $$
  select format('select public.add_visit_task(%L, %L, %L, %L)::text', pg_temp.u(v), label, area, ord)
$$;
create function pg_temp.withdraw_vt(task uuid) returns text language sql stable as $$
  select format('select ''done'' from public.withdraw_visit_task(%L)', task)
$$;

-- A usual task by its label; the copy of a task on a visit by its label.
create function pg_temp.ct(l text) returns uuid language sql stable as $$
  select t.id from public.client_tasks t where t.label = l
$$;
create function pg_temp.vt(v text, l text) returns uuid language sql stable as $$
  select x.id from public.visit_tasks x where x.visit_id = pg_temp.u(v) and x.label = l
$$;

-- The visits that hold a task with this label: all of them, or only those
-- where it is (or is not) withdrawn. 'vF, vR'.
create function pg_temp.on_visits(l text, only_withdrawn boolean default null) returns text
language sql stable as $$
  select coalesce(string_agg(n, ', ' order by n collate "C"), '')
    from unnest(array['vF', 'vR', 'vC', 'vO', 'vP', 'vL', 'v2']) n
    join public.visit_tasks x on x.visit_id = pg_temp.u(n) and x.label = l
   where only_withdrawn is null or (x.withdrawn_at is not null) = only_withdrawn
$$;

-- The details of the one audit event of an action about a subject.
create function pg_temp.details(act text, subject uuid) returns jsonb language sql stable as $$
  select e.details from public.audit_events e where e.action = act and e.subject_id = subject
$$;

-- How much there is: tasks, visit tasks, withdrawn or retired ones, events.
create function pg_temp.fingerprint() returns text language sql stable as $$
  select (select count(*) || '/' || count(retired_at) from public.client_tasks) || ' '
      || (select count(*) || '/' || count(withdrawn_at) from public.visit_tasks) || ' '
      || (select count(*) from public.audit_events)
$$;

-- ===== Fake data =====
-- Agency A: owner a > manager m > coordinators k, k2 and d (deactivated).
--   k > carer c1. Clients clA, clA2 (on hold) and clE (responsible k), clO (k2).
-- Visits of clA for c1, seen from now:
--   vF future; vR running, checked in; vC future, cancelled; vO checked out
--   before its planned end; vP past, no events; vL past its end, still
--   checked in. v2: future, for clA2.
-- Agency B: owner bo. ps is platform staff (no membership).
insert into auth.users (id, email)
select pg_temp.u(n), 'ctf.' || n || '@test.local'
  from unnest(array['a', 'm', 'k', 'k2', 'd', 'c1', 'bo', 'ps']) n;

insert into public.agencies (id, name, country_code, time_zone) values
  (pg_temp.u('agencyA'), 'Agency A', 'GB', 'Europe/London'),
  (pg_temp.u('agencyB'), 'Agency B', 'GB', 'Europe/London');

insert into private.platform_staff (user_id) values (pg_temp.u('ps'));

do $$
begin
  perform private.create_owner(pg_temp.u('agencyA'), pg_temp.u('a'), 'Owner A');
  perform pg_temp.do_as('a', format('select public.add_member(%L, %L, %L)',
    pg_temp.u('m'), 'registered_manager', 'Manager A'));
  perform pg_temp.do_as('m', format('select public.add_member(%L, %L, %L)',
    pg_temp.u('k'), 'coordinator', 'Coord A'));
  perform pg_temp.do_as('m', format('select public.add_member(%L, %L, %L)',
    pg_temp.u('k2'), 'coordinator', 'Coord Two A'));
  perform pg_temp.do_as('m', format('select public.add_member(%L, %L, %L)',
    pg_temp.u('d'), 'coordinator', 'Deact A'));
  perform pg_temp.do_as('k', format('select public.add_member(%L, %L, %L)',
    pg_temp.u('c1'), 'carer', 'Carer One A'));
  perform pg_temp.do_as('m', format('select public.deactivate_member(%L)', pg_temp.mid('d')));
  perform private.create_owner(pg_temp.u('agencyB'), pg_temp.u('bo'), 'Owner B');
end $$;

insert into public.clients
  (id, agency_id, display_name, date_of_birth, address_line1, town, postcode, status, responsible_member_id)
select pg_temp.u(x.n), pg_temp.u('agencyA'), 'Function Testclient ' || x.n, '1940-01-01',
       '1 Fake Street', 'Faketown', 'ZZ1 1ZZ', x.st, pg_temp.mid(x.resp)
  from (values ('clA', 'active', 'k'), ('clA2', 'on_hold', 'k'),
               ('clE', 'active', 'k'), ('clO', 'active', 'k2')) x(n, st, resp);

insert into public.visits
  (id, agency_id, client_id, assigned_member_id, planned_start, planned_end, created_by,
   cancelled_at, cancelled_by, cancel_reason)
select pg_temp.u(x.n), pg_temp.u('agencyA'), pg_temp.u(x.cl), pg_temp.mid('c1'),
       now() + x.s, now() + x.e, pg_temp.mid('k'),
       case when x.cancelled then now() end,
       case when x.cancelled then pg_temp.mid('k') end,
       case when x.cancelled then 'client_cancelled' end
  from (values
    ('vF', 'clA',  interval '1 day',       interval '1 day 1 hour', false),
    ('vR', 'clA',  interval '-30 minutes', interval '30 minutes',   false),
    ('vC', 'clA',  interval '1 day',       interval '1 day 1 hour', true),
    ('vO', 'clA',  interval '-30 minutes', interval '30 minutes',   false),
    ('vP', 'clA',  interval '-2 hours',    interval '-1 hour',      false),
    ('vL', 'clA',  interval '-2 hours',    interval '-10 minutes',  false),
    ('v2', 'clA2', interval '1 day',       interval '1 day 1 hour', false)) x(n, cl, s, e, cancelled);

insert into public.visit_events
  (id, agency_id, visit_id, membership_id, kind, occurred_at, location_unavailable)
select gen_random_uuid(), pg_temp.u('agencyA'), pg_temp.u(x.v), pg_temp.mid('c1'), x.kind, now(), true
  from (values ('vR', 'check_in'), ('vO', 'check_in'), ('vO', 'check_out'), ('vL', 'check_in')) x(v, kind);

-- Run every pending deferred check once now, so the tests below start clean.
set constraints all immediate;
set constraints all deferred;

-- ===== G01-G05: rights =====
create function pg_temp.the_functions() returns setof regprocedure language sql stable as $$
  select unnest(array['public.add_client_task(uuid,text,text,integer)', 'public.retire_client_task(uuid)',
                      'public.add_visit_task(uuid,text,text,integer)', 'public.withdraw_visit_task(uuid)',
                      'public.add_visit(uuid,uuid,timestamptz,timestamptz)'])::regprocedure
$$;
select ok((select bool_and(has_function_privilege('authenticated', f, 'execute')) from pg_temp.the_functions() f),
  'G01 signed-in users may call the four task functions and add_visit');
select ok((select bool_and(not has_function_privilege('anon', f, 'execute')) from pg_temp.the_functions() f),
  'G02 anon may call none of them');
select ok((select bool_and(p.prosecdef and 'search_path=""' = any (p.proconfig))
             from pg_proc p where p.oid in (select f::oid from pg_temp.the_functions() f)),
  'G03 all five are security definer with an empty search_path');
select is(
  (select string_agg(p.proname || ' ' || r, ', ')
     from pg_proc p cross join unnest(array['authenticated', 'anon']) r
    where p.pronamespace = 'private'::regnamespace
      and p.proname in ('lock_task_manager', 'lock_client_in_branch', 'assert_task_fields')
      and has_function_privilege(r, p.oid, 'execute')),
  null,
  'G04 nobody can call the three helpers through the API');
select is(
  (select count(*)::int from pg_proc p
    where p.pronamespace = 'private'::regnamespace
      and p.proname in ('lock_task_manager', 'lock_client_in_branch', 'assert_task_fields')),
  3,
  'G05 the three helpers exist (so G04 tests something)');

-- ===== A01-A12: add_client_task =====
select matches(pg_temp.as_user('k', pg_temp.add_ct('clA', '  Help with a shower ', 'personal_cleansing_dressing', 2)),
  '^ok:[0-9a-f-]{36}$',
  'A01 the responsible coordinator adds a usual task and gets its id');
select is(
  (select format('%s/%s/%s/%s', t.area, t.sort_order, t.created_by = pg_temp.mid('k'), t.retired_at is null)
     from public.client_tasks t
    where t.label = 'Help with a shower' and t.client_id = pg_temp.u('clA') and t.agency_id = pg_temp.u('agencyA')),
  'personal_cleansing_dressing/2/t/t',
  'A02 it is saved as given, with the outer spaces removed');
select is(pg_temp.on_visits('Help with a shower'), 'vF, vR',
  'A03 it reaches the future and the running visit; not the cancelled, checked-out or past ones, nor another client''s');
select is(
  (select string_agg(distinct format('%s/%s/%s/%s', x.area, x.sort_order, x.created_by = pg_temp.mid('k'),
                                     x.withdrawn_at is null), ', ')
     from public.visit_tasks x where x.source_task_id = pg_temp.ct('Help with a shower')),
  'personal_cleansing_dressing/2/t/t',
  'A04 the copies hold the same area and order, and who added them');
select is(pg_temp.details('client_task.added', pg_temp.ct('Help with a shower')),
  jsonb_build_object('client', pg_temp.u('clA'), 'area', 'personal_cleansing_dressing', 'visits', 2),
  'A05 the audit event holds exactly the client, the area and the number of visits');
select matches(pg_temp.as_user('m', pg_temp.add_ct('clA', 'Make lunch', 'eating_drinking', 1)), '^ok:',
  'A06 the manager above the responsible person may add a usual task');
select matches(pg_temp.as_user('a', pg_temp.add_ct('clA', 'Make tea', 'eating_drinking', 1)), '^ok:',
  'A07 the owner may add a usual task');
select matches(pg_temp.as_user('k', pg_temp.add_ct('clA2', 'Water the plants')), '^ok:',
  'A08 a client who is on hold may get a usual task');
select is(pg_temp.on_visits('Water the plants'), 'v2',
  'A09 which reaches only that client''s own visit');
select matches(pg_temp.as_user('k2', pg_temp.add_ct('clO', 'Read the post')), '^ok:',
  'A10 the other coordinator may add one for their own client');
select matches(pg_temp.as_user('m', pg_temp.add_ct('clO', 'Open the curtains')), '^ok:',
  'A11 the manager may act in every branch below them');
select is(pg_temp.details('client_task.added', pg_temp.ct('Read the post'))->>'visits', '0',
  'A12 a client without open visits: the event says 0 visits');

-- ===== C01-C16: tasks of one visit =====
select matches(pg_temp.as_user('k', pg_temp.add_vt('vF', ' Bring in the bins ', 'safe_environment', 5)),
  '^ok:[0-9a-f-]{36}$',
  'C01 the coordinator adds a task to one visit and gets its id');
select is(
  (select format('%s/%s/%s/%s', x.source_task_id is null, x.area, x.sort_order, x.created_by = pg_temp.mid('k'))
     from public.visit_tasks x where x.id = pg_temp.vt('vF', 'Bring in the bins')),
  't/safe_environment/5/t',
  'C02 it has no usual task behind it, and is saved as given');
select is(pg_temp.on_visits('Bring in the bins') || ' ' || coalesce(pg_temp.ct('Bring in the bins')::text, 'none'),
  'vF none',
  'C03 it is on that visit only, and not one of the client''s usual tasks');
select is(pg_temp.details('visit_task.added', pg_temp.vt('vF', 'Bring in the bins')),
  jsonb_build_object('visit', pg_temp.u('vF'), 'area', 'safe_environment'),
  'C04 the audit event holds exactly the visit and the area');
select matches(pg_temp.as_user('k', pg_temp.add_vt('vR', 'Find the glasses')), '^ok:',
  'C05 a task can be added while the carer is checked in');
select matches(pg_temp.as_user('m', pg_temp.add_vt('vL', 'Find the glasses')), '^ok:',
  'C06 and also when the visit runs past its planned end');
select is(pg_temp.as_user('k', pg_temp.add_vt('vC', 'Too late')), 'error:This visit is cancelled',
  'C07 not on a cancelled visit');
select is(pg_temp.as_user('k', pg_temp.add_vt('vO', 'Too late')), 'error:This visit has ended',
  'C08 not on a visit that is checked out');
select is(pg_temp.as_user('k', pg_temp.withdraw_vt(pg_temp.vt('vF', 'Bring in the bins'))), 'ok:done',
  'C09 the coordinator withdraws a task from one visit');
select is(
  (select format('%s/%s', x.withdrawn_at is not null, x.withdrawn_by = pg_temp.mid('k'))
     from public.visit_tasks x where x.id = pg_temp.vt('vF', 'Bring in the bins')),
  't/t',
  'C10 the row stays, with who withdrew it and when');
select is(pg_temp.details('visit_task.withdrawn', pg_temp.vt('vF', 'Bring in the bins')),
  jsonb_build_object('visit', pg_temp.u('vF'), 'area', 'safe_environment'),
  'C11 the audit event holds exactly the visit and the area');
select is(pg_temp.as_user('k', pg_temp.withdraw_vt(pg_temp.vt('vF', 'Bring in the bins'))),
  'error:This task is already withdrawn',
  'C12 a task is withdrawn once');
select is(pg_temp.as_user('m', pg_temp.withdraw_vt(pg_temp.vt('vF', 'Make lunch'))), 'ok:done',
  'C13 a copy of a usual task can be withdrawn from one visit');
select is(pg_temp.on_visits('Make lunch', false) || ' ' ||
    (select (t.retired_at is null)::text from public.client_tasks t where t.id = pg_temp.ct('Make lunch')),
  'vR true',
  'C14 the other visit and the usual task itself are not touched');

-- For the rest: the shower task is also on the visits it would have been on had
-- they been scheduled later, and the carer has answered it on the running one.
insert into public.visit_tasks (agency_id, visit_id, source_task_id, label, area, created_by)
select pg_temp.u('agencyA'), pg_temp.u(n), pg_temp.ct('Help with a shower'), 'Help with a shower',
       'personal_cleansing_dressing', pg_temp.mid('k')
  from unnest(array['vC', 'vO', 'vP', 'vL']) n;
insert into public.visit_task_results
  (id, agency_id, visit_id, visit_task_id, membership_id, outcome, reason, occurred_at)
values (gen_random_uuid(), pg_temp.u('agencyA'), pg_temp.u('vR'), pg_temp.vt('vR', 'Help with a shower'),
        pg_temp.mid('c1'), 'not_done', 'client_declined', now());

select is(pg_temp.as_user('k', pg_temp.withdraw_vt(pg_temp.vt('vR', 'Help with a shower'))),
  'error:This task already has an answer',
  'C15 an answered task cannot be withdrawn');
select is(pg_temp.as_user('k', pg_temp.withdraw_vt(pg_temp.vt('vC', 'Help with a shower')))
    || ' / ' || pg_temp.as_user('k', pg_temp.withdraw_vt(pg_temp.vt('vO', 'Help with a shower'))),
  'error:This visit is cancelled / error:This visit has ended',
  'C16 nor a task of a cancelled or checked-out visit');

-- ===== E01-E13: refusals (nothing changes) =====
create table pg_temp.before_refusals as select pg_temp.fingerprint() as f;

-- One valid call of each function on Agency A's client clA.
create table pg_temp.calls as
  select * from (values
    ('add_client_task',     pg_temp.add_ct('clA', 'Attack'),
     'error:You cannot change this client''s tasks'),
    ('retire_client_task',  pg_temp.retire_ct(pg_temp.ct('Make tea')),
     'error:You cannot change this task'),
    ('add_visit_task',      pg_temp.add_vt('vF', 'Attack'),
     'error:You cannot change this visit'),
    ('withdraw_visit_task', pg_temp.withdraw_vt(pg_temp.vt('vF', 'Make tea')),
     'error:You cannot change this task')) c(fn, q, outside);

select is((select string_agg(fn, ', ') from pg_temp.calls
            where pg_temp.as_user('c1', q) <> 'error:Your role cannot change care tasks'), null,
  'E01 a carer is refused by all four, also for their own visit');
select is((select string_agg(fn, ', ') from pg_temp.calls where pg_temp.as_user('k2', q) <> outside), null,
  'E02 a coordinator of another branch is refused by all four');
select is((select string_agg(fn, ', ') from pg_temp.calls where pg_temp.as_user('bo', q) <> outside), null,
  'E03 another agency''s owner gets the same words');
select is((select string_agg(fn, ', ') from pg_temp.calls
            where pg_temp.as_user('d', q) <> 'error:Your access changed while this request was running'), null,
  'E04 a deactivated coordinator is refused by all four');
select is((select string_agg(fn, ', ') from pg_temp.calls
            where pg_temp.as_user('ps', q) <> 'error:You are not a member of an agency'), null,
  'E05 platform staff are refused by all four');
select is((select string_agg(fn, ', ') from pg_temp.calls
            where pg_temp.q_as('authenticated', null, q) <> 'error:You must be signed in to change care tasks'), null,
  'E06 nobody signed in: refused by all four');
select is((select string_agg(fn, ', ') from pg_temp.calls
            where pg_temp.q_as('anon', null, q) not like 'error:permission denied for function %'), null,
  'E07 anon cannot call any of them');
select is(
  concat_ws(' / ', pg_temp.as_user('k', pg_temp.add_ct('nobody', 'Attack')),
                   pg_temp.as_user('k', pg_temp.retire_ct(pg_temp.u('nothing'))),
                   pg_temp.as_user('k', pg_temp.add_vt('nothing', 'Attack')),
                   pg_temp.as_user('k', pg_temp.withdraw_vt(pg_temp.u('nothing')))),
  (select string_agg(outside, ' / ') from pg_temp.calls),
  'E08 an unknown id gets the same words as one outside your branch');
-- The field rules, for both functions that take a label.
select is((select string_agg(coalesce(l, 'null'), ', ') from unnest(array[null, '', '   ']) l
            where pg_temp.as_user('k', pg_temp.add_ct('clA', l)) <> 'error:A task needs a description'
               or pg_temp.as_user('k', pg_temp.add_vt('vF', l)) <> 'error:A task needs a description'), null,
  'E09 a missing or blank label is refused');
select is(pg_temp.as_user('k', pg_temp.add_ct('clA', repeat('x', 201)))
    || ' / ' || pg_temp.as_user('k', pg_temp.add_vt('vF', repeat('x', 201))),
  'error:A task can be at most 200 characters long / error:A task can be at most 200 characters long',
  'E10 a label of 201 characters is refused');
select is((select string_agg(coalesce(ar, 'null'), ', ') from unnest(array[null, 'gardening']) ar
            where pg_temp.as_user('k', pg_temp.add_ct('clA', 'Attack', ar)) <> 'error:Unknown care area'
               or pg_temp.as_user('k', pg_temp.add_vt('vF', 'Attack', ar)) <> 'error:Unknown care area'), null,
  'E11 a missing or unknown area is refused');
select is((select string_agg(coalesce(o::text, 'null'), ', ') from unnest(array[null, -1]) o
            where pg_temp.as_user('k', pg_temp.add_ct('clA', 'Attack', 'other', o)) <> 'error:The order must be 0 or more'
               or pg_temp.as_user('k', pg_temp.add_vt('vF', 'Attack', 'other', o)) <> 'error:The order must be 0 or more'), null,
  'E12 a missing or negative order is refused');
select is(pg_temp.fingerprint(), (select f from pg_temp.before_refusals),
  'E13 the refused calls changed nothing and wrote no audit event');

-- ===== B01-B08: retire_client_task =====
select is(pg_temp.as_user('k', pg_temp.retire_ct(pg_temp.ct('Help with a shower'))), 'ok:done',
  'B01 the responsible coordinator retires a usual task');
select is(
  (select format('%s/%s', t.retired_at is not null, t.retired_by = pg_temp.mid('k'))
     from public.client_tasks t where t.id = pg_temp.ct('Help with a shower')),
  't/t',
  'B02 the row stays, with who retired it and when');
select is(pg_temp.on_visits('Help with a shower', true), 'vF',
  'B03 it is withdrawn from the open visit only: not where it was answered, nor from cancelled, '
  'checked-out or past visits');
select is(pg_temp.details('client_task.retired', pg_temp.ct('Help with a shower')),
  jsonb_build_object('client', pg_temp.u('clA'), 'area', 'personal_cleansing_dressing', 'visits', 1),
  'B04 the audit event holds exactly the client, the area and the number of visits');
select is(pg_temp.as_user('k', pg_temp.retire_ct(pg_temp.ct('Help with a shower'))),
  'error:This task is already retired',
  'B05 a usual task is retired once');
select is(pg_temp.on_visits('Make tea', false), 'vF, vR',
  'B06 the client''s other tasks are not touched');
select is(pg_temp.as_user('a', pg_temp.retire_ct(pg_temp.ct('Make lunch'))), 'ok:done',
  'B07 the owner may retire a usual task too');
select is(
  (pg_temp.details('client_task.retired', pg_temp.ct('Make lunch'))->>'visits') || ' ' ||
  (select (x.withdrawn_by = pg_temp.mid('m'))::text from public.visit_tasks x
    where x.id = pg_temp.vt('vF', 'Make lunch')),
  '1 true',
  'B08 a copy that was already withdrawn keeps who did that, and is not counted again');

-- ===== D01-D05: add_visit copies the usual tasks =====
-- clA now has one active usual task (Make tea); add two more.
select is(
  left(pg_temp.as_user('k', pg_temp.add_ct('clA', 'Change the bed', 'sleeping', 3)), 3) || ' ' ||
  left(pg_temp.as_user('k', pg_temp.add_ct('clA', 'Lock the back door', 'safe_environment', 9)), 3),
  'ok: ok:',
  'D01 two more usual tasks are added');
create table pg_temp.new_visits as
  select x.cl, substr(pg_temp.as_user('k', format(
           'select public.add_visit(%L, %L, now() + interval ''2 days'', now() + interval ''2 days 1 hour'')::text',
           pg_temp.u(x.cl), pg_temp.mid('c1'))), 4)::uuid as id
    from (values ('clA'), ('clE')) x(cl);
select is(
  (select string_agg(format('%s/%s/%s', x.label, x.area, x.sort_order), ', ' order by x.sort_order)
     from public.visit_tasks x
    where x.visit_id = (select id from pg_temp.new_visits where cl = 'clA')),
  'Make tea/eating_drinking/1, Change the bed/sleeping/3, Lock the back door/safe_environment/9',
  'D02 a new visit gets the active usual tasks with their area and order, and no retired one');
select is(
  (select count(*)::int from public.visit_tasks x
     join public.client_tasks t on t.id = x.source_task_id and t.label = x.label
    where x.visit_id = (select id from pg_temp.new_visits where cl = 'clA')
      and x.created_by = pg_temp.mid('k') and x.withdrawn_at is null),
  3,
  'D03 each copy points at its usual task and says who scheduled the visit');
select is(
  (select count(*)::int from public.visits v
     left join public.visit_tasks x on x.visit_id = v.id
    where v.id = (select id from pg_temp.new_visits where cl = 'clE') and x.id is null),
  1,
  'D04 a client without usual tasks: the visit is made, with no tasks');
select is(pg_temp.details('visit.added', (select id from pg_temp.new_visits where cl = 'clA')),
  jsonb_build_object('client', pg_temp.u('clA'), 'assigned', pg_temp.mid('c1')),
  'D05 the visit.added event is unchanged');

-- ===== K01-K03: the audit log =====
select is(
  (select string_agg(s.line, ' ' order by s.line collate "C") from (
     select distinct e.action || '(' ||
            (select string_agg(j, ',' order by j collate "C") from jsonb_object_keys(e.details) j) || ')' as line
       from public.audit_events e
      where e.agency_id = pg_temp.u('agencyA') and e.subject_type in ('client_task', 'visit_task')) s),
  'client_task.added(area,client,visits) client_task.retired(area,client,visits) '
  'visit_task.added(area,visit) visit_task.withdrawn(area,visit)',
  'K01 the four actions have exactly these keys');
select is(
  (select count(*)::int from public.audit_events e
    where e.agency_id = pg_temp.u('agencyA') and e.subject_type in ('client_task', 'visit_task')
      and (e.source <> 'app' or e.actor_membership_id is null)),
  0,
  'K02 every one of them names the person who did it');
select is(
  (select string_agg(distinct x.label, ', ')
     from public.audit_events e
     cross join (select label from public.client_tasks union select label from public.visit_tasks) x
    where position(x.label in e.details::text) > 0),
  null,
  'K03 no audit event holds the label of any task');

select * from finish();
rollback;
