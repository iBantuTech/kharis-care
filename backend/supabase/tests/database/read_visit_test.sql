-- Task 19a: read_visit (migration 39): one visit in full for a manager, with
-- exactly one log row for each call.
-- Rules: backend/docs/manager-reads.md; which answer and which note counts:
-- care-tasks.md and visit-notes.md. Fake data only. Everything rolls back.
begin;
create extension if not exists pgtap with schema extensions;
select plan(33);

-- ===== Temporary helpers (they disappear when the test ends) =====
-- Fake, deterministic ids from a short name.
create function pg_temp.u(n text) returns uuid language sql immutable as $$
  select md5('kharis-read-visit-' || n)::uuid
$$;

-- Membership id of a fake user.
create function pg_temp.mid(n text) returns uuid language sql stable as $$
  select m.id from public.memberships m where m.user_id = pg_temp.u(n)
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

-- What each call gave: the answer or the error, and the log rows it added.
create table pg_temp.calls (
  k       text primary key,
  answer  jsonb,
  err     text,
  logged  bigint,
  log_row jsonb
);

-- Call a read function once as somebody and remember the outcome under a name.
-- who: a fake user, 'anon', or 'nobody' (signed out, but not anon).
-- how: 'normal'; 'read only' (inside a read-only transaction); or 'broken log'
-- (the log refuses every view). The last two are undone straight away.
create function pg_temp.call(p_k text, who text, q text, how text default 'normal') returns void
language plpgsql as $$
declare
  r      text := case when who = 'anon' then 'anon' else 'authenticated' end;
  before bigint := (select coalesce(max(e.id), 0) from public.audit_events e);
  v      jsonb;
  msg    text;
begin
  perform set_config('request.jwt.claims',
    case when who in ('anon', 'nobody') then json_build_object('role', r)::text
         else json_build_object('sub', pg_temp.u(who), 'role', r)::text end, true);
  begin
    if how = 'broken log' then
      alter table public.audit_events add constraint kharis_broken_log
        check (action not like '%.viewed') not valid;
    elsif how = 'read only' then
      perform set_config('transaction_read_only', 'on', true);
    end if;
    execute 'set local role ' || quote_ident(r);
    execute 'select ' || q into v;
    if how <> 'normal' then
      raise exception 'IT RETURNED DATA';
    end if;
  exception when others then
    msg := sqlerrm;
    v := null;
  end;
  reset role;
  perform set_config('request.jwt.claims', '', true);
  insert into pg_temp.calls
  select p_k, v, msg, count(*),
         (jsonb_agg(jsonb_build_object('source', e.source, 'actor', e.actor_membership_id,
            'action', e.action, 'subject_type', e.subject_type, 'subject_id', e.subject_id,
            'details', e.details)) -> 0)
    from public.audit_events e where e.id > before;
end $$;

-- The answer of a call; and, for a refused one, its words and its log rows.
create function pg_temp.answer(p_k text) returns jsonb language sql stable as $$
  select c.answer from pg_temp.calls c where c.k = p_k
$$;
create function pg_temp.refused(p_k text) returns text language sql stable as $$
  select coalesce(c.err, 'IT RETURNED DATA') || ' / ' || c.logged || ' logged' from pg_temp.calls c where c.k = p_k
$$;
-- How many log rows a call added, and the row.
create function pg_temp.logged(p_k text) returns jsonb language sql stable as $$
  select jsonb_build_object('rows', c.logged, 'row', c.log_row) from pg_temp.calls c where c.k = p_k
$$;
-- The log a view must leave: one row, by this person, with exactly these keys.
create function pg_temp.one_log(who text, action text, subject_type text, subject_id uuid, details jsonb)
returns jsonb language sql stable as $$
  select jsonb_build_object('rows', 1, 'row', jsonb_build_object('source', 'app',
    'actor', pg_temp.mid(who), 'action', action, 'subject_type', subject_type,
    'subject_id', subject_id, 'details', details))
$$;
-- The keys of a json object, in order.
create function pg_temp.keys(j jsonb) returns text language sql immutable as $$
  select string_agg(x, ', ' order by x collate "C") from jsonb_object_keys(j) x
$$;

