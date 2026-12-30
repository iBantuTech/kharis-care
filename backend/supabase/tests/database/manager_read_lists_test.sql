-- Task 19a: the manager lists (migration 39): list_visits, list_clients and
-- list_clients_to_schedule. The right rows, the days of the agency, nothing cut,
-- and exactly one log row for each call.
-- Rules: backend/docs/manager-reads.md. Fake data only. Everything rolls back.
begin;
create extension if not exists pgtap with schema extensions;
select plan(72);

-- ===== Temporary helpers (they disappear when the test ends) =====
-- Fake, deterministic ids from a short name.
create function pg_temp.u(n text) returns uuid language sql immutable as $$
  select md5('kharis-manager-lists-' || n)::uuid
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

-- The fake visits a list_visits answer holds, by short name, in the answer's order
-- ('none' for an empty list; null when there was no answer).
create table pg_temp.names (n text primary key, id uuid not null);
create function pg_temp.visits_of(p_k text) returns text language sql stable as $$
  select case when pg_temp.answer(p_k) is not null
              then coalesce(string_agg(coalesce(s.n, x.v ->> 'visit_id'), ' ' order by x.o), 'none') end
    from jsonb_array_elements(pg_temp.answer(p_k) -> 'visits') with ordinality x(v, o)
    left join pg_temp.names s on s.id = (x.v ->> 'visit_id')::uuid
$$;
-- The client names of a client list, in the answer's order.
create function pg_temp.clients_of(p_k text) returns text language sql stable as $$
  select string_agg(x.v ->> 'display_name', ', ' order by x.o)
    from jsonb_array_elements(pg_temp.answer(p_k) -> 'clients') with ordinality x(v, o)
$$;
-- One fake visit.
create function pg_temp.visit(n text, p text, client text, who text, by_who text, s timestamptz, e timestamptz)
returns void language sql as $$
  insert into pg_temp.names values (n, pg_temp.u(n));
  insert into public.visits (id, agency_id, client_id, assigned_member_id, planned_start, planned_end, created_by)
  values (pg_temp.u(n), pg_temp.u('agency' || p), pg_temp.u(client), pg_temp.mid(who), s, e, pg_temp.mid(by_who));
$$;

-- ===== Fake data =====
-- Agency A (London): owner a manages admin p and manager m; m manages
-- coordinators k, k2, kd (deactivated) and ki (invited); k manages carer c1; k2 manages c2.
-- Agency B (Auckland): owner b. ps is platform staff.
-- Clients: Zebrina One (k, active), Zebrina Two (k2, active), Zebrina Three (k, on
-- hold), Zebrina Four (k, discharged); Zebrina Bee in Agency B.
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
insert into public.clients (id, agency_id, display_name, date_of_birth, address_line1, town,
                            postcode, status, responsible_member_id)
select pg_temp.u(x.n), pg_temp.u('agency' || x.p), x.name, '1933-03-03', '9 Quillfeather Lane',
       'Quillfeather', 'ZZ9 9ZZ', x.status, pg_temp.mid(x.resp)
  from (values ('A1', 'A', 'Zebrina One',   'active',     'k'),
               ('A2', 'A', 'Zebrina Two',   'active',     'k2'),
               ('A3', 'A', 'Zebrina Three', 'on_hold',    'k'),
               ('A4', 'A', 'Zebrina Four',  'discharged', 'k'),
               ('B1', 'B', 'Zebrina Bee',   'active',     'b')) x(n, p, name, status, resp);

