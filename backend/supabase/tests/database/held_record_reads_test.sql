-- Task 19a: held records for managers (migration 40): list_held_records (no
-- content, in pages) and read_held_record (one record with its content). Only
-- people strictly above the author, and exactly one log row for each call.
-- Rules: backend/docs/manager-reads.md. Fake data only. Everything rolls back.
begin;
create extension if not exists pgtap with schema extensions;
select plan(55);

-- ===== Temporary helpers (they disappear when the test ends) =====
-- Fake, deterministic ids from a short name.
create function pg_temp.u(n text) returns uuid language sql immutable as $$
  select md5('kharis-held-reads-' || n)::uuid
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

-- The fake held records of a list, by short name, in the list's order ('none'
-- for an empty list; null when there was no answer).
create table pg_temp.names (n text primary key, id uuid not null);
create function pg_temp.records_of(p_k text) returns text language sql stable as $$
  select case when pg_temp.answer(p_k) is not null
              then coalesce(string_agg(coalesce(s.n, x.v ->> 'held_id'), ' ' order by x.o), 'none') end
    from jsonb_array_elements(pg_temp.answer(p_k) -> 'records') with ordinality x(v, o)
    left join pg_temp.names s on s.id = (x.v ->> 'held_id')::uuid
$$;
-- One fake held record. A decided one was decided by Coord One.
create function pg_temp.held(n text, p text, author text, kind text, client text, reason text, at timestamptz,
                             payload jsonb, p_status text default 'held')
returns void language sql as $$
  insert into pg_temp.names values (n, pg_temp.u(n));
  insert into public.held_records (id, agency_id, membership_id, target_table, record_id, payload, client_id,
                                   reason_code, received_at, status, decided_by, decided_at,
                                   dismiss_reason, dismiss_note)
  values (pg_temp.u(n), pg_temp.u('agency' || p), pg_temp.mid(author), kind, pg_temp.u('record ' || n), payload,
          pg_temp.u(client), reason, at, p_status,
          case when p_status <> 'held' then pg_temp.mid('k') end,
          case when p_status <> 'held' then timestamptz '2027-01-20 12:00+00' end,
          case when p_status = 'dismissed' then 'other' end,
          case when p_status = 'dismissed' then 'Marmalade decision' end);
$$;

-- ===== Fake data =====
-- Agency A: owner a manages admin p and manager m; m manages coordinators k, k2,
-- kd (deactivated) and ki (invited); k manages carers c1 and c3 (deactivated);
-- k2 manages c2. Agency B: owner b manages carer cb. ps is platform staff.
insert into auth.users (id, email)
select pg_temp.u(n), n || '@test.local'
  from unnest(array['a', 'p', 'm', 'k', 'k2', 'kd', 'ki', 'c1', 'c2', 'c3', 'b', 'cb', 'ps']) n;
insert into private.platform_staff (user_id) values (pg_temp.u('ps'));
insert into public.agencies (id, name, country_code, time_zone) values
  (pg_temp.u('agencyA'), 'Agency A', 'GB', 'Europe/London'),
  (pg_temp.u('agencyB'), 'Agency B', 'GB', 'Europe/London');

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
  perform pg_temp.do_as('k', format('select public.add_member(%L, %L, %L)', pg_temp.u('c3'), 'carer', 'Carer Three'));
  perform pg_temp.do_as('k2', format('select public.add_member(%L, %L, %L)', pg_temp.u('c2'), 'carer', 'Carer Two'));
  perform pg_temp.do_as('b', format('select public.add_member(%L, %L, %L)', pg_temp.u('cb'), 'carer', 'Carer Bee'));
  perform pg_temp.do_as('m', format('select public.deactivate_member(%L)', pg_temp.mid('kd')));
  perform pg_temp.do_as('k', format('select public.deactivate_member(%L)', pg_temp.mid('c3')));
  -- Nothing makes an invited member yet (the invite flow comes later).
  update public.memberships set status = 'invited' where id = pg_temp.mid('ki');
end $$;
insert into public.clients (id, agency_id, display_name, date_of_birth, address_line1, town,
                            postcode, status, responsible_member_id)