-- One task of an answer, by its short name.
create function pg_temp.task(p_k text, n text) returns jsonb language sql stable as $$
  select t from jsonb_array_elements(pg_temp.answer(p_k) -> 'tasks') t where t ->> 'id' = pg_temp.u(n)::text
$$;
-- A list of answers or notes in the answer's order: 'name' or 'name*' when current.
create table pg_temp.names (n text primary key, id uuid not null);
create function pg_temp.marked(j jsonb) returns text language sql stable as $$
  select coalesce(string_agg(s.n || case when (x.v ->> 'is_current')::boolean then '*' else '' end, ' ' order by x.o), 'none')
    from jsonb_array_elements(j) with ordinality x(v, o) join pg_temp.names s on s.id = (x.v ->> 'id')::uuid
$$;

-- ===== Fake data =====
-- Agency A: owner a manages admin p and manager m; m manages coordinators k, k2,
-- kd (deactivated) and ki (invited); k manages carer c1; k2 manages carer c2.
-- Agency B: owner b. ps is platform staff.
-- Client A1 (responsible k), A2 (k2); B1 in Agency B.
-- Visits: full (A1, c1), covered (A1, c1, but c2 went), bare (A2, c2, nothing on
-- it), cancelled (A1, c1, with a note), other (Agency B).
insert into auth.users (id, email)
select pg_temp.u(n), n || '@test.local'
  from unnest(array['a', 'p', 'm', 'k', 'k2', 'kd', 'ki', 'c1', 'c2', 'b', 'ps']) n;
insert into private.platform_staff (user_id) values (pg_temp.u('ps'));
insert into public.agencies (id, name, country_code, time_zone) values
  (pg_temp.u('agencyA'), 'Agency A', 'GB', 'Europe/London'),
  (pg_temp.u('agencyB'), 'Agency B', 'GB', 'Pacific/Auckland');

do $$
begin
  perform private.create_owner(pg_temp.u('agencyA'), pg_temp.u('a'), 'Owner A');
  perform private.create_owner(pg_temp.u('agencyB'), pg_temp.u('b'), 'Owner B');
  perform pg_temp.do_as('a', format('select public.add_member(%L, %L, %L)', pg_temp.u('p'), 'admin', 'Admin A'));
  perform pg_temp.do_as('a', format('select public.add_member(%L, %L, %L)', pg_temp.u('m'), 'registered_manager', 'Manager A'));
  perform pg_temp.do_as('m', format('select public.add_member(%L, %L, %L)', pg_temp.u('k'), 'coordinator', 'Coord One'));
  perform pg_temp.do_as('m', format('select public.add_member(%L, %L, %L)', pg_temp.u('k2'), 'coordinator', 'Coord Two'));
  perform pg_temp.do_as('m', format('select public.add_member(%L, %L, %L)', pg_temp.u('kd'), 'coordinator', 'Coord Gone'));
  perform pg_temp.do_as('m', format('select public.add_member(%L, %L, %L)', pg_temp.u('ki'), 'coordinator', 'Coord Invited'));
  perform pg_temp.do_as('k', format('select public.add_member(%L, %L, %L)', pg_temp.u('c1'), 'carer', 'Carer One'));
  perform pg_temp.do_as('k2', format('select public.add_member(%L, %L, %L)', pg_temp.u('c2'), 'carer', 'Carer Two'));
  perform pg_temp.do_as('m', format('select public.deactivate_member(%L)', pg_temp.mid('kd')));
  -- Nothing makes an invited member yet (the invite flow comes later).
  update public.memberships set status = 'invited' where id = pg_temp.mid('ki');
end $$;
insert into public.clients (id, agency_id, display_name, preferred_name, date_of_birth, address_line1,
                            town, postcode, responsible_member_id)
select pg_temp.u(x.n), pg_temp.u('agency' || x.p), x.name, 'Zeb', '1933-03-03', '9 Quillfeather Lane',
       'Quillfeather', 'ZZ9 9ZZ', pg_temp.mid(x.resp)
  from (values ('A1', 'A', 'Zebrina One', 'k'), ('A2', 'A', 'Zebrina Two', 'k2'),
               ('B1', 'B', 'Zebrina Bee', 'b')) x(n, p, name, resp);
insert into public.visits (id, agency_id, client_id, assigned_member_id, planned_start, planned_end,
                           created_by, created_at)
