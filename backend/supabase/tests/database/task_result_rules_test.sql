-- Task 18: cancelling and erasing with care tasks (migration 33): a visit with
-- a task result cannot be cancelled, erase_client removes a client's tasks and
-- results and empties the held ones, and the upload door is open.
-- Rules: backend/docs/care-tasks.md and backend/docs/clients.md.
-- Fake data only. Everything rolls back.
begin;
create extension if not exists pgtap with schema extensions;
select plan(29);

-- ===== Temporary helpers (they disappear when the test ends) =====
-- Fake, deterministic ids from a short name.
create function pg_temp.u(n text) returns uuid language sql immutable as $$
  select md5('kharis-trr-' || n)::uuid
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

-- For fixtures: run something as a user and fail loudly unless the answer
-- starts as expected.
create function pg_temp.must(n text, q text, expected text) returns void language plpgsql as $$
declare got text := pg_temp.as_user(n, q);
begin
  if got not like expected || '%' then
    raise exception 'fixture: got %, expected %', got, expected;
  end if;
end $$;

-- The task with this label on a visit.
create function pg_temp.vt(vis text, l text) returns uuid language sql stable as $$
  select x.id from public.visit_tasks x where x.visit_id = pg_temp.u(vis) and x.label = l
$$;

-- The call a phone makes: a result for one task (by its id) of a visit.
create function pg_temp.res(actor text, res text, vis text, task uuid, outcome text default 'done',
                            reason text default null, corrects text default null)
returns text language sql stable as $$
  select format(
    'select concat_ws(''/'', x->>''outcome'', x->>''reason_code'') '
    'from public.submit_task_result(%L, %L, %L, %L, %L, %L, %L, %L, now()) x',
    pg_temp.u(res), pg_temp.u('agencyA'), pg_temp.mid(actor), pg_temp.u(vis), task,
    outcome, reason, pg_temp.u(corrects))
$$;

create function pg_temp.hid(res text) returns uuid language sql stable as $$
  select h.id from public.held_records h
   where h.target_table = 'visit_task_results' and h.record_id = pg_temp.u(res)
$$;

create function pg_temp.acc(res text) returns text language sql stable as $$
  select format('select ''done'' from public.accept_held_record(%L)', pg_temp.hid(res))
$$;

create function pg_temp.cancel(who text, vis text) returns text language sql as $$
  select pg_temp.as_user(who,
    format('select ''done'' from public.cancel_visit(%L, %L)', pg_temp.u(vis), 'client_cancelled'))
$$;

create function pg_temp.erase(cl text) returns text language sql as $$
  select pg_temp.q_as('service_role', null,
    format('select ''done'' from private.erase_client(%L, %L)', pg_temp.u(cl), 'ERASE-TEST-033'))
$$;

-- What is left of client clX: 'visits/usual tasks/visit tasks/results'.
create function pg_temp.left_of_x() returns text language sql stable as $$
  select concat_ws('/',
    (select count(*) from public.visits v where v.id in (pg_temp.u('x1'), pg_temp.u('x2'))),
    (select count(*) from public.client_tasks t where t.client_id = pg_temp.u('clX')),
    (select count(*) from public.visit_tasks x where x.visit_id in (pg_temp.u('x1'), pg_temp.u('x2'))),
    (select count(*) from public.visit_task_results r where r.visit_id in (pg_temp.u('x1'), pg_temp.u('x2'))))
$$;

-- In how many rows, anywhere, words about client clX are found. Every label
-- and note about clX holds the word "secret".
create function pg_temp.traces() returns int language sql stable as $$
  select count(*)::int from (
    select to_jsonb(t)::text as row_ from public.client_tasks t
    union all select to_jsonb(x)::text from public.visit_tasks x
    union all select to_jsonb(r)::text from public.visit_task_results r
    union all select to_jsonb(h)::text from public.held_records h
    union all select to_jsonb(e)::text from public.audit_events e) s
   where s.row_ like '%secret%'
$$;

-- Everything about tasks that belongs to the other client, clA.
create function pg_temp.all_of_a() returns jsonb language sql stable as $$
  select jsonb_agg(s.row_ order by s.row_::text) from (
    select to_jsonb(t) as row_ from public.client_tasks t where t.client_id = pg_temp.u('clA')
    union all
    select to_jsonb(x) from public.visit_tasks x
      join public.visits v on v.id = x.visit_id where v.client_id = pg_temp.u('clA')
    union all
    select to_jsonb(r) from public.visit_task_results r
      join public.visits v on v.id = r.visit_id where v.client_id = pg_temp.u('clA')
    union all
    select to_jsonb(h) from public.held_records h where h.client_id = pg_temp.u('clA')) s
