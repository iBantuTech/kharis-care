-- Task 18: the upload door for task results and the held shelf (migration 32):
-- what is stored, what is held and why, what is refused, corrections, accept
-- and dismiss, and who may decide.
-- Rules: backend/docs/care-tasks.md and backend/docs/held-records.md.
-- Fake data only. Everything rolls back.
begin;
create extension if not exists pgtap with schema extensions;
select plan(69);

-- The door is opened by migration 33; this keeps the test independent of it.
grant execute on function public.submit_task_result(uuid, uuid, uuid, uuid, uuid, text, text, uuid, timestamptz)
  to authenticated;

-- ===== Temporary helpers (they disappear when the test ends) =====
-- Fake, deterministic ids from a short name.
create function pg_temp.u(n text) returns uuid language sql immutable as $$
  select md5('kharis-tru-' || n)::uuid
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

-- What a phone sends: "done" for one task of a visit, with some values changed.
create function pg_temp.sent(actor text, res text, vis text, task text default 't1', ch jsonb default '{}')
returns jsonb language sql stable as $$
  select jsonb_build_object(
    'id', pg_temp.u(res),
    'agency_id', (select m.agency_id from public.memberships m where m.user_id = pg_temp.u(actor)),
    'membership_id', pg_temp.mid(actor), 'visit_id', pg_temp.u(vis),
    'visit_task_id', pg_temp.u(vis || '.' || task),
    'outcome', 'done', 'reason', null, 'corrects', null,
    'occurred_at', '2027-01-10 09:10:00+00'::timestamptz) || ch
$$;

-- Send a result as a signed-in user: 'ok:<outcome>[/<reason>]' or 'error:<message>'.
create function pg_temp.sub(actor text, res text, vis text, task text default 't1',
                            ch jsonb default '{}', r text default 'authenticated')
returns text language sql as $$
  select pg_temp.q_as(r, pg_temp.u(actor), format(
    'select concat_ws(''/'', x->>''outcome'', x->>''reason_code'') '
    'from public.submit_task_result(%L, %L, %L, %L, %L, %L, %L, %L, %L) x',
    p->>'id', p->>'agency_id', p->>'membership_id', p->>'visit_id', p->>'visit_task_id',
    p->>'outcome', p->>'reason', p->>'corrects', p->>'occurred_at'))
    from pg_temp.sent(actor, res, vis, task, ch) p
$$;

-- The changes that make it "not done".
create function pg_temp.nd(why text) returns jsonb language sql immutable as $$
  select jsonb_build_object('outcome', 'not_done', 'reason', why)
$$;

-- How many results with this id were filed, and how many are on the shelf.
create function pg_temp.filed(res text) returns int language sql stable as $$
  select count(*)::int from public.visit_task_results r where r.id = pg_temp.u(res)
$$;
create function pg_temp.shelved(res text) returns int language sql stable as $$
  select count(*)::int from public.held_records h
   where h.target_table = 'visit_task_results' and h.record_id = pg_temp.u(res)
$$;
create function pg_temp.hid(res text) returns uuid language sql stable as $$
  select h.id from public.held_records h
   where h.target_table = 'visit_task_results' and h.record_id = pg_temp.u(res)
$$;

-- The two decisions as a signed-in user: 'ok:done' or 'error:<message>'.
create function pg_temp.acc(who text, res text) returns text language sql as $$
  select pg_temp.q_as('authenticated', pg_temp.u(who),
    format('select ''done'' from public.accept_held_record(%L)', pg_temp.hid(res)))
$$;
create function pg_temp.dis(who text, res text) returns text language sql as $$
  select pg_temp.q_as('authenticated', pg_temp.u(who),
    format('select ''done'' from public.dismiss_held_record(%L, %L)', pg_temp.hid(res), 'entered_elsewhere'))
$$;