select pg_temp.u(x.n), pg_temp.u('agency' || x.p), pg_temp.u(x.client), pg_temp.mid(x.who),
       '2027-01-12 09:00+00', '2027-01-12 10:00+00', pg_temp.mid(x.by_who), '2027-01-01 08:00+00'
  from (values ('full', 'A', 'A1', 'c1', 'k'), ('covered', 'A', 'A1', 'c1', 'k'),
               ('bare', 'A', 'A2', 'c2', 'k2'), ('cancelled', 'A', 'A1', 'c1', 'k'),
               ('other', 'B', 'B1', 'b', 'b')) x(n, p, client, who, by_who);

-- 'full': a check-in with a location, a check-out without one (location off).
insert into public.visit_events (id, agency_id, visit_id, membership_id, kind, occurred_at, received_at,
                                 latitude, longitude, accuracy_m, location_unavailable, late_entry) values
  (pg_temp.u('in'), pg_temp.u('agencyA'), pg_temp.u('full'), pg_temp.mid('c1'), 'check_in',
   '2027-01-12 09:02+00', '2027-01-12 09:03+00', 51.123456, -0.123456, 12.5, false, false),
  (pg_temp.u('out'), pg_temp.u('agencyA'), pg_temp.u('full'), pg_temp.mid('c1'), 'check_out',
   '2027-01-12 09:58+00', '2027-01-12 09:59+00', null, null, null, true, false),
  -- 'covered': c2 went instead of c1; the check-in came through the held shelf.
  (pg_temp.u('covered in'), pg_temp.u('agencyA'), pg_temp.u('covered'), pg_temp.mid('c2'), 'check_in',
   '2027-01-12 09:05+00', '2027-01-12 11:00+00', null, null, null, true, true);
insert into public.visit_event_extras (event_id, agency_id, device_id, location_reason, is_mock) values
  (pg_temp.u('in'), pg_temp.u('agencyA'), pg_temp.u('phone'), null, true),
  (pg_temp.u('out'), pg_temp.u('agencyA'), pg_temp.u('phone'), 'location_off', null);

-- Tasks of 'full': t1 two answers, no correction (the newest counts); t2 a
-- correction whose phone clock was set back (the correction still counts); t3 no
-- answer; t4 withdrawn, with an answer.
insert into public.client_tasks (id, agency_id, client_id, label, area, created_by)
values (pg_temp.u('usual'), pg_temp.u('agencyA'), pg_temp.u('A1'), 'Marmalade one', 'eating_drinking', pg_temp.mid('k'));
insert into public.visit_tasks (id, agency_id, visit_id, source_task_id, label, area, sort_order, created_by,
                                created_at, withdrawn_at, withdrawn_by)
select pg_temp.u(x.n), pg_temp.u('agencyA'), pg_temp.u('full'), pg_temp.u(x.source), 'Marmalade ' || x.n,
       'eating_drinking', x.o, pg_temp.mid('k'), '2027-01-01 08:00+00',
       case when x.gone then '2027-01-12 09:30+00'::timestamptz end, case when x.gone then pg_temp.mid('k') end
  from (values ('t1', 'usual', 4, false), ('t2', null, 3, false), ('t3', null, 2, false),
               ('t4', null, 1, true)) x(n, source, o, gone);
insert into pg_temp.names select x, pg_temp.u(x)
  from unnest(array['r1', 'r2', 'r3', 'r4', 'r5', 'r6', 'r7', 'n1', 'n2', 'n3', 'n4', 'n5']) x;
insert into public.visit_task_results (id, agency_id, visit_id, visit_task_id, membership_id, outcome, reason,
                                       corrects, occurred_at, received_at, late_entry)
select pg_temp.u(x.n), pg_temp.u('agencyA'), pg_temp.u('full'), pg_temp.u(x.t), pg_temp.mid(x.who),
       x.outcome, x.reason, pg_temp.u(x.corrects), x.at::timestamptz, '2027-01-12 10:00+00', x.late
  from (values ('r1', 't1', 'c1', 'done',     null,              null, '2027-01-12 09:10+00', false),
               ('r2', 't1', 'c2', 'not_done', 'client_unwell',   null, '2027-01-12 09:20+00', true),
               ('r3', 't2', 'c1', 'not_done', 'client_declined', null, '2027-01-12 09:20+00', false),
               ('r4', 't2', 'c1', 'done',     null,              'r3', '2027-01-12 09:15+00', false),
               ('r5', 't4', 'c1', 'done',     null,              null, '2027-01-12 09:40+00', false))
       x(n, t, who, outcome, reason, corrects, at, late);