-- 12 January 2027 and after (winter: London time is UTC).
select pg_temp.visit('day', 'A', 'A1', 'c1', 'k', '2027-01-12 09:00+00', '2027-01-12 10:00+00');
select pg_temp.visit('cancelled', 'A', 'A2', 'c2', 'k2', '2027-01-12 14:00+00', '2027-01-12 15:00+00');
select pg_temp.visit('own', 'A', 'A1', 'k', 'k', '2027-01-12 16:00+00', '2027-01-12 17:00+00');
select pg_temp.visit('night', 'A', 'A1', 'c1', 'k', '2027-01-12 22:00+00', '2027-01-13 06:00+00');
select pg_temp.visit('to-midnight', 'A', 'A2', 'c2', 'k2', '2027-01-13 23:00+00', '2027-01-14 00:00+00');
select pg_temp.visit('from-midnight', 'A', 'A2', 'c2', 'k2', '2027-01-14 00:00+00', '2027-01-14 01:00+00');
select pg_temp.visit('full-day', 'A', 'A2', 'c2', 'k2', '2027-01-20 00:00+00', '2027-01-21 00:00+00');
select pg_temp.visit('late-day', 'A', 'A2', 'c2', 'k2', '2027-01-25 00:30+00', '2027-01-26 00:30+00');
select pg_temp.visit('other-agency', 'B', 'B1', 'b', 'b', '2027-01-12 09:00+00', '2027-01-12 10:00+00');
-- 28 March 2027: the clocks go forward, so the London day is 00:00 to 23:00 UTC.
select pg_temp.visit('spring-late', 'A', 'A1', 'c1', 'k', '2027-03-28 22:30+00', '2027-03-28 22:45+00');
select pg_temp.visit('spring-next', 'A', 'A1', 'c1', 'k', '2027-03-28 23:00+00', '2027-03-28 23:30+00');
-- 31 October 2027: the clocks go back, so the London day is 23:00 UTC the day
-- before to 00:00 UTC the day after (25 hours).
select pg_temp.visit('autumn-early', 'A', 'A1', 'c1', 'k', '2027-10-30 23:00+00', '2027-10-30 23:30+00');
select pg_temp.visit('autumn-late', 'A', 'A1', 'c1', 'k', '2027-10-31 23:30+00', '2027-10-31 23:45+00');

update public.visits set cancelled_at = '2027-01-11 08:00+00', cancelled_by = pg_temp.mid('k2'),
       cancel_reason = 'client_cancelled'
 where id = pg_temp.u('cancelled');

-- On 'day': a check-in and a check-out (raw location 51.123456); five tasks:
--   t1 done, then a newer answer (no correction) not done; t2 not done, corrected to done with an EARLIER phone time;
--   t3 no answer; t4 withdrawn, no answer; t5 withdrawn, not done.
-- Three notes, the second correcting the first.
insert into public.visit_events (id, agency_id, visit_id, membership_id, kind, occurred_at,
                                 latitude, longitude, accuracy_m, location_unavailable) values
  (pg_temp.u('in'), pg_temp.u('agencyA'), pg_temp.u('day'), pg_temp.mid('c1'), 'check_in',
   '2027-01-12 09:02+00', 51.123456, -0.123456, 10, false),
  (pg_temp.u('out'), pg_temp.u('agencyA'), pg_temp.u('day'), pg_temp.mid('c1'), 'check_out',
   '2027-01-12 09:58+00', 51.123456, -0.123456, 10, false);
insert into public.visit_tasks (id, agency_id, visit_id, label, area, created_by, withdrawn_at, withdrawn_by)
select pg_temp.u(x.n), pg_temp.u('agencyA'), pg_temp.u('day'), 'Marmalade ' || x.n, 'other', pg_temp.mid('k'),
       case when x.gone then now() end, case when x.gone then pg_temp.mid('k') end
  from (values ('t1', false), ('t2', false), ('t3', false), ('t4', true), ('t5', true)) x(n, gone);
insert into public.visit_task_results (id, agency_id, visit_id, visit_task_id, membership_id,
                                       outcome, reason, corrects, occurred_at)
select pg_temp.u(x.n), pg_temp.u('agencyA'), pg_temp.u('day'), pg_temp.u(x.t), pg_temp.mid('c1'),
       x.outcome, x.reason, pg_temp.u(x.corrects), x.at::timestamptz
  from (values ('r1', 't1', 'done',     null,              null, '2027-01-12 09:10+00'),
               ('r6', 't1', 'not_done', 'client_unwell',   null, '2027-01-12 09:25+00'),
               ('r2', 't2', 'not_done', 'client_declined', null, '2027-01-12 09:20+00'),
               ('r3', 't2', 'done',     null,              'r2', '2027-01-12 09:15+00'),
               ('r5', 't5', 'not_done', 'other',           null, '2027-01-12 09:30+00'))
       x(n, t, outcome, reason, corrects, at);