$$;

-- ===== Fake data =====
-- Agency A: owner a > manager m > coordinators k and k2; k manages carers c1
-- and c2. Clients clA and clX (responsible k). All visits are tomorrow:
--   clA: vDone, vNot, vNone, vCx (cancelled) for c1; vHeld for c2.
--   clX: x1 for c1; x2 for c2.
insert into auth.users (id, email)
select pg_temp.u(n), 'trr.' || n || '@test.local'
  from unnest(array['a', 'm', 'k', 'k2', 'c1', 'c2']) n;

insert into public.agencies (id, name, country_code, time_zone) values
  (pg_temp.u('agencyA'), 'Agency A', 'GB', 'Europe/London');

do $$
declare r record;
begin
  perform private.create_owner(pg_temp.u('agencyA'), pg_temp.u('a'), 'Owner A');
  for r in
    select * from (values
      (1, 'a', 'm',  'registered_manager', 'Manager A'),
      (2, 'm', 'k',  'coordinator',        'Coord A'),
      (3, 'm', 'k2', 'coordinator',        'Coord A Two'),
      (4, 'k', 'c1', 'carer',              'Carer One A'),
      (5, 'k', 'c2', 'carer',              'Carer Two A')) t(n, actor, who, app_role, full_name)
     order by t.n
  loop
    perform pg_temp.must(r.actor, format('select ''done'' from public.add_member(%L, %L, %L)',
      pg_temp.u(r.who), r.app_role, r.full_name), 'ok:');
  end loop;
end $$;

insert into public.clients
  (id, agency_id, display_name, date_of_birth, address_line1, town, postcode, responsible_member_id)
select pg_temp.u(n), pg_temp.u('agencyA'), 'Rules Testclient ' || n, '1940-01-01',
       '1 Fake Street', 'Faketown', 'ZZ1 1ZZ', pg_temp.mid('k')
  from unnest(array['clA', 'clX']) n;

insert into public.visits
  (id, agency_id, client_id, assigned_member_id, planned_start, planned_end, created_by)
select pg_temp.u(x.vis), pg_temp.u('agencyA'), pg_temp.u(x.cl), pg_temp.mid(x.who),
       now() + interval '1 day', now() + interval '1 day 1 hour', pg_temp.mid('k')
  from (values ('vDone', 'clA', 'c1'), ('vNot', 'clA', 'c1'), ('vNone', 'clA', 'c1'),
               ('vCx', 'clA', 'c1'), ('vHeld', 'clA', 'c2'),
               ('x1', 'clX', 'c1'), ('x2', 'clX', 'c2')) x(vis, cl, who);

do $$
declare
  add_ct text := 'select public.add_client_task(%L, %L, %L, 0)::text';