-- 'covered': one task, two answers at the same moment by the phone; r7 reached the
-- server last, so r7 counts.
insert into public.visit_tasks (id, agency_id, visit_id, label, area, created_by)
values (pg_temp.u('t6'), pg_temp.u('agencyA'), pg_temp.u('covered'), 'Marmalade t6', 'other', pg_temp.mid('k'));
insert into public.visit_task_results (id, agency_id, visit_id, visit_task_id, membership_id, outcome, reason,
                                       occurred_at, received_at)
select pg_temp.u(x.n), pg_temp.u('agencyA'), pg_temp.u('covered'), pg_temp.u('t6'), pg_temp.mid('c2'),
       x.outcome, x.reason, '2027-01-12 09:20+00', x.received::timestamptz
  from (values ('r6', 'done', null, '2027-01-12 09:21+00'),
               ('r7', 'not_done', 'other', '2027-01-12 09:22+00')) x(n, outcome, reason, received);
-- Notes of 'full': n2 corrects n1, n3 corrects n2 with an older clock, n4 stands
-- alone. 'cancelled' has one note.
insert into public.visit_notes (id, agency_id, visit_id, membership_id, body, corrects, occurred_at, received_at)
select pg_temp.u(x.n), pg_temp.u('agencyA'), pg_temp.u(x.v), pg_temp.mid('c1'), 'Marmalade words ' || x.n,
       pg_temp.u(x.corrects), x.at::timestamptz, '2027-01-12 10:00+00'
  from (values ('n1', 'full', null, '2027-01-12 09:41+00'), ('n2', 'full', 'n1', '2027-01-12 09:42+00'),
               ('n3', 'full', 'n2', '2027-01-12 09:40+00'), ('n4', 'full', null, '2027-01-12 09:43+00'),
               ('n5', 'cancelled', null, '2027-01-12 08:00+00')) x(n, v, corrects, at);
update public.visits set cancelled_at = '2027-01-12 08:30+00', cancelled_by = pg_temp.mid('m'),
       cancel_reason = 'client_unavailable'
 where id = pg_temp.u('cancelled');

select is(
  (select count(*) from public.visit_task_results where agency_id = pg_temp.u('agencyA'))::text || ' '
  || (select count(*) from public.visit_notes where agency_id = pg_temp.u('agencyA')) || ' '
  || (select count(*) from public.visit_events where agency_id = pg_temp.u('agencyA')),
  '7 5 3',
  'S01 (setup) the fake data is there: this must pass even before migration 39');

-- ===== R01-R18: what a visit shows =====
select pg_temp.call('full', 'k', format('public.read_visit(%L)', pg_temp.u('full')));
select pg_temp.call('full owner', 'a', format('public.read_visit(%L)', pg_temp.u('full')));
select pg_temp.call('full admin', 'p', format('public.read_visit(%L)', pg_temp.u('full')));
select pg_temp.call('full manager', 'm', format('public.read_visit(%L)', pg_temp.u('full')));
select pg_temp.call('full other branch', 'k2', format('public.read_visit(%L)', pg_temp.u('full')));
select pg_temp.call('covered', 'k', format('public.read_visit(%L)', pg_temp.u('covered')));
select pg_temp.call('bare', 'k', format('public.read_visit(%L)', pg_temp.u('bare')));
select pg_temp.call('cancelled', 'k', format('public.read_visit(%L)', pg_temp.u('cancelled')));

select is(pg_temp.keys(pg_temp.answer('full')), 'client, events, notes, tasks, time_zone, visit',
  'R01 the answer has exactly these six parts');