-- Put a result on the shelf by hand, received a day ago (operator path).
create function pg_temp.shelve(actor text, res text, vis text, cl text, task text default 't1', ch jsonb default '{}')
returns void language sql as $$
  insert into public.held_records
    (agency_id, membership_id, target_table, record_id, payload, client_id, reason_code, received_at)
  values
    (pg_temp.u('agencyA'), pg_temp.mid(actor), 'visit_task_results', pg_temp.u(res),
     pg_temp.sent(actor, res, vis, task, ch), pg_temp.u(cl), 'author_not_active', now() - interval '1 day')
$$;

-- The current answer for a task (the rule in care-tasks.md): leave out what
-- another result corrects, then the newest. 'outcome/reason'.
create function pg_temp.current_answer(vis text, task text) returns text language sql stable as $$
  select concat_ws('/', r.outcome, r.reason)
    from public.visit_task_results r
   where r.visit_task_id = pg_temp.u(vis || '.' || task)
     and not exists (select 1 from public.visit_task_results c where c.corrects = r.id)
   order by r.occurred_at desc, r.received_at desc, r.id desc
   limit 1
$$;

-- ===== Fake data =====
-- Agency A: owner a > manager m > coordinators k and k2.
--   k manages carers c1, c2 and cd (deactivated); k2 manages carer c3.
--   Clients clA (responsible k) and clA3 (responsible k2).
--   Visits to clA: c1v1 and c1vx (cancelled) for c1; c2v1 for c2; cdv1 for cd;
--   kv1 for coordinator k. Visit to clA3: c3v1 for c3.
-- Agency B: owner bo > carer bc. Client clB, visit bv1.
-- Agency C: owner co > carer cc. Client clC, visit cv1. Then contained.
-- Every visit has the tasks t1 and t2; c1v1 also has tw, withdrawn.
-- ps is platform staff (no membership).
insert into auth.users (id, email)
select pg_temp.u(n), 'tru.' || n || '@test.local'
  from unnest(array['a', 'm', 'k', 'k2', 'c1', 'c2', 'c3', 'cd', 'bo', 'bc', 'co', 'cc', 'ps']) n;

insert into public.agencies (id, name, country_code, time_zone) values
  (pg_temp.u('agencyA'), 'Agency A', 'GB', 'Europe/London'),
  (pg_temp.u('agencyB'), 'Agency B', 'GB', 'Europe/London'),
  (pg_temp.u('agencyC'), 'Agency C', 'GB', 'Europe/London');

insert into private.platform_staff (user_id) values (pg_temp.u('ps'));

do $$
declare r record;
begin
  perform private.create_owner(pg_temp.u('agencyA'), pg_temp.u('a'), 'Owner A');
  perform private.create_owner(pg_temp.u('agencyB'), pg_temp.u('bo'), 'Owner B');
  perform private.create_owner(pg_temp.u('agencyC'), pg_temp.u('co'), 'Owner C');
  for r in
    select * from (values
      (1, 'a',  'm',  'registered_manager', 'Manager A'),
      (2, 'm',  'k',  'coordinator',        'Coord A'),
      (3, 'm',  'k2', 'coordinator',        'Coord A Two'),
      (4, 'k',  'c1', 'carer',              'Carer One A'),
      (5, 'k',  'c2', 'carer',              'Carer Two A'),
      (6, 'k2', 'c3', 'carer',              'Carer Three A'),
      (7, 'k',  'cd', 'carer',              'Carer Gone A'),
      (8, 'bo', 'bc', 'carer',              'Carer B'),
      (9, 'co', 'cc', 'carer',              'Carer C')) t(n, actor, who, app_role, full_name)
     order by t.n
  loop
    perform pg_temp.do_as(r.actor, format('select public.add_member(%L, %L, %L)',
      pg_temp.u(r.who), r.app_role, r.full_name));
  end loop;
end $$;

insert into public.clients
  (id, agency_id, display_name, date_of_birth, address_line1, town, postcode, responsible_member_id)