insert into public.visit_notes (id, agency_id, visit_id, membership_id, body, corrects, occurred_at)
select pg_temp.u(x.n), pg_temp.u('agencyA'), pg_temp.u('day'), pg_temp.mid('c1'), 'Marmalade words',
       pg_temp.u(x.corrects), '2027-01-12 09:40+00'
  from (values ('n1', null), ('n2', 'n1'), ('n3', null)) x(n, corrects);

select is(
  (select count(*) from public.visits where agency_id = pg_temp.u('agencyA'))::text || ' '
  || (select count(*) from public.clients where agency_id = pg_temp.u('agencyA')) || ' '
  || (select count(*) from public.visit_task_results where visit_id = pg_temp.u('day')),
  '12 4 5',
  'S01 (setup) the fake data is there: this must pass even before migration 39');

-- ===== L01-L08: list_visits, the rows =====
select pg_temp.call('day owner', 'a', 'public.list_visits(''2027-01-12'', 1)');
select pg_temp.call('day admin', 'p', 'public.list_visits(''2027-01-12'', 1)');
select pg_temp.call('day manager', 'm', 'public.list_visits(''2027-01-12'', 1)');
select pg_temp.call('day', 'k', 'public.list_visits(''2027-01-12'', 1)');
select pg_temp.call('day B', 'b', 'public.list_visits(''2027-01-12'', 1)');

select is(pg_temp.visits_of('day'), 'day cancelled own night',
  'L01 a coordinator gets every visit of the agency that day, other branches and the cancelled one included, in time order');
select is(pg_temp.visits_of('day owner') || ' / ' || pg_temp.visits_of('day admin') || ' / '
          || pg_temp.visits_of('day manager'),
  'day cancelled own night / day cancelled own night / day cancelled own night',
  'L02 the owner, an admin and a manager get the same');
select is(pg_temp.visits_of('day B'), 'other-agency',
  'L03 another agency''s owner gets only their own agency''s visit');
select is(pg_temp.answer('day') -> 'visits' -> 0,
  jsonb_build_object(
    'visit_id', pg_temp.u('day'), 'client_id', pg_temp.u('A1'), 'client_name', 'Zebrina One',
    'assigned_member_id', pg_temp.mid('c1'), 'assigned_name', 'Carer One',
    'planned_start', '2027-01-12 09:00+00'::timestamptz, 'planned_end', '2027-01-12 10:00+00'::timestamptz,
    'cancelled_at', null,
    'check_in_at', '2027-01-12 09:02+00'::timestamptz, 'check_out_at', '2027-01-12 09:58+00'::timestamptz,
    'tasks_done', 1, 'tasks_not_done', 2, 'tasks_unanswered', 1, 'notes', 2),
  'L04 one visit has exactly these 14 values: each task counts once, by its current answer; a withdrawn task counts only '
  'when it was answered, a corrected note counts once');
select is(pg_temp.answer('day') -> 'visits' -> 1,
  jsonb_build_object(
    'visit_id', pg_temp.u('cancelled'), 'client_id', pg_temp.u('A2'), 'client_name', 'Zebrina Two',
    'assigned_member_id', pg_temp.mid('c2'), 'assigned_name', 'Carer Two',
    'planned_start', '2027-01-12 14:00+00'::timestamptz, 'planned_end', '2027-01-12 15:00+00'::timestamptz,
    'cancelled_at', '2027-01-11 08:00+00'::timestamptz, 'check_in_at', null, 'check_out_at', null,
    'tasks_done', 0, 'tasks_not_done', 0, 'tasks_unanswered', 0, 'notes', 0),
  'L05 a cancelled visit with nothing on it: marked cancelled, no times, all counts 0');
select is(pg_temp.answer('day') - 'visits',
  jsonb_build_object('from', '2027-01-12', 'days', 1, 'time_zone', 'Europe/London'),
  'L06 the list says which days it covers and the agency''s time zone');
select ok(pg_temp.answer('day') is not null
          and pg_temp.answer('day')::text !~* 'quillfeather|1933|marmalade|51\.123456|ZZ9',
  'L07 the list holds no address, date of birth, words, label or location');
select is(pg_temp.answer('day') -> 'visits' -> 2 ->> 'assigned_name', 'Coord One',
  'L08 a visit the coordinator does themselves is on the list too');