select pg_temp.u(x.n), pg_temp.u('agencyA'), x.name, '1933-03-03', '9 Quillfeather Lane',
       'Quillfeather', 'ZZ9 9ZZ', x.status, pg_temp.mid(x.resp)
  from (values ('A1', 'Zebrina One', 'active', 'k'), ('A2', 'Zebrina Two', 'active', 'k2'),
               ('A5', 'Zebrina Five', 'discharged', 'k')) x(n, name, status, resp);

-- Waiting, in the order they arrived. h2 is about a visit nobody knows, so it has
-- no client. c3 is deactivated. h4, h6 and h7 are by a coordinator, the owner and
-- the manager.
select pg_temp.held('h1', 'A', 'c1', 'visit_events', 'A1', 'already_recorded', '2027-01-10 08:00:00.123456+00',
                    '{"kind": "check_in", "latitude": 51.123456, "longitude": -0.123456}');
select pg_temp.held('h2', 'A', 'c1', 'visit_notes', null, 'visit_not_assigned', '2027-01-10 09:00+00',
                    '{"text_removed": true}');
select pg_temp.held('h3', 'A', 'c3', 'visit_notes', 'A2', 'author_not_active', '2027-01-10 10:00+00',
                    '{"body": "Marmalade words"}');
select pg_temp.held('h4', 'A', 'k', 'visit_notes', 'A1', 'access_changed', '2027-01-10 11:00+00', '{"body": "Marmalade k"}');
select pg_temp.held('h5', 'A', 'c2', 'visit_task_results', 'A2', 'invalid_record', '2027-01-10 12:00+00', '{"outcome": "done"}');
select pg_temp.held('h6', 'A', 'a', 'visit_notes', 'A1', 'invalid_record', '2027-01-10 13:00+00', '{"body": "Marmalade a"}');
select pg_temp.held('h7', 'A', 'm', 'visit_notes', 'A1', 'invalid_record', '2027-01-10 14:00+00', '{"body": "Marmalade m"}');
select pg_temp.held('hb', 'B', 'cb', 'sync_probe', null, 'author_not_active', '2027-01-10 08:00+00', '{"note": "Marmalade b"}');
-- Decided. The client of e1 is erased below.
select pg_temp.held('d1', 'A', 'c1', 'visit_notes', 'A1', 'author_not_active', '2027-01-08 08:00+00', '{"body": "Marmalade d1"}', 'accepted');
select pg_temp.held('d2', 'A', 'c1', 'visit_notes', 'A1', 'author_not_active', '2027-01-09 08:00+00', '{"body": "Marmalade d2"}', 'accepted');
select pg_temp.held('x1', 'A', 'c1', 'visit_notes', 'A1', 'author_not_active', '2027-01-07 08:00+00', '{"body": "Marmalade x1"}', 'dismissed');
select pg_temp.held('e1', 'A', 'c1', 'visit_notes', 'A5', 'author_not_active', '2027-01-06 08:00+00', '{"body": "Marmalade e1"}', 'dismissed');
select private.erase_client(pg_temp.u('A5'), 'ERASE-2027-019');

select is(
  (select string_agg(x.status || ' ' || x.c, ', ' order by x.status)
     from (select h.status, count(*) as c from public.held_records h
            where h.agency_id = pg_temp.u('agencyA') group by h.status) x)
  || ' / ' || (select (h.payload is null and h.client_id is null and h.dismiss_note is null)::text
                 from public.held_records h where h.id = pg_temp.u('e1')),
  'accepted 2, dismissed 2, held 7 / true',
  'S01 (setup) the fake data is there and one client was erased: this must pass even before migration 40');

-- ===== L01-L11: list_held_records =====
select pg_temp.call('k', 'k', 'public.list_held_records()');
select pg_temp.call('k2', 'k2', 'public.list_held_records()');
select pg_temp.call('m', 'm', 'public.list_held_records()');
select pg_temp.call('a', 'a', 'public.list_held_records()');
select pg_temp.call('p', 'p', 'public.list_held_records()');
select pg_temp.call('b', 'b', 'public.list_held_records()');
select pg_temp.call('accepted', 'k', 'public.list_held_records(''accepted'')');
select pg_temp.call('dismissed', 'k', 'public.list_held_records(''dismissed'')');
select pg_temp.call('bad status', 'k', 'public.list_held_records(''rubbish'')');
select pg_temp.call('null status', 'k', 'public.list_held_records(null)');