select is(pg_temp.answer('full') -> 'visit',
  jsonb_build_object('id', pg_temp.u('full'), 'agency_id', pg_temp.u('agencyA'), 'client_id', pg_temp.u('A1'),
    'assigned_member_id', pg_temp.mid('c1'), 'assigned_name', 'Carer One',
    'planned_start', '2027-01-12 09:00+00'::timestamptz, 'planned_end', '2027-01-12 10:00+00'::timestamptz,
    'created_by', pg_temp.mid('k'), 'created_by_name', 'Coord One', 'created_at', '2027-01-01 08:00+00'::timestamptz,
    'cancelled_at', null, 'cancelled_by', null, 'cancelled_by_name', null, 'cancel_reason', null),
  'R02 the plan: the 11 columns and three names');
select is(jsonb_build_object('client', pg_temp.answer('full') -> 'client',
                             'time_zone', pg_temp.answer('full') -> 'time_zone'),
  jsonb_build_object('client', jsonb_build_object('id', pg_temp.u('A1'), 'display_name', 'Zebrina One',
                                                  'preferred_name', 'Zeb'), 'time_zone', 'Europe/London'),
  'R03 the client: id and two names only; and the agency''s time zone');
select ok(pg_temp.answer('full') is not null and pg_temp.answer('full')::text !~* 'quillfeather|1933|ZZ9',
  'R04 no address or date of birth: those are on the client''s own page');
select is(pg_temp.answer('full') -> 'events',
  jsonb_build_array(
    jsonb_build_object('id', pg_temp.u('in'), 'agency_id', pg_temp.u('agencyA'), 'visit_id', pg_temp.u('full'),
      'membership_id', pg_temp.mid('c1'), 'author_name', 'Carer One', 'kind', 'check_in',
      'occurred_at', '2027-01-12 09:02+00'::timestamptz, 'received_at', '2027-01-12 09:03+00'::timestamptz,
      'latitude', 51.123456, 'longitude', -0.123456, 'accuracy_m', 12.50, 'location_unavailable', false,
      'late_entry', false, 'device_id', pg_temp.u('phone'), 'location_reason', null, 'is_mock', true),
    jsonb_build_object('id', pg_temp.u('out'), 'agency_id', pg_temp.u('agencyA'), 'visit_id', pg_temp.u('full'),
      'membership_id', pg_temp.mid('c1'), 'author_name', 'Carer One', 'kind', 'check_out',
      'occurred_at', '2027-01-12 09:58+00'::timestamptz, 'received_at', '2027-01-12 09:59+00'::timestamptz,
      'latitude', null, 'longitude', null, 'accuracy_m', null, 'location_unavailable', true,
      'late_entry', false, 'device_id', pg_temp.u('phone'), 'location_reason', 'location_off', 'is_mock', null)),
  'R05 the check-in and check-out with their 12 columns, the author''s name and the three extras; one has no location');
select is((select string_agg(t.v ->> 'label', ', ' order by t.o)
             from jsonb_array_elements(pg_temp.answer('full') -> 'tasks') with ordinality t(v, o)),
  'Marmalade t4, Marmalade t3, Marmalade t2, Marmalade t1',
  'R06 every task, in the planned order, the withdrawn one included');
select is(pg_temp.task('full', 't1') - 'answers',
  jsonb_build_object('id', pg_temp.u('t1'), 'agency_id', pg_temp.u('agencyA'), 'visit_id', pg_temp.u('full'),
    'source_task_id', pg_temp.u('usual'), 'label', 'Marmalade t1', 'area', 'eating_drinking', 'sort_order', 4,
    'created_by', pg_temp.mid('k'), 'created_at', '2027-01-01 08:00+00'::timestamptz,
    'withdrawn_at', null, 'withdrawn_by', null),
  'R07 a task: the 11 columns');
select is(pg_temp.marked(pg_temp.task('full', 't1') -> 'answers'), 'r2* r1',
  'R08 two answers and no correction: both are shown, the newest is current');
select is(pg_temp.marked(pg_temp.task('full', 't2') -> 'answers'), 'r3 r4*',
  'R09 a corrected answer is never current, even when the correction''s clock is older');
select is(pg_temp.task('full', 't3') -> 'answers', '[]'::jsonb, 'R10 a task without an answer says so');
select is(jsonb_build_object('withdrawn_at', pg_temp.task('full', 't4') -> 'withdrawn_at',
                             'answers', pg_temp.marked(pg_temp.task('full', 't4') -> 'answers')),
  jsonb_build_object('withdrawn_at', '2027-01-12 09:30+00'::timestamptz, 'answers', 'r5*'),
  'R11 a withdrawn task keeps its answer');