select pg_temp.u(x.n), pg_temp.u(x.ag), 'Result Testclient ' || x.n, '1940-01-01',
       '1 Fake Street', 'Faketown', 'ZZ1 1ZZ', pg_temp.mid(x.resp)
  from (values ('clA', 'agencyA', 'k'), ('clA3', 'agencyA', 'k2'),
               ('clB', 'agencyB', 'bo'), ('clC', 'agencyC', 'co')) x(n, ag, resp);

create table pg_temp.plan_of as
  select * from (values
    ('c1v1', 'clA',  'c1', false), ('c1vx', 'clA', 'c1', true), ('c2v1', 'clA', 'c2', false),
    ('cdv1', 'clA',  'cd', false), ('kv1',  'clA', 'k',  false), ('c3v1', 'clA3', 'c3', false),
    ('bv1',  'clB',  'bc', false), ('cv1',  'clC', 'cc', false)) x(vis, cl, who, cancelled);

insert into public.visits
  (id, agency_id, client_id, assigned_member_id, planned_start, planned_end, created_by,
   cancelled_at, cancelled_by, cancel_reason)
select pg_temp.u(x.vis), c.agency_id, c.id, pg_temp.mid(x.who),
       '2027-01-10 09:00+00', '2027-01-10 10:00+00', c.responsible_member_id,
       case when x.cancelled then now() end,
       case when x.cancelled then c.responsible_member_id end,
       case when x.cancelled then 'client_cancelled' end
  from pg_temp.plan_of x join public.clients c on c.id = pg_temp.u(x.cl);

insert into public.visit_tasks (id, agency_id, visit_id, label, area, created_by, withdrawn_at, withdrawn_by)
select pg_temp.u(x.vis || '.' || t), v.agency_id, v.id, 'Fake task ' || t, 'other', v.created_by,
       case when t = 'tw' then now() end, case when t = 'tw' then v.created_by end
  from pg_temp.plan_of x
  join public.visits v on v.id = pg_temp.u(x.vis)
  cross join unnest(array['t1', 't2', 'tw']) t
 where t <> 'tw' or x.vis = 'c1v1';

-- Check the clients' responsible persons now, while they are all active.
set constraints all immediate;
set constraints all deferred;

do $$
begin
  perform pg_temp.do_as('m', format('select public.deactivate_member(%L)', pg_temp.mid('cd')));
  perform private.contain_agency(pg_temp.u('agencyC'));
end $$;

-- Run every pending deferred check once now, so the tests below start clean.
set constraints all immediate;
set constraints all deferred;

-- ===== P01-P03: rights =====
select ok((select p.prosecdef and 'search_path=""' = any (p.proconfig) from pg_proc p
            where p.oid = 'public.submit_task_result(uuid,uuid,uuid,uuid,uuid,text,text,uuid,timestamptz)'::regprocedure),
  'P01 the door is security definer with an empty search_path');
select ok(not has_function_privilege('anon',
    'public.submit_task_result(uuid,uuid,uuid,uuid,uuid,text,text,uuid,timestamptz)', 'execute'),
  'P02 anon may not call the door');
select ok(not has_function_privilege('authenticated', 'private.task_result_is_valid(text,text,timestamptz)', 'execute')
      and not has_function_privilege('anon', 'private.task_result_is_valid(text,text,timestamptz)', 'execute'),
  'P03 the content check cannot be called from the API');

-- ===== S01-S10: stored =====
select is(pg_temp.sub('c1', 's1', 'c1v1'), 'ok:stored',
  'S01 a carer''s "done" is stored, with no check-in on the visit');
select is(
  (select jsonb_build_object('id', r.id, 'agency_id', r.agency_id, 'membership_id', r.membership_id,
            'visit_id', r.visit_id, 'visit_task_id', r.visit_task_id, 'outcome', r.outcome,
            'reason', r.reason, 'corrects', r.corrects, 'occurred_at', r.occurred_at)
            || jsonb_build_object('late', r.late_entry, 'received_now', r.received_at = now())
     from public.visit_task_results r where r.id = pg_temp.u('s1')),
  pg_temp.sent('c1', 's1', 'c1v1') || '{"late": false, "received_now": true}'::jsonb,
  'S02 it is stored exactly as sent, with the server''s time, and not as a late entry');