select is(pg_temp.records_of('k'), 'h1 h2 h3',
  'L01 a coordinator gets the waiting records of their carers, a deactivated one included, oldest first; not their own, not another branch');
select is(pg_temp.records_of('k2'), 'h5', 'L02 the coordinator of the other branch gets only that branch');
select is(pg_temp.records_of('m'), 'h1 h2 h3 h4 h5',
  'L03 the manager gets both branches and the coordinator''s record; not their own, not the owner''s');
select is(pg_temp.records_of('a'), 'h1 h2 h3 h4 h5 h7',
  'L04 the owner gets everybody''s but their own');
select is(pg_temp.answer('p'), '{"total": 0, "records": [], "next": null}'::jsonb,
  'L05 an admin with nobody below them gets an empty list, not an error');
select is(pg_temp.records_of('b'), 'hb', 'L06 another agency''s owner gets only their own agency''s');
select is(pg_temp.answer('k') -> 'records' -> 0,
  jsonb_build_object('held_id', pg_temp.u('h1'), 'author_member_id', pg_temp.mid('c1'), 'author_name', 'Carer One',
    'target_table', 'visit_events', 'reason_code', 'already_recorded', 'status', 'held',
    'received_at', '2027-01-10 08:00:00.123456+00'::timestamptz, 'decided_at', null),
  'L07 one record on the list has exactly these 8 values: no content');
select is(pg_temp.answer('k') - 'records', '{"total": 3, "next": null}'::jsonb,
  'L08 the list says how many there are, and that there is no next page');
select is(pg_temp.records_of('accepted') || ' / ' || pg_temp.records_of('dismissed'), 'd2 d1 / x1 e1',
  'L09 accepted and dismissed records are lists of their own, newest first');
select is(pg_temp.refused('bad status') || ', ' || pg_temp.refused('null status'),
  'Unknown status / 0 logged, Unknown status / 0 logged',
  'L10 any other status, or none, is refused');
select ok(
  (select count(*) = 8 and bool_and(c.answer is not null
          and c.answer::text !~* 'marmalade|51\.123456|zebrina|quillfeather|payload|note"|client_id'
          and strpos(c.answer::text, pg_temp.u('A1')::text) = 0
          and strpos(c.answer::text, pg_temp.u('A2')::text) = 0)
     from pg_temp.calls c where c.k in ('k', 'k2', 'm', 'a', 'p', 'b', 'accepted', 'dismissed')),
  'L11 no list holds any content, a decision note, or a client''s id or name');

-- ===== R01-R09: read_held_record =====
select pg_temp.call('read ' || n, 'k', format('public.read_held_record(%L)', pg_temp.u(n)))
  from unnest(array['h1', 'h2', 'h3', 'x1', 'e1', 'h4', 'h5', 'h7', 'hb', 'nobody knows']) n;
select pg_temp.call('read null', 'k', 'public.read_held_record(null)');

select is(pg_temp.answer('read h1'),
  jsonb_build_object('id', pg_temp.u('h1'), 'agency_id', pg_temp.u('agencyA'), 'membership_id', pg_temp.mid('c1'),
    'author_name', 'Carer One', 'target_table', 'visit_events', 'record_id', pg_temp.u('record h1'),
    'payload', '{"kind": "check_in", "latitude": 51.123456, "longitude": -0.123456}'::jsonb,
    'reason_code', 'already_recorded', 'status', 'held', 'received_at', '2027-01-10 08:00:00.123456+00'::timestamptz,
    'decided_by', null, 'decided_by_name', null, 'decided_at', null, 'dismiss_reason', null, 'dismiss_note', null),
  'R01 a waiting record: the 13 columns, the author''s name and an empty decision; the client''s id is not there');
select is(pg_temp.answer('read x1'),
  jsonb_build_object('id', pg_temp.u('x1'), 'agency_id', pg_temp.u('agencyA'), 'membership_id', pg_temp.mid('c1'),
    'author_name', 'Carer One', 'target_table', 'visit_notes', 'record_id', pg_temp.u('record x1'),
    'payload', '{"body": "Marmalade x1"}'::jsonb,
    'reason_code', 'author_not_active', 'status', 'dismissed', 'received_at', '2027-01-07 08:00+00'::timestamptz,
    'decided_by', pg_temp.mid('k'), 'decided_by_name', 'Coord One', 'decided_at', '2027-01-20 12:00+00'::timestamptz,
    'dismiss_reason', 'other', 'dismiss_note', 'Marmalade decision'),
  'R02 a dismissed record also says who decided, when and why');