-- ===== D01-D17: list_visits, the days =====
select pg_temp.call('13', 'k', 'public.list_visits(''2027-01-13'', 1)');
select pg_temp.call('14', 'k', 'public.list_visits(''2027-01-14'', 1)');
select pg_temp.call('15', 'k', 'public.list_visits(''2027-01-15'', 1)');
select pg_temp.call('20', 'k', 'public.list_visits(''2027-01-20'', 1)');
select pg_temp.call('21', 'k', 'public.list_visits(''2027-01-21'', 1)');
select pg_temp.call('25', 'k', 'public.list_visits(''2027-01-25'', 1)');
select pg_temp.call('26', 'k', 'public.list_visits(''2027-01-26'', 1)');
select pg_temp.call('12 for 3', 'k', 'public.list_visits(''2027-01-12'', 3)');
select pg_temp.call('6 for 7', 'k', 'public.list_visits(''2027-01-06'', 7)');
select pg_temp.call('spring', 'k', 'public.list_visits(''2027-03-28'', 1)');
select pg_temp.call('spring next', 'k', 'public.list_visits(''2027-03-29'', 1)');
select pg_temp.call('autumn before', 'k', 'public.list_visits(''2027-10-30'', 1)');
select pg_temp.call('autumn', 'k', 'public.list_visits(''2027-10-31'', 1)');
select pg_temp.call('autumn next', 'k', 'public.list_visits(''2027-11-01'', 1)');
select pg_temp.call('today', 'b', 'public.list_visits()');

select is(pg_temp.visits_of('13'), 'night to-midnight',
  'D01 last night''s visit is on this morning''s list too');
select is(pg_temp.visits_of('14'), 'from-midnight',
  'D02 a visit that ends exactly at midnight is not on the next day; one that starts then is');
select is(pg_temp.visits_of('15'), 'none', 'D03 an empty day gives an empty list, not an error');
select is(pg_temp.visits_of('20') || ' / ' || pg_temp.visits_of('21'), 'full-day / none',
  'D04 a 24-hour visit from midnight to midnight is on its own day only');
select is(pg_temp.visits_of('12 for 3'), 'day cancelled own night to-midnight from-midnight',
  'D05 three days: each visit once, a visit over midnight included');
select is(pg_temp.visits_of('6 for 7'), 'day cancelled own night',
  'D06 seven days: the last day is the 12th, not the 13th');
select is(pg_temp.visits_of('spring') || ' / ' || pg_temp.visits_of('spring next'),
  'spring-late / spring-next',
  'D07 the clocks go forward: 23:30 London time is still that day, midnight is the next');
select is(pg_temp.visits_of('autumn before') || ' / ' || pg_temp.visits_of('autumn') || ' / '
          || pg_temp.visits_of('autumn next'),
  'none / autumn-early autumn-late / none',
  'D08 the clocks go back: all 25 hours belong to that day');
select is(pg_temp.answer('today') - 'visits',
  jsonb_build_object('from', (now() at time zone 'Pacific/Auckland')::date, 'days', 1,
                     'time_zone', 'Pacific/Auckland'),
  'D09 without a date it is today, where the agency is');

set local timezone = 'America/New_York';
select pg_temp.call('other clock', 'k', 'public.list_visits(''2027-01-13'', 1)');
set local timezone = 'UTC';
select is(pg_temp.visits_of('other clock'), 'night to-midnight',
  'D10 the days are the agency''s, whatever time zone the connection uses');

select pg_temp.call('0 days', 'k', 'public.list_visits(''2027-01-12'', 0)');
select pg_temp.call('8 days', 'k', 'public.list_visits(''2027-01-12'', 8)');
select pg_temp.call('null days', 'k', 'public.list_visits(''2027-01-12'', null)');
select pg_temp.call('endless', 'k', 'public.list_visits(''infinity'', 1)');
select pg_temp.call('far', 'k', 'public.list_visits(''2101-01-01'', 1)');
select pg_temp.call('long ago', 'k', 'public.list_visits(''1999-12-31'', 1)');
select is(pg_temp.refused('0 days'), 'Choose 1 to 7 days / 0 logged', 'D11 0 days is refused');
select is(pg_temp.refused('8 days'), 'Choose 1 to 7 days / 0 logged', 'D12 8 days is refused');
select is(pg_temp.refused('null days'), 'Choose 1 to 7 days / 0 logged', 'D13 no number of days is refused');
select is(pg_temp.refused('endless'), 'Choose a real date / 0 logged', 'D14 an endless date is refused');
select is(pg_temp.refused('far'), 'Choose a real date / 0 logged', 'D15 a date after 2100 is refused');
select is(pg_temp.refused('long ago'), 'Choose a real date / 0 logged', 'D16 a date before 2000 is refused');
select is(pg_temp.visits_of('25') || ' / ' || pg_temp.visits_of('26'), 'late-day / late-day',
  'D17 a 24-hour visit from 00:30 to 00:30 is on both days (the longest visit there can be)');