select is(
  (select string_agg(why, ', ')
     from unnest(array['client_declined', 'client_unwell', 'client_unavailable',
                       'not_needed_today', 'could_not_complete', 'other']) why
    where pg_temp.sub('c1', 's3-' || why, 'c1v1', 't2', pg_temp.nd(why)) <> 'ok:stored'),
  null,
  'S03 "not done" is stored with each of the six reasons');
select is(pg_temp.sub('k', 's4', 'kv1'), 'ok:stored',
  'S04 a coordinator''s result on their own visit is stored');
select is(pg_temp.sub('c1', 's5', 'c1vx'), 'ok:stored',
  'S05 a result for a cancelled visit is stored');
select is(pg_temp.sub('c1', 's6', 'c1v1', 'tw'), 'ok:stored',
  'S06 a result for a withdrawn task is stored');
select is(pg_temp.sub('c1', 's1', 'c1v1'), 'ok:duplicate',
  'S07 the same result sent again is a duplicate');
select is(pg_temp.sub('c1', 's1', 'c1v1', 't1', pg_temp.nd('other')), 'ok:duplicate',
  'S08 also when the content differs');
select is(
  (select string_agg(r.outcome, ',') from public.visit_task_results r where r.id = pg_temp.u('s1')),
  'done',
  'S09 there is still one row, unchanged');
select is(
  (select count(*)::int from public.audit_events e
    where e.agency_id = pg_temp.u('agencyA')
      and (e.subject_type = 'held_record' or e.details::text like '%' || pg_temp.u('s1') || '%')),
  0,
  'S10 storing writes no audit event');

-- ===== C01-C06: corrections and the current answer =====
-- The phone's clock was set back in between: the correction looks older.
select is(pg_temp.sub('c1', 'c1', 'c1v1', 't1', pg_temp.nd('client_declined')
    || jsonb_build_object('corrects', pg_temp.u('s1'), 'occurred_at', '2027-01-10 09:05:00+00')),
  'ok:stored',
  'C01 a carer corrects their own result');
select is(pg_temp.current_answer('c1v1', 't1'), 'not_done/client_declined',
  'C02 the correction is the current answer, although the phone''s clock was set back');
select is(pg_temp.sub('c1', 'c3', 'c1v1', 't1', jsonb_build_object('corrects', pg_temp.u('c1'))), 'ok:stored',
  'C03 a correction can be corrected');
select is(pg_temp.current_answer('c1v1', 't1'), 'done',
  'C04 and then that one is the current answer');
select is(
  pg_temp.sub('k', 'c5', 'kv1', 't1', pg_temp.nd('other') || '{"occurred_at": "2027-01-10 09:30:00+00"}'),
  'ok:stored',
  'C05 a second answer that corrects nothing is stored too');
select is(pg_temp.current_answer('kv1', 't1'), 'not_done/other',
  'C06 and the newest one is the current answer');

-- ===== H01-H18: held =====
select is(pg_temp.sub('c1', 'h1', 'c2v1'), 'ok:held/visit_not_assigned',
  'H01 a colleague''s visit: held');
select is(pg_temp.sub('c1', 'h2', 'no-such-visit'), 'ok:held/visit_not_assigned',
  'H02 an unknown visit: held with the same reason');
select is(pg_temp.sub('c1', 'h3', 'bv1'), 'ok:held/visit_not_assigned',
  'H03 another agency''s visit: held with the same reason');