begin
  -- The usual tasks also reach the visits above, because those are tomorrow.
  perform pg_temp.must('k', format(add_ct, pg_temp.u('clA'), 'Make tea', 'eating_drinking'), 'ok:');
  perform pg_temp.must('k', format(add_ct, pg_temp.u('clX'), 'Shower, secret', 'personal_cleansing_dressing'), 'ok:');
  perform pg_temp.must('k', format(add_ct, pg_temp.u('clX'), 'Lunch, secret', 'eating_drinking'), 'ok:');
  perform pg_temp.must('k', format('select public.add_visit_task(%L, %L, %L, 0)::text',
    pg_temp.u('x1'), 'Bins, secret', 'other'), 'ok:');
  -- Retired, so withdrawn from both visits of clX.
  perform pg_temp.must('k', format('select ''done'' from public.retire_client_task(%L)',
    (select t.id from public.client_tasks t where t.label = 'Lunch, secret')), 'ok:done');

  -- Client clA: two filed, one filed on a cancelled visit, two held.
  perform pg_temp.must('c1', pg_temp.res('c1', 'a-done', 'vDone', pg_temp.vt('vDone', 'Make tea')), 'ok:stored');
  perform pg_temp.must('c1', pg_temp.res('c1', 'a-not', 'vNot', pg_temp.vt('vNot', 'Make tea'),
    'not_done', 'client_unavailable'), 'ok:stored');
  if pg_temp.cancel('k', 'vCx') <> 'ok:done' then raise exception 'fixture: vCx was not cancelled'; end if;
  perform pg_temp.must('c1', pg_temp.res('c1', 'a-cx', 'vCx', pg_temp.vt('vCx', 'Make tea')), 'ok:stored');
  perform pg_temp.must('c1', pg_temp.res('c1', 'a-held', 'vHeld', pg_temp.vt('vHeld', 'Make tea')),
    'ok:held/visit_not_assigned');
  perform pg_temp.must('c1', pg_temp.res('c1', 'a-wait', 'vHeld', pg_temp.vt('vHeld', 'Make tea')),
    'ok:held/visit_not_assigned');

  -- Client clX: a result and its correction, one filed from the shelf, one
  -- dismissed with a note, one still held.
  perform pg_temp.must('c1', pg_temp.res('c1', 'x-first', 'x1', pg_temp.vt('x1', 'Shower, secret')), 'ok:stored');
  perform pg_temp.must('c1', pg_temp.res('c1', 'x-fix', 'x1', pg_temp.vt('x1', 'Shower, secret'),
    'not_done', 'client_declined', 'x-first'), 'ok:stored');
  perform pg_temp.must('c1', pg_temp.res('c1', 'x-acc', 'x2', pg_temp.vt('x2', 'Shower, secret')),
    'ok:held/visit_not_assigned');
  perform pg_temp.must('k', pg_temp.acc('x-acc'), 'ok:done');
  perform pg_temp.must('c1', pg_temp.res('c1', 'x-dis', 'x2', pg_temp.vt('x2', 'Shower, secret')),
    'ok:held/visit_not_assigned');
  perform pg_temp.must('k', format('select ''done'' from public.dismiss_held_record(%L, %L, %L)',
    pg_temp.hid('x-dis'), 'other', 'Words about the client, secret'), 'ok:done');
  perform pg_temp.must('c1', pg_temp.res('c1', 'x-wait', 'x2', pg_temp.vt('x2', 'Shower, secret')),
    'ok:held/visit_not_assigned');
end $$;

-- Run every pending deferred check once now, so the tests below start clean.
set constraints all immediate;
set constraints all deferred;

-- ===== C01-C10: cancelling =====
select is(pg_temp.cancel('k', 'vDone'), 'error:This visit has already started',
  'C01 a visit with a "done" cannot be cancelled');
select is(pg_temp.cancel('k', 'vNot'), 'error:This visit has already started',
  'C02 nor can a visit with only a "not done"');
select is(
  (select count(*)::int from public.visits v
    where v.id in (pg_temp.u('vDone'), pg_temp.u('vNot')) and v.cancelled_at is null),
  2,
  'C03 both visits are unchanged');
select is(
  (select count(*)::int from public.audit_events e
    where e.action = 'visit.cancelled' and e.subject_id in (pg_temp.u('vDone'), pg_temp.u('vNot'))),
  0,
  'C04 and no audit event is written');
select is(pg_temp.cancel('c1', 'vDone'), 'error:You cannot change this visit',
  'C05 a carer gets the same refusal as before');
select is(pg_temp.cancel('k2', 'vDone'), 'error:You cannot change this visit',
  'C06 so does a coordinator of another branch (they do not learn that it started)');
select is(pg_temp.cancel('k', 'vCx'), 'error:This visit is already cancelled',
  'C07 a cancelled visit with a result still says it is cancelled');
select is(pg_temp.cancel('k', 'vNone'), 'ok:done',
  'C08 a visit with tasks but no results can still be cancelled');
select is(pg_temp.cancel('k', 'vHeld'), 'ok:done',
  'C09 so can a visit whose only results are on the held shelf');
select is(pg_temp.as_user('k', pg_temp.acc('a-held')), 'ok:done',
  'C10 and such a result can still be accepted afterwards');

-- ===== E01-E11: erasing =====
select is(pg_temp.erase('clX'), 'error:Only a discharged client can be erased',
  'E01 a client who is not discharged cannot be erased');
select is(pg_temp.left_of_x(), '2/2/5/3',
  'E02 and keeps 2 visits, 2 usual tasks, 5 visit tasks and 3 results');
select is(pg_temp.traces(), 8,
  'E03 before the erasure words about the client are in 8 rows (7 tasks, 1 dismiss note)');

do $$
begin
  perform pg_temp.must('k', format('select ''done'' from public.set_client_status(%L, %L)',
    pg_temp.u('clX'), 'discharged'), 'ok:done');
end $$;
create table pg_temp.kept as select pg_temp.all_of_a() as rows_;