-- ===== C01-C08: the two client lists =====
select pg_temp.call('clients', 'k', 'public.list_clients()');
select pg_temp.call('clients owner', 'a', 'public.list_clients()');
select pg_temp.call('clients B', 'b', 'public.list_clients()');
select pg_temp.call('schedule', 'k', 'public.list_clients_to_schedule()');
select pg_temp.call('schedule k2', 'k2', 'public.list_clients_to_schedule()');
select pg_temp.call('schedule manager', 'm', 'public.list_clients_to_schedule()');
select pg_temp.call('schedule admin', 'p', 'public.list_clients_to_schedule()');

select is(pg_temp.clients_of('clients'), 'Zebrina Four, Zebrina One, Zebrina Three, Zebrina Two',
  'C01 list_clients: a coordinator finds every client of the agency: on hold, discharged and other branches too');
select is(pg_temp.clients_of('clients owner'), 'Zebrina Four, Zebrina One, Zebrina Three, Zebrina Two',
  'C02 list_clients: the owner gets the same');
select is(pg_temp.clients_of('clients B'), 'Zebrina Bee',
  'C03 list_clients: another agency gets only its own');
select is(pg_temp.answer('clients') -> 'clients' -> 0,
  jsonb_build_object('client_id', pg_temp.u('A4'), 'display_name', 'Zebrina Four', 'status', 'discharged',
                     'responsible_member_id', pg_temp.mid('k'), 'responsible_name', 'Coord One'),
  'C04 list_clients: exactly these 5 values, no address or date of birth');
select is(pg_temp.answer('schedule'),
  jsonb_build_object('clients', jsonb_build_array(
    jsonb_build_object('client_id', pg_temp.u('A1'), 'display_name', 'Zebrina One'))),
  'C05 list_clients_to_schedule: only the active clients of the coordinator''s own branch, id and name');
select is(pg_temp.clients_of('schedule manager'), 'Zebrina One, Zebrina Two',
  'C06 list_clients_to_schedule: the manager gets both branches below them');
select is(pg_temp.answer('schedule admin'), '{"clients": []}'::jsonb,
  'C07 list_clients_to_schedule: an admin with nobody below them gets an empty list');

-- Ask add_visit itself, for every client of Agency A: it must accept exactly
-- the clients on the list. Every visit made here is undone.
create function pg_temp.add_visit_accepts(who text) returns text language plpgsql as $$
declare c record; names text[] := '{}';
begin
  for c in select x.id, x.display_name from public.clients x
            where x.agency_id = pg_temp.u('agencyA') order by x.display_name loop
    begin
      perform pg_temp.do_as(who, format('select public.add_visit(%L, %L, %L, %L)', c.id, pg_temp.mid(who),
        '2027-02-01 09:00+00', '2027-02-01 10:00+00'));
      raise exception 'kharis-test-undo';
    exception when others then
      if sqlerrm = 'kharis-test-undo' then names := names || c.display_name; end if;
    end;
    reset role;
    perform set_config('request.jwt.claims', '', true);
  end loop;
  return array_to_string(names, ', ');
end $$;
select is(pg_temp.clients_of('schedule') || ' / ' || pg_temp.clients_of('schedule k2') || ' / '
          || pg_temp.clients_of('schedule manager'),
  pg_temp.add_visit_accepts('k') || ' / ' || pg_temp.add_visit_accepts('k2') || ' / '
  || pg_temp.add_visit_accepts('m'),
  'C08 list_clients_to_schedule gives exactly the clients add_visit accepts, for three people');