select is(pg_temp.answer('read e1') -> 'payload', 'null'::jsonb,
  'R03 after the client was erased the record can still be opened, without its content');
select is(pg_temp.answer('read h3') ->> 'author_name', 'Carer Three',
  'R04 a deactivated carer''s record can be opened');
select is(pg_temp.refused('read h4'), 'You cannot see this record / 0 logged',
  'R05 a coordinator cannot open their own held record here');
select is(pg_temp.refused('read h5') || ', ' || pg_temp.refused('read h7'),
  'You cannot see this record / 0 logged, You cannot see this record / 0 logged',
  'R06 nor one from another branch, nor one by somebody above them');
select is(pg_temp.refused('read hb') || ', ' || pg_temp.refused('read nobody knows') || ', ' || pg_temp.refused('read null'),
  'You cannot see this record / 0 logged, You cannot see this record / 0 logged, You cannot see this record / 0 logged',
  'R07 another agency''s id, an unknown id and no id give the same words');

-- Try every waiting record of both agencies, as one person: which ones open
-- (what = 'read'), and which ones dismiss_held_record lets them decide. Undone.
create function pg_temp.accepts(who text, what text) returns text language plpgsql as $$
declare r record; done text[] := '{}';
begin
  for r in select s.n, s.id from pg_temp.names s join public.held_records h on h.id = s.id
            where h.status = 'held' order by s.n loop
    begin
      perform pg_temp.do_as(who, case when what = 'read'
        then format('select public.read_held_record(%L)', r.id)
        else format('select public.dismiss_held_record(%L, %L, null)', r.id, 'cannot_use_as_sent') end);
      raise exception 'kharis-test-undo';
    exception when others then
      if sqlerrm = 'kharis-test-undo' then done := done || r.n; end if;
    end;
    reset role;
    perform set_config('request.jwt.claims', '', true);
  end loop;
  return coalesce(nullif(array_to_string(done, ' '), ''), 'none');
end $$;
select is(
  (select string_agg(pg_temp.accepts(w, 'read'), ' / ' order by o) from unnest(array['a', 'p', 'm', 'k', 'k2', 'b']) with ordinality x(w, o)),
  'h1 h2 h3 h4 h5 h7 / none / h1 h2 h3 h4 h5 / h1 h2 h3 / h5 / hb',
  'R08 for six people: exactly the records on their list can be opened');
select is(
  (select string_agg(pg_temp.records_of(w), ' / ' order by o) from unnest(array['a', 'p', 'm', 'k', 'k2', 'b']) with ordinality x(w, o)),
  (select string_agg(pg_temp.accepts(w, 'dismiss'), ' / ' order by o) from unnest(array['a', 'p', 'm', 'k', 'k2', 'b']) with ordinality x(w, o)),
  'R09 for six people: the list holds exactly the records dismiss_held_record lets them decide');

-- ===== F01-F02: how the functions are made =====
select is(
  (select string_agg(concat_ws(' ', p.proname, p.provolatile, p.prosecdef, p.proconfig), ', '
                     order by p.proname::text collate "C")
     from pg_proc p
    where p.pronamespace = 'public'::regnamespace and p.proname in ('list_held_records', 'read_held_record')),
  (select string_agg(concat_ws(' ', n, 'v', true, array['search_path=""']), ', ' order by n collate "C")
     from unnest(array['list_held_records', 'read_held_record']) n),
  'F01 both functions are volatile (they write the log), security definer, with an empty search_path');
select is(
  (select string_agg(concat_ws(' ', p.proname, p.prosrc ~ 'private\.log_view\(', p.prosrc ~ 'record_audit'), ', '
                     order by p.proname::text collate "C")
     from pg_proc p
    where p.pronamespace = 'public'::regnamespace and p.proname in ('list_held_records', 'read_held_record')),
  'list_held_records t f, read_held_record t f',
  'F02 both write the log through log_view, which checks the caller again, and never past it with record_audit');

-- ===== G01-G06: the log =====
select is(pg_temp.logged('k'),
  pg_temp.one_log('k', 'held_record_list.viewed', 'agency', pg_temp.u('agencyA'),
    '{"status": "held", "page": "first", "rows": 3}'),
  'G01 list_held_records leaves one log row: who, which status, first page, how many');