select is(pg_temp.erase('clX'), 'ok:done',
  'E04 an operator erases a discharged client who has tasks and results');
select is(pg_temp.left_of_x(), '0/0/0/0',
  'E05 the visits, the usual tasks, the visit tasks and the results are gone');
select is(
  (select count(*)::int from public.held_records h
    where h.id in (pg_temp.hid('x-acc'), pg_temp.hid('x-dis'), pg_temp.hid('x-wait'))
      and h.payload is null and h.client_id is null and h.dismiss_note is null),
  3,
  'E06 the 3 held records stay, without content, client and note');
select is(
  (select string_agg(h.reason_code || '/' || h.status, ', ' order by h.status)
     from public.held_records h
    where h.id in (pg_temp.hid('x-acc'), pg_temp.hid('x-dis'), pg_temp.hid('x-wait'))),
  'visit_not_assigned/accepted, visit_not_assigned/dismissed, visit_not_assigned/held',
  'E07 and keep their codes and decisions');
select is(pg_temp.traces(), 0,
  'E08 no words about the client are left: not in tasks, results, held records or the audit log');
select is(pg_temp.all_of_a(), (select rows_ from pg_temp.kept),
  'E09 the other client''s tasks, results and held record are untouched');
select is(
  (select count(*)::int from public.clients c where c.id = pg_temp.u('clX')) || ' ' ||
  (select count(*)::int from public.audit_events e
    where e.action = 'client.erased' and e.subject_id = pg_temp.u('clX')),
  '0 1',
  'E10 the client is gone, with one client.erased event');
create function pg_temp.del(tbl text) returns text language plpgsql as $$
begin
  execute format('delete from public.%I', tbl);
  return 'deleted';
exception when others then
  return sqlerrm;
end $$;
select is(
  pg_temp.del('visit_task_results') || ' / ' || pg_temp.del('visit_tasks') || ' / ' || pg_temp.del('client_tasks'),
  'Task results cannot be changed or deleted / Visit tasks cannot be deleted / Client tasks cannot be deleted',
  'E11 after the erasure nothing else can be deleted');

-- ===== L01-L04: a phone that sends late, after the erasure =====
select is(pg_temp.as_user('c1', pg_temp.res('c1', 'x-late', 'x1', pg_temp.u('gone'))),
  'ok:held/visit_not_assigned',
  'L01 a new result for an erased visit is held');
select is(pg_temp.as_user('c1', pg_temp.res('c1', 'x-first', 'x1', pg_temp.u('gone'))),
  'ok:held/visit_not_assigned',
  'L02 and so is one that was filed, erased, and sent again');
select is(pg_temp.as_user('c1', pg_temp.res('c1', 'x-wait', 'x2', pg_temp.u('gone'))),
  'ok:already_held/visit_not_assigned',
  'L03 one that was on the shelf is already held');
select is(
  (select count(*)::int from public.held_records h
    where h.id in (pg_temp.hid('x-late'), pg_temp.hid('x-first'))
      and h.client_id is null and h.payload->>'visit_id' = pg_temp.u('x1')::text),
  2,
  'L04 the two new held records have no client');

-- ===== G01-G04: rights =====
select ok(has_function_privilege('authenticated',
      'public.submit_task_result(uuid,uuid,uuid,uuid,uuid,text,text,uuid,timestamptz)', 'execute')
    and not has_function_privilege('anon',
      'public.submit_task_result(uuid,uuid,uuid,uuid,uuid,text,text,uuid,timestamptz)', 'execute'),
  'G01 the upload door is open, for signed-in users only');
select ok(has_function_privilege('authenticated', 'public.cancel_visit(uuid, text)', 'execute')
          and not has_function_privilege('anon', 'public.cancel_visit(uuid, text)', 'execute'),
  'G02 cancel_visit is still for signed-in users only');
select ok(has_function_privilege('service_role', 'private.erase_client(uuid, text)', 'execute')
          and not has_function_privilege('authenticated', 'private.erase_client(uuid, text)', 'execute')
          and not has_function_privilege('anon', 'private.erase_client(uuid, text)', 'execute'),
  'G03 erase_client is still for the service role only');
select is(
  (select count(*)::int from pg_proc p
    where p.oid in ('public.cancel_visit(uuid, text)'::regprocedure,
                    'private.erase_client(uuid, text)'::regprocedure)
      and p.prosecdef and 'search_path=""' = any(p.proconfig)),
  2,
  'G04 both are still security definer with an empty search_path');

select * from finish();
rollback;