-- ===== F01-F02: how the functions are made =====
select is(
  (select string_agg(concat_ws(' ', p.proname, p.provolatile, p.prosecdef, p.proconfig), ', '
                     order by p.proname::text collate "C")
     from pg_proc p
    where p.pronamespace = 'public'::regnamespace
      and p.proname in ('list_clients', 'list_clients_to_schedule', 'list_visits', 'read_client', 'read_visit')),
  (select string_agg(concat_ws(' ', n, 'v', true, array['search_path=""']), ', ' order by n collate "C")
     from unnest(array['list_clients', 'list_clients_to_schedule', 'list_visits', 'read_client', 'read_visit']) n),
  'F01 the five read functions are volatile (they write the log), security definer, with an empty search_path');
select is(
  (select string_agg(concat_ws(' ', p.proname, p.proname = 'manager_reader' or p.provolatile = 'v', p.prosecdef,
                               p.proconfig), ', ' order by p.proname::text collate "C")
     from pg_proc p
    where p.pronamespace = 'private'::regnamespace and p.proname in ('log_view', 'manager_reader')),
  (select string_agg(concat_ws(' ', n, true, true, array['search_path=""']), ', ' order by n collate "C")
     from unnest(array['log_view', 'manager_reader']) n),
  'F02 so are the two helpers (manager_reader only reads, so it may be stable)');

-- ===== G01-G07: the log =====
select is(pg_temp.logged('day'),
  pg_temp.one_log('k', 'visit_list.viewed', 'agency', pg_temp.u('agencyA'),
    '{"from": "2027-01-12", "days": 1, "rows": 4}'),
  'G01 list_visits leaves one log row: who, which days, how many visits');
select is(pg_temp.logged('15'),
  pg_temp.one_log('k', 'visit_list.viewed', 'agency', pg_temp.u('agencyA'),
    '{"from": "2027-01-15", "days": 1, "rows": 0}'),
  'G02 an empty list is logged too');
select is(pg_temp.logged('today'),
  pg_temp.one_log('b', 'visit_list.viewed', 'agency', pg_temp.u('agencyB'),
    jsonb_build_object('from', (now() at time zone 'Pacific/Auckland')::date, 'days', 1, 'rows',
                       jsonb_array_length(pg_temp.answer('today') -> 'visits'))),
  'G03 without a date, the log holds the real date');
select is(pg_temp.logged('clients'),
  pg_temp.one_log('k', 'client_list.viewed', 'agency', pg_temp.u('agencyA'), '{"kind": "all", "rows": 4}'),
  'G04 list_clients leaves one log row');
select is(pg_temp.logged('schedule'),
  pg_temp.one_log('k', 'client_list.viewed', 'agency', pg_temp.u('agencyA'), '{"kind": "schedule", "rows": 1}'),
  'G05 list_clients_to_schedule leaves one log row');
select is(pg_temp.logged('schedule admin'),
  pg_temp.one_log('p', 'client_list.viewed', 'agency', pg_temp.u('agencyA'), '{"kind": "schedule", "rows": 0}'),
  'G06 an empty client list is logged too');

-- ===== X, Y, Z: who is refused, and no log means no data =====
select pg_temp.call('lv carer', 'c1', 'public.list_visits(''2027-01-12'', 1)');
select pg_temp.call('lv gone', 'kd', 'public.list_visits(''2027-01-12'', 1)');
select pg_temp.call('lv invited', 'ki', 'public.list_visits(''2027-01-12'', 1)');
select pg_temp.call('lv staff', 'ps', 'public.list_visits(''2027-01-12'', 1)');
select pg_temp.call('lv nobody', 'nobody', 'public.list_visits(''2027-01-12'', 1)');
select pg_temp.call('lv anon', 'anon', 'public.list_visits(''2027-01-12'', 1)');
select pg_temp.call('lv read only', 'k', 'public.list_visits(''2027-01-12'', 1)', 'read only');
select pg_temp.call('lv broken log', 'k', 'public.list_visits(''2027-01-12'', 1)', 'broken log');
select is(pg_temp.refused('lv carer'), 'Your role cannot see this / 0 logged',
  'X1 list_visits: a carer is refused');