select is(pg_temp.logged('p'),
  pg_temp.one_log('p', 'held_record_list.viewed', 'agency', pg_temp.u('agencyA'),
    '{"status": "held", "page": "first", "rows": 0}'),
  'G02 an empty list is logged too');
select is(pg_temp.logged('read h1'),
  pg_temp.one_log('k', 'held_record.viewed', 'client', pg_temp.u('A1'),
    jsonb_build_object('held_record', pg_temp.u('h1'), 'target_table', 'visit_events')),
  'G03 read_held_record leaves one log row about the client');
select is(pg_temp.logged('read h2'),
  pg_temp.one_log('k', 'held_record.viewed', 'held_record', pg_temp.u('h2'),
    jsonb_build_object('held_record', pg_temp.u('h2'), 'target_table', 'visit_notes', 'client', 'not_known')),
  'G04 when the client is not known, the log row is about the held record and says so');
select is(pg_temp.logged('read e1'),
  pg_temp.one_log('k', 'held_record.viewed', 'held_record', pg_temp.u('e1'),
    jsonb_build_object('held_record', pg_temp.u('e1'), 'target_table', 'visit_notes', 'client', 'not_known')),
  'G05 the same after the client was erased');

-- ===== X, Y: who is refused, and no log means no data =====
select pg_temp.call('X carer', 'c1', 'public.list_held_records()');
select pg_temp.call('X gone', 'kd', 'public.list_held_records()');
select pg_temp.call('X invited', 'ki', 'public.list_held_records()');
select pg_temp.call('X staff', 'ps', 'public.list_held_records()');
select pg_temp.call('X nobody', 'nobody', 'public.list_held_records()');
select pg_temp.call('X anon', 'anon', 'public.list_held_records()');
select pg_temp.call('X read only', 'k', 'public.list_held_records()', 'read only');
select pg_temp.call('X broken log', 'k', 'public.list_held_records()', 'broken log');
select is(pg_temp.refused('X carer'), 'Your role cannot see this / 0 logged',
  'X1 list_held_records: a carer is refused, also for their own record');
select is(pg_temp.refused('X gone'), 'Your access changed while this request was running / 0 logged',
  'X2 list_held_records: a deactivated coordinator is refused');
select is(pg_temp.refused('X staff'), 'You are not a member of an agency / 0 logged',
  'X3 list_held_records: platform staff are refused');
select is(pg_temp.refused('X nobody'), 'You must be signed in to see care records / 0 logged',
  'X4 list_held_records: a signed-out caller is refused');
select is(pg_temp.refused('X anon'), 'permission denied for function list_held_records / 0 logged',
  'X5 list_held_records: anon may not call it');
select matches(pg_temp.refused('X read only'), '^cannot execute .* in a read-only transaction / 0 logged$',
  'X6 list_held_records: a read-only request gives no data, because it cannot be logged');
select matches(pg_temp.refused('X broken log'), 'violates check constraint "kharis_broken_log" / 0 logged$',
  'X7 list_held_records: when the log cannot be written there is no data');
select is(pg_temp.refused('X invited'), 'Your access changed while this request was running / 0 logged',
  'X8 list_held_records: an invited coordinator, not active yet, is refused');

select pg_temp.call('Y carer', 'c1', format('public.read_held_record(%L)', pg_temp.u('h1')));
select pg_temp.call('Y gone', 'kd', format('public.read_held_record(%L)', pg_temp.u('h1')));
select pg_temp.call('Y invited', 'ki', format('public.read_held_record(%L)', pg_temp.u('h1')));
select pg_temp.call('Y staff', 'ps', format('public.read_held_record(%L)', pg_temp.u('h1')));
select pg_temp.call('Y nobody', 'nobody', format('public.read_held_record(%L)', pg_temp.u('h1')));
select pg_temp.call('Y anon', 'anon', format('public.read_held_record(%L)', pg_temp.u('h1')));
select pg_temp.call('Y read only', 'k', format('public.read_held_record(%L)', pg_temp.u('h1')), 'read only');
select pg_temp.call('Y broken log', 'k', format('public.read_held_record(%L)', pg_temp.u('h1')), 'broken log');
select is(pg_temp.refused('Y carer'), 'Your role cannot see this / 0 logged',
  'Y1 read_held_record: a carer is refused, also for their own record');