select is(
  (select string_agg(n || ' ' || answer, ', ') from (
     select n, pg_temp.sub('c1', 'h4-' || n, 'c1v1', 't1', ch) as answer
       from unnest(array[
         jsonb_build_object('visit_task_id', pg_temp.u('c1vx.t1')),
         jsonb_build_object('visit_task_id', pg_temp.u('no-such-task')),
         '{"visit_task_id": null}', '{"visit_id": null}']::jsonb[]) with ordinality x(ch, n)) s
    where answer <> 'ok:held/invalid_record'),
  null,
  'H04 a task of another visit, an unknown task, no task or no visit: held as invalid');
select is(
  (select string_agg(n || ' ' || answer, ', ') from (
     select n, pg_temp.sub('c1', 'h5-' || n, 'c1v1', 't1', ch) as answer
       from unnest(array[
         '{"outcome": "maybe"}', '{"outcome": null}', '{"outcome": "not_done"}',
         '{"outcome": "done", "reason": "other"}', '{"outcome": "not_done", "reason": "too tired"}',
         '{"occurred_at": null}', '{"occurred_at": "infinity"}']::jsonb[]) with ordinality x(ch, n)) s
    where answer <> 'ok:held/invalid_record'),
  null,
  'H05 a wrong or missing outcome, reason or time: held as invalid');
select is(
  (select string_agg(n || ' ' || answer, ', ') from (
     select n, pg_temp.sub('c1', 'h6-' || n, 'c1v1', 't1', ch) as answer
       from unnest(array[
         jsonb_build_object('corrects', pg_temp.u('nothing')),
         jsonb_build_object('corrects', pg_temp.u('s6')),
         jsonb_build_object('corrects', pg_temp.u('s4')),
         jsonb_build_object('corrects', pg_temp.u('h6-4'))]::jsonb[]) with ordinality x(ch, n)) s
    where answer <> 'ok:held/invalid_record'),
  null,
  'H06 a correction of nothing, of another task, of someone else''s result or of itself: held as invalid');
select is(pg_temp.sub('c2', 's1', 'c2v1'), 'ok:held/invalid_record',
  'H07 an id that is already someone else''s result: held as invalid');
select is(pg_temp.sub('cd', 'h8', 'cdv1'), 'ok:held/author_not_active',
  'H08 a deactivated author: held');
select is(pg_temp.sub('cc', 'h9', 'cv1'), 'ok:held/agency_contained',
  'H09 a contained agency: held');
select is(
  (select sum(pg_temp.filed(n))::int from unnest(array['h1', 'h2', 'h3', 'h4-1', 'h5-1', 'h6-1', 'h8', 'h9']) n)
    || ' filed, ' ||
  (select sum(pg_temp.shelved(n))::int from unnest(array['h1', 'h2', 'h3', 'h4-1', 'h5-1', 'h6-1', 'h8', 'h9']) n)
    || ' held',
  '0 filed, 8 held',
  'H10 each of them is on the shelf once and nowhere else');
select is(
  (select string_agg(n || '=' || coalesce((select c from unnest(array['clA', 'clB', 'clC']) c
                                            where pg_temp.u(c) = h.client_id), 'none'), ', ' order by n)
     from unnest(array['h1', 'h2', 'h3', 'h4-1', 'h8', 'h9']) n
     join public.held_records h on h.id = pg_temp.hid(n)),
  'h1=clA, h2=none, h3=none, h4-1=clA, h8=clA, h9=clC',
  'H11 the client is kept whenever the visit is known in the agency, so an erasure finds the record');
select is((select h.payload from public.held_records h where h.id = pg_temp.hid('h1')),
  pg_temp.sent('c1', 'h1', 'c2v1'),
  'H12 the record is kept exactly as it was sent');
select is(pg_temp.sub('c1', 'h1', 'c2v1'), 'ok:already_held/visit_not_assigned',
  'H13 sent again: already held, with the same reason');
select is(pg_temp.shelved('h1'), 1,
  'H14 and there is still one row');