select is(pg_temp.refused('lv gone'), 'Your access changed while this request was running / 0 logged',
  'X2 list_visits: a deactivated coordinator is refused');
select is(pg_temp.refused('lv staff'), 'You are not a member of an agency / 0 logged',
  'X3 list_visits: platform staff are refused');
select is(pg_temp.refused('lv nobody'), 'You must be signed in to see care records / 0 logged',
  'X4 list_visits: a signed-out caller is refused');
select is(pg_temp.refused('lv anon'), 'permission denied for function list_visits / 0 logged',
  'X5 list_visits: anon may not call it');
select matches(pg_temp.refused('lv read only'), '^cannot execute .* in a read-only transaction / 0 logged$',
  'X6 list_visits: a read-only request gives no data, because it cannot be logged');
select matches(pg_temp.refused('lv broken log'), 'violates check constraint "kharis_broken_log" / 0 logged$',
  'X7 list_visits: when the log cannot be written there is no data');
select is(pg_temp.refused('lv invited'), 'Your access changed while this request was running / 0 logged',
  'X8 list_visits: an invited coordinator, not active yet, is refused');

select pg_temp.call('lc carer', 'c1', 'public.list_clients()');
select pg_temp.call('lc gone', 'kd', 'public.list_clients()');
select pg_temp.call('lc invited', 'ki', 'public.list_clients()');
select pg_temp.call('lc staff', 'ps', 'public.list_clients()');
select pg_temp.call('lc nobody', 'nobody', 'public.list_clients()');
select pg_temp.call('lc anon', 'anon', 'public.list_clients()');
select pg_temp.call('lc read only', 'k', 'public.list_clients()', 'read only');
select pg_temp.call('lc broken log', 'k', 'public.list_clients()', 'broken log');
select is(pg_temp.refused('lc carer'), 'Your role cannot see this / 0 logged',
  'Y1 list_clients: a carer is refused');
select is(pg_temp.refused('lc gone'), 'Your access changed while this request was running / 0 logged',
  'Y2 list_clients: a deactivated coordinator is refused');
select is(pg_temp.refused('lc staff'), 'You are not a member of an agency / 0 logged',
  'Y3 list_clients: platform staff are refused');
select is(pg_temp.refused('lc nobody'), 'You must be signed in to see care records / 0 logged',
  'Y4 list_clients: a signed-out caller is refused');
select is(pg_temp.refused('lc anon'), 'permission denied for function list_clients / 0 logged',
  'Y5 list_clients: anon may not call it');
select matches(pg_temp.refused('lc read only'), '^cannot execute .* in a read-only transaction / 0 logged$',
  'Y6 list_clients: a read-only request gives no data, because it cannot be logged');
select matches(pg_temp.refused('lc broken log'), 'violates check constraint "kharis_broken_log" / 0 logged$',
  'Y7 list_clients: when the log cannot be written there is no data');
select is(pg_temp.refused('lc invited'), 'Your access changed while this request was running / 0 logged',
  'Y8 list_clients: an invited coordinator, not active yet, is refused');

select pg_temp.call('ls carer', 'c1', 'public.list_clients_to_schedule()');
select pg_temp.call('ls gone', 'kd', 'public.list_clients_to_schedule()');
select pg_temp.call('ls invited', 'ki', 'public.list_clients_to_schedule()');
select pg_temp.call('ls staff', 'ps', 'public.list_clients_to_schedule()');
select pg_temp.call('ls nobody', 'nobody', 'public.list_clients_to_schedule()');
select pg_temp.call('ls anon', 'anon', 'public.list_clients_to_schedule()');
select pg_temp.call('ls read only', 'k', 'public.list_clients_to_schedule()', 'read only');
select pg_temp.call('ls broken log', 'k', 'public.list_clients_to_schedule()', 'broken log');
select is(pg_temp.refused('ls carer'), 'Your role cannot see this / 0 logged',
  'Z1 list_clients_to_schedule: a carer is refused');
select is(pg_temp.refused('ls gone'), 'Your access changed while this request was running / 0 logged',
  'Z2 list_clients_to_schedule: a deactivated coordinator is refused');
select is(pg_temp.refused('ls staff'), 'You are not a member of an agency / 0 logged',
  'Z3 list_clients_to_schedule: platform staff are refused');