select is(pg_temp.refused('Y gone'), 'Your access changed while this request was running / 0 logged',
  'Y2 read_held_record: a deactivated coordinator is refused');
select is(pg_temp.refused('Y staff'), 'You are not a member of an agency / 0 logged',
  'Y3 read_held_record: platform staff are refused');
select is(pg_temp.refused('Y nobody'), 'You must be signed in to see care records / 0 logged',
  'Y4 read_held_record: a signed-out caller is refused');
select is(pg_temp.refused('Y anon'), 'permission denied for function read_held_record / 0 logged',
  'Y5 read_held_record: anon may not call it');
select matches(pg_temp.refused('Y read only'), '^cannot execute .* in a read-only transaction / 0 logged$',
  'Y6 read_held_record: a read-only request gives no data, because it cannot be logged');
select matches(pg_temp.refused('Y broken log'), 'violates check constraint "kharis_broken_log" / 0 logged$',
  'Y7 read_held_record: when the log cannot be written there is no data');
select is(pg_temp.refused('Y invited'), 'Your access changed while this request was running / 0 logged',
  'Y8 read_held_record: an invited coordinator, not active yet, is refused');

-- ===== P01-P10: the pages =====
-- Agency B gets 450 more waiting records, one microsecond apart. Numbers 195 to
-- 205 arrived at the same moment, across the border of the first page (hb is the
-- oldest, so the first page ends with one of those). And 201 accepted and 200
-- dismissed ones, with the same trick.
insert into public.held_records (id, agency_id, membership_id, target_table, record_id, payload, reason_code,
                                 received_at, status, decided_by, decided_at, dismiss_reason)
select pg_temp.u(s.status || g), pg_temp.u('agencyB'), pg_temp.mid('cb'), 'sync_probe', pg_temp.u('record ' || s.status || g),
       '{"note": "Marmalade many"}', 'author_not_active',
       timestamptz '2027-02-01 09:00+00'
         + (case when s.status = 'held' and g between 195 and 205 then 195
                 when s.status = 'accepted' and g < 5 then 1 else g end) * interval '1 microsecond',
       s.status,
       case when s.status <> 'held' then pg_temp.mid('b') end, case when s.status <> 'held' then now() end,
       case when s.status = 'dismissed' then 'other' end
  from (values ('held', 450), ('accepted', 201), ('dismissed', 200)) s(status, many), generate_series(1, s.many) g;

-- The order the lists must have, kept before anything is decided.
create table pg_temp.wanted as
select h.status, h.id, row_number() over (partition by h.status order by
         case when h.status = 'held' then h.received_at end, case when h.status = 'held' then h.id end,
         h.received_at desc, h.id desc) as o
  from public.held_records h where h.agency_id = pg_temp.u('agencyB');
create function pg_temp.wanted_ids(p_status text, p_from bigint, p_to bigint) returns uuid[] language sql stable as $$
  select array_agg(w.id order by w.o) from pg_temp.wanted w where w.status = p_status and w.o between p_from and p_to
$$;
create function pg_temp.ids_of(p_k text) returns uuid[] language sql stable as $$
  select array_agg((x.v ->> 'held_id')::uuid order by x.o)
    from jsonb_array_elements(pg_temp.answer(p_k) -> 'records') with ordinality x(v, o)
$$;
-- The page after another one: send its "next" back unchanged, as text, as the
-- web page would.
create function pg_temp.next_page(p_k text, p_before text, p_status text) returns void language sql as $$
  select pg_temp.call(p_k, 'b', format('public.list_held_records(%L, %L::jsonb)', p_status,
    coalesce((pg_temp.answer(p_before) -> 'next')::text, '"no answer"')))
$$;

select pg_temp.call('held 1', 'b', 'public.list_held_records()');
select pg_temp.next_page('held 2', 'held 1', 'held');
select pg_temp.next_page('held 3', 'held 2', 'held');
select pg_temp.call('accepted 1', 'b', 'public.list_held_records(''accepted'')');
select pg_temp.next_page('accepted 2', 'accepted 1', 'accepted');
select pg_temp.call('dismissed 1', 'b', 'public.list_held_records(''dismissed'')');