select is(
  (select e.details || jsonb_build_object('actor', e.actor_membership_id) from public.audit_events e
    where e.action = 'held_record.created' and e.subject_id = pg_temp.hid('h8')),
  jsonb_build_object('reason_code', 'author_not_active', 'target_table', 'visit_task_results',
                     'record_id', pg_temp.u('h8'), 'actor', pg_temp.mid('cd')),
  'H15 holding writes one audit event: ids and codes only, with the author as actor');
select is(
  pg_temp.q_as('authenticated', pg_temp.u('c1'),
    format('select client_id::text from public.held_records where record_id = %L', pg_temp.u('h1'))),
  'error:permission denied for table held_records',
  'H16 the author cannot read whose visit it was');
-- With no known visit there is no client to link to, so an erasure could never
-- find words about them: only our own codes are kept.
select is(
  pg_temp.sub('c1', 'h17-text', 'no-such-visit', 't1',
              '{"outcome": "Fake words", "reason": "More fake words"}') || ', ' ||
  pg_temp.sub('c1', 'h17-codes', 'no-such-visit', 't1', pg_temp.nd('client_unwell')),
  'ok:held/invalid_record, ok:held/visit_not_assigned',
  'H17 an unknown visit: held, with words or with codes');
select is(
  (select jsonb_object_agg(n, h.payload)
     from unnest(array['h17-text', 'h17-codes']) n
     join public.held_records h on h.id = pg_temp.hid(n) and h.client_id is null),
  jsonb_build_object(
    'h17-text', (pg_temp.sent('c1', 'h17-text', 'no-such-visit') - 'outcome' - 'reason')
                || '{"text_removed": true}'::jsonb,
    'h17-codes', pg_temp.sent('c1', 'h17-codes', 'no-such-visit', 't1', pg_temp.nd('client_unwell'))),
  'H18 the words are left out and marked; the codes, ids and time are kept as sent');

-- ===== T01-T13: refused with an error (the phone keeps its copy) =====
select is(pg_temp.sub('c1', 't-member', 'c1v1', 't1', jsonb_build_object('membership_id', pg_temp.mid('c2'))),
  'error:You can only send records as yourself, in your own agency',
  'T01 a carer cannot send a result as a colleague');
select is(pg_temp.sub('c1', 't-agency', 'c1v1', 't1', jsonb_build_object('agency_id', pg_temp.u('agencyB'))),
  'error:You can only send records as yourself, in your own agency',
  'T02 nor for another agency');
select is(pg_temp.sub('c1', 't-noid', 'c1v1', 't1', '{"id": null}'), 'error:A record id is required',
  'T03 a result without an id is refused');
select is(pg_temp.sub('c1', 't-large', 'c1v1', 't1', jsonb_build_object('outcome', repeat('x', 5000))),
  'error:This record is too large to send',
  'T04 a record over 4,096 bytes is refused');
select is(pg_temp.sub('ps', 't-ps', 'c1v1'), 'error:You are not a member of an agency',
  'T05 platform staff cannot send a result');
select is(pg_temp.sub('nobody', 't-nobody', 'c1v1'), 'error:You are not a member of an agency',
  'T06 nor can a login without a membership');
select is(pg_temp.q_as('authenticated', null,
    'select public.submit_task_result(gen_random_uuid(), null, null, null, null, null, null, null, null)::text'),
  'error:You must be signed in to send a record',
  'T07 with nobody signed in nothing is sent');
select is(pg_temp.sub('c2', 'h1', 'c2v1'), 'error:This record id is already in use',
  'T08 an id on a colleague''s shelf is refused');
select is(
  (select sum(pg_temp.filed(n) + pg_temp.shelved(n))::int
     from unnest(array['t-member', 't-agency', 't-noid', 't-large', 't-ps', 't-nobody']) n),
  0,
  'T09 a refused result is neither filed nor held');