select is(pg_temp.refused('ls nobody'), 'You must be signed in to see care records / 0 logged',
  'Z4 list_clients_to_schedule: a signed-out caller is refused');
select is(pg_temp.refused('ls anon'), 'permission denied for function list_clients_to_schedule / 0 logged',
  'Z5 list_clients_to_schedule: anon may not call it');
select matches(pg_temp.refused('ls read only'), '^cannot execute .* in a read-only transaction / 0 logged$',
  'Z6 list_clients_to_schedule: a read-only request gives no data, because it cannot be logged');
select matches(pg_temp.refused('ls broken log'), 'violates check constraint "kharis_broken_log" / 0 logged$',
  'Z7 list_clients_to_schedule: when the log cannot be written there is no data');
select is(pg_temp.refused('ls invited'), 'Your access changed while this request was running / 0 logged',
  'Z8 list_clients_to_schedule: an invited coordinator, not active yet, is refused');

-- ===== B01-B05: nothing is ever cut =====
-- More rows than the API gives for a function that returns rows (1,000).
insert into public.visits (agency_id, client_id, assigned_member_id, planned_start, planned_end, created_by)
select pg_temp.u('agencyA'), pg_temp.u('A1'), pg_temp.mid('c1'), '2028-05-01 09:00+00', '2028-05-01 10:00+00',
       pg_temp.mid('k') from generate_series(1, 5000);
select pg_temp.call('5000', 'k', 'public.list_visits(''2028-05-01'', 1)');
insert into public.visits (agency_id, client_id, assigned_member_id, planned_start, planned_end, created_by)
values (pg_temp.u('agencyA'), pg_temp.u('A1'), pg_temp.mid('c1'), '2028-05-01 09:00+00', '2028-05-01 10:00+00',
        pg_temp.mid('k'));
select pg_temp.call('5001', 'k', 'public.list_visits(''2028-05-01'', 1)');
insert into public.clients (agency_id, display_name, date_of_birth, address_line1, town, postcode, responsible_member_id)
select pg_temp.u('agencyB'), 'Zebrina ' || g, '1933-03-03', '9 Quillfeather Lane', 'Quillfeather', 'ZZ9 9ZZ',
       pg_temp.mid('b') from generate_series(1, 4999) g;
select pg_temp.call('5000 clients', 'b', 'public.list_clients()');
select pg_temp.call('5000 to schedule', 'b', 'public.list_clients_to_schedule()');
insert into public.clients (agency_id, display_name, date_of_birth, address_line1, town, postcode, responsible_member_id)
values (pg_temp.u('agencyB'), 'Zebrina Last', '1933-03-03', '9 Quillfeather Lane', 'Quillfeather', 'ZZ9 9ZZ',
        pg_temp.mid('b'));
select pg_temp.call('5001 clients', 'b', 'public.list_clients()');
select pg_temp.call('5001 to schedule', 'b', 'public.list_clients_to_schedule()');

select is(jsonb_array_length(pg_temp.answer('5000') -> 'visits')::text || ' '
          || (pg_temp.logged('5000') #>> '{row,details,rows}'),
  '5000 5000',
  'B01 5,000 visits all arrive in one answer, and the log counts 5,000');
select is(pg_temp.refused('5001'), 'Choose fewer days / 0 logged',
  'B02 5,001 visits are refused, not cut');
select is(jsonb_array_length(pg_temp.answer('5000 clients') -> 'clients')::text || ' '
          || jsonb_array_length(pg_temp.answer('5000 to schedule') -> 'clients'),
  '5000 5000',
  'B03 5,000 clients all arrive in both client lists');
select is(pg_temp.refused('5001 clients'), 'Too many clients for one list / 0 logged',
  'B04 list_clients: 5,001 clients are refused, not cut');
select is(pg_temp.refused('5001 to schedule'), 'Too many clients for one list / 0 logged',
  'B05 list_clients_to_schedule: 5,001 clients are refused, not cut');

select ok(
  (select count(*) > 0 and not bool_or(e.details::text ~* 'zebrina|quillfeather|marmalade|1933|51\.123456|carer|coord')
     from public.audit_events e where e.action like '%.viewed'),
  'G07 no log row of any view holds a name, address, words, label, date of birth or location');

select * from finish();
rollback;