select is(pg_temp.task('full', 't1') -> 'answers' -> 0,
  jsonb_build_object('id', pg_temp.u('r2'), 'agency_id', pg_temp.u('agencyA'), 'visit_id', pg_temp.u('full'),
    'visit_task_id', pg_temp.u('t1'), 'membership_id', pg_temp.mid('c2'), 'author_name', 'Carer Two',
    'outcome', 'not_done', 'reason', 'client_unwell', 'corrects', null,
    'occurred_at', '2027-01-12 09:20+00'::timestamptz, 'received_at', '2027-01-12 10:00+00'::timestamptz,
    'late_entry', true, 'is_current', true),
  'R12 an answer: the 11 columns, the author''s name and whether it counts; a late entry is marked');
select is(pg_temp.marked(pg_temp.answer('full') -> 'notes'), 'n4* n2 n1 n3*',
  'R13 every note, newest first; a note that was corrected, and the correction that was corrected, are not current');
select is(pg_temp.answer('full') -> 'notes' -> 1,
  jsonb_build_object('id', pg_temp.u('n2'), 'agency_id', pg_temp.u('agencyA'), 'visit_id', pg_temp.u('full'),
    'membership_id', pg_temp.mid('c1'), 'author_name', 'Carer One', 'body', 'Marmalade words n2',
    'corrects', pg_temp.u('n1'), 'occurred_at', '2027-01-12 09:42+00'::timestamptz,
    'received_at', '2027-01-12 10:00+00'::timestamptz, 'late_entry', false, 'is_current', false),
  'R14 a note: the 9 columns, the author''s name and whether it counts');
select is(
  (pg_temp.answer('covered') -> 'visit' ->> 'assigned_name') || ' / '
  || (pg_temp.answer('covered') -> 'events' -> 0 ->> 'author_name') || ' / '
  || (pg_temp.answer('covered') -> 'events' -> 0 ->> 'late_entry') || ' / '
  || coalesce(pg_temp.answer('covered') -> 'events' -> 0 ->> 'device_id', 'no extras'),
  'Carer One / Carer Two / true / no extras',
  'R15 a colleague covered the visit: both names show, the late entry is marked, missing extras are empty');
select is(pg_temp.answer('bare') - 'visit' - 'client' - 'time_zone',
  '{"events": [], "tasks": [], "notes": []}'::jsonb,
  'R16 a visit with nothing on it gives three empty lists');
select is(
  jsonb_build_object('visit', pg_temp.answer('cancelled') -> 'visit', 'notes', pg_temp.marked(pg_temp.answer('cancelled') -> 'notes'))
    #- '{visit,created_at}' #- '{visit,planned_start}' #- '{visit,planned_end}' #- '{visit,agency_id}'
    #- '{visit,client_id}' #- '{visit,assigned_member_id}' #- '{visit,assigned_name}' #- '{visit,created_by}'
    #- '{visit,created_by_name}' #- '{visit,id}',
  jsonb_build_object('visit', jsonb_build_object('cancelled_at', '2027-01-12 08:30+00'::timestamptz,
    'cancelled_by', pg_temp.mid('m'), 'cancelled_by_name', 'Manager A', 'cancel_reason', 'client_unavailable'),
    'notes', 'n5*'),
  'R17 a cancelled visit: when, by whom and why, and its note is still there');
select is(pg_temp.marked(pg_temp.task('covered', 't6') -> 'answers'), 'r7* r6',
  'R18 two answers at the same moment by the phone: the one that reached the server last is current');

-- ===== W01-W02: who sees it =====
select ok(pg_temp.answer('full') is not null
          and pg_temp.answer('full owner') = pg_temp.answer('full')
          and pg_temp.answer('full admin') = pg_temp.answer('full')
          and pg_temp.answer('full manager') = pg_temp.answer('full')
          and pg_temp.answer('full other branch') = pg_temp.answer('full'),
  'W01 the owner, an admin, a manager and a coordinator of another branch see exactly the same');