-- Fill c3's shelf to one below its limit, with both kinds of record (operator path).
insert into public.held_records (agency_id, membership_id, target_table, record_id, payload, reason_code)
select pg_temp.u('agencyA'), pg_temp.mid('c3'),
       case when g % 2 = 0 then 'visit_events' else 'visit_task_results' end,
       gen_random_uuid(), '{}', 'invalid_record'
  from generate_series(1, 499) g;

select is(pg_temp.sub('c3', 't-500', 'no-such-visit'), 'ok:held/visit_not_assigned',
  'T10 the 500th held record of an author goes on the shelf');
select is(pg_temp.sub('c3', 't-501', 'no-such-visit'),
  'error:Too many records are waiting for a decision; this one will be sent again later',
  'T11 the next one waits on the phone');
select is(pg_temp.filed('t-501') + pg_temp.shelved('t-501'), 0,
  'T12 it is neither filed nor held');
select is(pg_temp.sub('c3', 't-good', 'c3v1'), 'ok:stored',
  'T13 a good result is still stored');

-- ===== A01-A15: accept =====
do $$
begin
  perform pg_temp.shelve('cd', 'a-late', 'cdv1', 'clA', 't1', pg_temp.nd('client_unwell'));
  perform pg_temp.shelve('c1', 'a-cancelled', 'c1vx', 'clA', 't2');
  perform pg_temp.shelve('c1', 'a-withdrawn', 'c1v1', 'clA', 'tw');
  -- A result and its correction, both held.
  perform pg_temp.shelve('cd', 'a-first', 'cdv1', 'clA', 't2');
  perform pg_temp.shelve('cd', 'a-second', 'cdv1', 'clA', 't2',
    pg_temp.nd('other') || jsonb_build_object('corrects', pg_temp.u('a-first')));
  -- Results that can never be filed.
  perform pg_temp.shelve('c1', 'x1', 'c1v1', 'clA', 't1', '{"outcome": "maybe"}');
  perform pg_temp.shelve('c1', 'x2', 'c1v1', 'clA', 't1', jsonb_build_object('visit_task_id', pg_temp.u('c2v1.t1')));
  perform pg_temp.shelve('c1', 'x3', 'no-such-visit', null);
  perform pg_temp.shelve('c1', 's4', 'c1v1', 'clA');
  perform pg_temp.shelve('c1', 'x5', 'c1v1', 'clA', 't1', jsonb_build_object('corrects', pg_temp.u('x5')));
  perform pg_temp.shelve('c1', 'x6', 'c1v1', 'clA', 't1', jsonb_build_object('corrects', pg_temp.u('c5')));
  -- c1 covered a visit of the other branch.
  perform pg_temp.shelve('c1', 'a-cover', 'c3v1', 'clA3');
  perform pg_temp.shelve('c1', 'd1', 'c1v1', 'clA');
end $$;

select is(pg_temp.acc('k', 'a-late'), 'ok:done',
  'A01 the coordinator above the author accepts a held result');
select is(
  (select jsonb_build_object('author', r.membership_id, 'visit', r.visit_id, 'task', r.visit_task_id,
            'outcome', r.outcome, 'reason', r.reason, 'occurred', r.occurred_at, 'late', r.late_entry,
            'received', r.received_at = now() - interval '1 day')
     from public.visit_task_results r where r.id = pg_temp.u('a-late')),
  jsonb_build_object('author', pg_temp.mid('cd'), 'visit', pg_temp.u('cdv1'), 'task', pg_temp.u('cdv1.t1'),
    'outcome', 'not_done', 'reason', 'client_unwell', 'occurred', '2027-01-10 09:10:00+00'::timestamptz,
    'late', true, 'received', true),
  'A02 it is filed as the original author, with its original id and times, as a late entry');
select is(
  (select h.status || '/' || (h.decided_by = pg_temp.mid('k'))::text || '/' || (h.payload is not null)::text
     from public.held_records h where h.id = pg_temp.hid('a-late')),
  'accepted/true/true',
  'A03 the held row stays, with who accepted it');