select is(cardinality(pg_temp.ids_of('held 1')) || ' ' || cardinality(pg_temp.ids_of('held 2')) || ' '
          || cardinality(pg_temp.ids_of('held 3')) || ' of ' || (pg_temp.answer('held 1') ->> 'total'),
  '200 200 51 of 451',
  'P01 451 waiting records come in three pages');
select is(pg_temp.ids_of('held 1') || pg_temp.ids_of('held 2') || pg_temp.ids_of('held 3'),
  pg_temp.wanted_ids('held', 1, 451),
  'P02 together they hold each record once, in order, though records arrived at the same moment on the border');
select is(pg_temp.answer('held 3') -> 'next', 'null'::jsonb, 'P03 the last page says there is no next one');
select is(pg_temp.ids_of('accepted 1') || pg_temp.ids_of('accepted 2'), pg_temp.wanted_ids('accepted', 1, 201),
  'P04 decided records, newest first, are not lost or repeated between pages either');
select is(cardinality(pg_temp.ids_of('dismissed 1')) || ' ' || (pg_temp.answer('dismissed 1') -> 'next')::text,
  '200 null',
  'P05 exactly 200 records are one page, without an empty second one');

select is(
  (select string_agg(pg_temp.answer(k) ->> 'total', ' ' order by k) from unnest(array['held 1', 'held 2', 'held 3']) k),
  '451 451 451',
  'P10 the total counts the whole list on every page, not what is left');

-- One of page 1 and one of page 2 are decided after page 1 was read.
do $$
begin
  perform pg_temp.do_as('b', format('select public.dismiss_held_record(%L, %L, null)', w.id, 'cannot_use_as_sent'))
     from pg_temp.wanted w where w.status = 'held' and w.o in (100, 300);
end $$;
select pg_temp.next_page('after 2', 'held 1', 'held');
select pg_temp.next_page('after 3', 'after 2', 'held');
select is(pg_temp.ids_of('after 2') || pg_temp.ids_of('after 3'),
  pg_temp.wanted_ids('held', 201, 299) || pg_temp.wanted_ids('held', 301, 451),
  'P06 a record decided between two pages makes no other record go missing or come twice');

select is(pg_temp.logged('held 1') || jsonb_build_object('second', pg_temp.logged('held 3')),
  pg_temp.one_log('b', 'held_record_list.viewed', 'agency', pg_temp.u('agencyB'),
    '{"status": "held", "page": "first", "rows": 200}')
  || jsonb_build_object('second', pg_temp.one_log('b', 'held_record_list.viewed', 'agency', pg_temp.u('agencyB'),
    '{"status": "held", "page": "next", "rows": 51}')),
  'P07 each page leaves one log row, which says first or next and how many');

-- "next" is a place in the list, not a key: it opens nothing.
select pg_temp.call('place', 'k', format('public.list_held_records(%L, %L::jsonb)', 'held',
  jsonb_build_object('received_at', '2000-01-01T00:00:00+00:00', 'id', pg_temp.u('any'))));
select is(pg_temp.records_of('place'), 'h1 h2 h3',
  'P08 a made-up place still gives only the records of the caller''s own team');
select pg_temp.call('damaged ' || o, 'k', format('public.list_held_records(%L, %L::jsonb)', 'held', d))
  from unnest(array['{}', '[]', '7', '"rubbish"',
                    '{"received_at": "rubbish", "id": "00000000-0000-4000-8000-000000000000"}',
                    '{"received_at": "2027-01-10T08:00:00+00:00", "id": "rubbish"}',
                    '{"received_at": "2027-01-10T08:00:00+00:00"}',
                    '{"id": "00000000-0000-4000-8000-000000000000"}']) with ordinality x(d, o);
select is(
  (select string_agg(distinct pg_temp.refused(c.k), ', ') || ' x' || count(*) from pg_temp.calls c where c.k like 'damaged %'),
  'This page does not exist / 0 logged x8',
  'P09 a damaged place is refused in plain words, in all eight ways it was damaged');

select ok(
  (select count(*) > 0 and not bool_or(e.details::text ~* 'zebrina|quillfeather|marmalade|1933|51\.123456|carer|coord')
     from public.audit_events e where e.action like 'held%.viewed'),
  'G06 no log row holds content, a name, a decision note or a location');

select * from finish();
rollback;