select pg_temp.call('unknown', 'k', format('public.read_visit(%L)', pg_temp.u('no such visit')));
select pg_temp.call('other agency', 'k', format('public.read_visit(%L)', pg_temp.u('other')));
select pg_temp.call('from B', 'b', format('public.read_visit(%L)', pg_temp.u('full')));
select pg_temp.call('no id', 'k', 'public.read_visit(null)');
select is(pg_temp.refused('unknown') || ' | ' || pg_temp.refused('other agency') || ' | '
          || pg_temp.refused('from B') || ' | ' || pg_temp.refused('no id'),
  'You cannot see this visit / 0 logged | You cannot see this visit / 0 logged | '
  'You cannot see this visit / 0 logged | You cannot see this visit / 0 logged',
  'W02 an unknown visit, another agency''s visit (both ways) and no id: the same words, no log row');

-- ===== G01-G04: the log =====
select is(pg_temp.logged('full'),
  pg_temp.one_log('k', 'visit.viewed', 'client', pg_temp.u('A1'), jsonb_build_object('visit', pg_temp.u('full'))),
  'G01 one log row: who, which client, which visit');
select is(pg_temp.logged('full owner'),
  pg_temp.one_log('a', 'visit.viewed', 'client', pg_temp.u('A1'), jsonb_build_object('visit', pg_temp.u('full'))),
  'G02 the next person''s view is logged as theirs');
select pg_temp.call('again', 'k', format('public.read_visit(%L)', pg_temp.u('full')));
select is(pg_temp.logged('again'),
  pg_temp.one_log('k', 'visit.viewed', 'client', pg_temp.u('A1'), jsonb_build_object('visit', pg_temp.u('full'))),
  'G03 looking again is logged again');

-- ===== X: who is refused, and no log means no data =====
select pg_temp.call('rv carer', 'c1', format('public.read_visit(%L)', pg_temp.u('full')));
select pg_temp.call('rv gone', 'kd', format('public.read_visit(%L)', pg_temp.u('full')));
select pg_temp.call('rv invited', 'ki', format('public.read_visit(%L)', pg_temp.u('full')));
select pg_temp.call('rv staff', 'ps', format('public.read_visit(%L)', pg_temp.u('full')));
select pg_temp.call('rv nobody', 'nobody', format('public.read_visit(%L)', pg_temp.u('full')));
select pg_temp.call('rv anon', 'anon', format('public.read_visit(%L)', pg_temp.u('full')));
select pg_temp.call('rv read only', 'k', format('public.read_visit(%L)', pg_temp.u('full')), 'read only');
select pg_temp.call('rv broken log', 'k', format('public.read_visit(%L)', pg_temp.u('full')), 'broken log');
select is(pg_temp.refused('rv carer'), 'Your role cannot see this / 0 logged',
  'X1 read_visit: a carer is refused');
select is(pg_temp.refused('rv gone'), 'Your access changed while this request was running / 0 logged',
  'X2 read_visit: a deactivated coordinator is refused');
select is(pg_temp.refused('rv staff'), 'You are not a member of an agency / 0 logged',
  'X3 read_visit: platform staff are refused');
select is(pg_temp.refused('rv nobody'), 'You must be signed in to see care records / 0 logged',
  'X4 read_visit: a signed-out caller is refused');
select is(pg_temp.refused('rv anon'), 'permission denied for function read_visit / 0 logged',
  'X5 read_visit: anon may not call it');
select matches(pg_temp.refused('rv read only'), '^cannot execute .* in a read-only transaction / 0 logged$',
  'X6 read_visit: a read-only request gives no data, because it cannot be logged');
select matches(pg_temp.refused('rv broken log'), 'violates check constraint "kharis_broken_log" / 0 logged$',
  'X7 read_visit: when the log cannot be written there is no data');
select is(pg_temp.refused('rv invited'), 'Your access changed while this request was running / 0 logged',
  'X8 read_visit: an invited coordinator, not active yet, is refused');

select ok(
  (select count(*) > 0 and not bool_or(e.details::text ~* 'zeb|quillfeather|marmalade|1933|51\.123456|carer|coord|unwell|location')
     from public.audit_events e where e.action like '%.viewed'),
  'G04 no log row holds a name, address, words, label, date of birth, reason or location');

select * from finish();
rollback;