select is(
  (select e.details || jsonb_build_object('actor', e.actor_membership_id) from public.audit_events e
    where e.action = 'held_record.accepted' and e.subject_id = pg_temp.hid('a-late')),
  jsonb_build_object('reason_code', 'author_not_active', 'record_id', pg_temp.u('a-late'),
                     'actor', pg_temp.mid('k')),
  'A04 the audit event names who accepted it: ids and codes only');
select is(pg_temp.sub('cd', 'a-late', 'cdv1'), 'ok:duplicate',
  'A05 a phone that sends it again hears it is filed');
select is(pg_temp.acc('m', 'a-late') || ' | ' || pg_temp.dis('m', 'a-late'),
  'error:This record was already decided | error:This record was already decided',
  'A06 a record is decided once');
select is(pg_temp.acc('k', 'a-cancelled') || ' ' || pg_temp.acc('k', 'a-withdrawn'), 'ok:done ok:done',
  'A07 a result for a cancelled visit, or for a withdrawn task, can be accepted');
select is(pg_temp.acc('k', 'a-second'), 'error:Accept the result it corrects first',
  'A08 a correction waits for the result it corrects');
select is(pg_temp.acc('k', 'a-first') || ' ' || pg_temp.acc('k', 'a-second'), 'ok:done ok:done',
  'A09 in the right order both are accepted');
select is(pg_temp.current_answer('cdv1', 't2'), 'not_done/other',
  'A10 and the correction is the current answer');
select is(
  (select string_agg(n || ' ' || pg_temp.acc('k', n), ', ')
     from unnest(array['x1', 'x2', 'x3', 's4', 'x5', 'x6']) n
    where pg_temp.acc('k', n) <> 'error:This record cannot be accepted as it is; dismiss it'),
  null,
  'A11 bad content, a task of another visit, an unknown visit, a used id and a bad correction are never filed');
select is(pg_temp.acc('k', 'a-cover'),
  'error:This visit belongs to another branch; someone above both must accept it',
  'A12 a result for another branch''s visit is not the author''s coordinator''s to accept');
select is(pg_temp.acc('m', 'a-cover'), 'ok:done',
  'A13 the manager above both accepts it');
select is(
  (select r.membership_id from public.visit_task_results r where r.id = pg_temp.u('a-cover')),
  pg_temp.mid('c1'),
  'A14 and it stays the author''s');
select is(
  (select count(*)::int from public.held_records h
    where h.id in (select pg_temp.hid(n) from unnest(array['x1', 'x2', 'x3', 's4', 'x5', 'x6']) n)
      and h.status = 'held'),
  6,
  'A15 a refused accept leaves the record on the shelf');

-- ===== D01-D04: who may decide, and dismiss =====
select is(
  (select string_agg(who, ', ')
     from (values ('c1', 'You cannot decide this record'), ('c2', 'You cannot decide this record'),
                  ('k2', 'You cannot decide this record'), ('bo', 'You cannot decide this record'),
                  ('cd', 'Your access changed while this request was running'),
                  ('ps', 'You are not a member of an agency')) x(who, msg)
    where pg_temp.acc(who, 'd1') <> 'error:' || msg or pg_temp.dis(who, 'd1') <> 'error:' || msg),
  null,
  'D01 the author, a peer, another branch, another agency, a deactivated member and platform staff cannot decide');
select is(pg_temp.dis('k', 'd1'), 'ok:done',
  'D02 the coordinator above the author dismisses a held result');
select is(
  (select h.status || '/' || (h.payload is not null)::text || '/' || pg_temp.filed('d1')
     from public.held_records h where h.id = pg_temp.hid('d1')),
  'dismissed/true/0',
  'D03 the record and its content stay; nothing is filed');
select is(pg_temp.sub('c1', 'd1', 'c1v1'), 'ok:already_held/author_not_active',
  'D04 a phone that sends it again cannot get around the decision');

select * from finish();
rollback;
