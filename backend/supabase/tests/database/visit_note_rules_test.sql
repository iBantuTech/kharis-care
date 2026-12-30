-- Task 18b: the rules around visit notes (migrations 36 and 37): a note does
-- NOT stop a visit being cancelled, erase_client removes a client's notes and
-- the extras of their events and empties their held notes, and dismiss refuses
-- a note of why for a held event or task result that is linked to no client.
-- (Probe notes: held_record_decisions_test.sql D12. Visit notes:
-- visit_note_upload_test.sql D05.)
-- Rules: backend/docs/visit-notes.md, visits.md, clients.md, held-records.md.
-- Fake data only. Everything rolls back.
begin;
create extension if not exists pgtap with schema extensions;
select plan(19);

-- ===== Temporary helpers (they disappear when the test ends) =====
-- Fake, deterministic ids from a short name.
create function pg_temp.u(n text) returns uuid language sql immutable as $$
  select md5('kharis-vnr-' || n)::uuid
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
create function pg_temp.as_user(who text, q text) returns text language sql as $$
  select pg_temp.q_as('authenticated', pg_temp.u(who), q)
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

-- For fixtures: fails loudly unless the result is the expected one.
create function pg_temp.must(got text, want text) returns void language plpgsql as $$
begin
  if got is distinct from want then
    raise exception 'fixture: got %, wanted %', got, want;
  end if;
end $$;

-- The three upload doors, as a signed-in user: 'ok:<outcome>[/<reason>]'.
create function pg_temp.note(actor text, rid text, vis text, body text, corrects text default null)
returns text language sql as $$
  select pg_temp.as_user(actor, format(
    'select concat_ws(''/'', x->>''outcome'', x->>''reason_code'') '
    'from public.submit_visit_note(%L, %L, %L, %L, %L, %L, %L) x',
    pg_temp.u(rid), m.agency_id, m.id, pg_temp.u(vis), body, pg_temp.u(corrects),
    '2027-01-10 09:20:00+00'))
    from public.memberships m where m.user_id = pg_temp.u(actor)
$$;
create function pg_temp.event(actor text, rid text, vis text, tail text default '')
returns text language sql as $$
  select pg_temp.as_user(actor, format(
    'select concat_ws(''/'', x->>''outcome'', x->>''reason_code'') '
    'from public.submit_visit_event(%L, %L, %L, %L, ''check_in'', %L, 12.345678, -0.5, 10, false%s) x',
    pg_temp.u(rid), m.agency_id, m.id, pg_temp.u(vis), '2027-01-10 09:02:00+00', tail))
    from public.memberships m where m.user_id = pg_temp.u(actor)
$$;
create function pg_temp.result(actor text, rid text, vis text) returns text language sql as $$
  select pg_temp.as_user(actor, format(
    'select concat_ws(''/'', x->>''outcome'', x->>''reason_code'') '
    'from public.submit_task_result(%L, %L, %L, %L, %L, ''done'', null, null, %L) x',
    pg_temp.u(rid), m.agency_id, m.id, pg_temp.u(vis), pg_temp.u(vis || '.t1'),
    '2027-01-10 09:10:00+00'))
    from public.memberships m where m.user_id = pg_temp.u(actor)
$$;

-- A held record, and dismissing it as a signed-in user ('ok:done' or 'error:...').
create function pg_temp.hid(tbl text, rid text) returns uuid language sql volatile as $$
  select h.id from public.held_records h where h.target_table = tbl and h.record_id = pg_temp.u(rid)
$$;
create function pg_temp.dis(who text, tbl text, rid text, words text default null) returns text
language sql as $$
  select pg_temp.as_user(who, format('select ''done'' from public.dismiss_held_record(%L, %L, %L)',
    pg_temp.hid(tbl, rid), 'other', words))
$$;
create function pg_temp.status(tbl text, rid text) returns text language sql volatile as $$
  select h.status from public.held_records h where h.target_table = tbl and h.record_id = pg_temp.u(rid)
$$;
-- The note of why saved with a dismissal (read afresh, after the dismissal).
create function pg_temp.dnote(tbl text, rid text) returns text language sql volatile as $$
  select h.dismiss_note from public.held_records h where h.target_table = tbl and h.record_id = pg_temp.u(rid)
$$;

create function pg_temp.cancel(who text, vis text) returns text language sql as $$
  select pg_temp.as_user(who,
    format('select ''done'' from public.cancel_visit(%L, %L)', pg_temp.u(vis), 'client_cancelled'))
$$;
create function pg_temp.erase(cl text) returns text language sql as $$
  select pg_temp.q_as('service_role', null,
    format('select ''done'' from private.erase_client(%L, %L)', pg_temp.u(cl), 'ERASE-TEST-037'))
$$;

-- Words about client clX, wherever they could be left: notes, held content
-- and the notes of a dismissal. Everything about clX says "Fake X".
create function pg_temp.traces_x() returns int language sql volatile as $$
  select (select count(*)::int from public.visit_notes n where n.body like '%Fake X%')
       + (select count(*)::int from public.held_records h where h.payload::text like '%Fake X%')
       + (select count(*)::int from public.held_records h where h.dismiss_note like '%Fake X%')
$$;

-- ===== Fake data =====
-- Agency A: owner a > manager m > coordinator k > carers c1 and c2.
--   Client clA (stays) and client clX (erased later), both responsible k.
--   Visits to clA: vA1, vA2 and vA3 for c1; vA4 for c2 (with task t1).
--   Visits to clX: x1 for c1, x2 for c2.
insert into auth.users (id, email)
select pg_temp.u(n), 'vnr.' || n || '@test.local'
  from unnest(array['a', 'm', 'k', 'c1', 'c2']) n;

insert into public.agencies (id, name, country_code, time_zone) values
  (pg_temp.u('agencyA'), 'Agency A', 'GB', 'Europe/London');

do $$
begin
  perform private.create_owner(pg_temp.u('agencyA'), pg_temp.u('a'), 'Owner A');
  perform pg_temp.do_as('a', format('select public.add_member(%L, %L, %L)',
    pg_temp.u('m'), 'registered_manager', 'Manager A'));
  perform pg_temp.do_as('m', format('select public.add_member(%L, %L, %L)',
    pg_temp.u('k'), 'coordinator', 'Coord A'));
  perform pg_temp.do_as('k', format('select public.add_member(%L, %L, %L)',
    pg_temp.u('c1'), 'carer', 'Carer One A'));
  perform pg_temp.do_as('k', format('select public.add_member(%L, %L, %L)',
    pg_temp.u('c2'), 'carer', 'Carer Two A'));
end $$;

insert into public.clients
  (id, agency_id, display_name, date_of_birth, address_line1, town, postcode, responsible_member_id)
select pg_temp.u(x.n), pg_temp.u('agencyA'), 'Rules Testclient ' || x.n, '1940-01-01',
       '1 Fake Street', 'Faketown', 'ZZ1 1ZZ', pg_temp.mid('k')
  from unnest(array['clA', 'clX']) x(n);

insert into public.visits
  (id, agency_id, client_id, assigned_member_id, planned_start, planned_end, created_by)
select pg_temp.u(x.vis), pg_temp.u('agencyA'), pg_temp.u(x.cl), pg_temp.mid(x.who),
       '2027-01-10 09:00+00', '2027-01-10 10:00+00', pg_temp.mid('k')
  from (values ('vA1', 'clA', 'c1'), ('vA2', 'clA', 'c1'), ('vA3', 'clA', 'c1'),
               ('vA4', 'clA', 'c2'), ('x1', 'clX', 'c1'), ('x2', 'clX', 'c2')) x(vis, cl, who);

insert into public.visit_tasks (id, agency_id, visit_id, label, area, created_by)
values (pg_temp.u('vA4.t1'), pg_temp.u('agencyA'), pg_temp.u('vA4'), 'Fake task', 'other', pg_temp.mid('k'));

set constraints all immediate;
set constraints all deferred;

-- Records sent through the doors.
do $$
begin
  -- clA: a note only on vA1; a check-in with extras on vA2; a colleague's
  -- note on vA3 (held, linked to clA).
  perform pg_temp.must(pg_temp.note('c1', 'n-a1', 'vA1', 'Fake note about A'), 'ok:stored');
  perform pg_temp.must(pg_temp.event('c1', 'e-a2', 'vA2', format(', p_device_id => %L', pg_temp.u('dev'))),
                       'ok:stored');
  perform pg_temp.must(pg_temp.note('c2', 'hn-a3', 'vA3', 'Fake note held about A'), 'ok:held/visit_not_assigned');
  -- clX: a note and its correction, a check-in with extras, a colleague's note
  -- and event (both held, linked to clX).
  perform pg_temp.must(pg_temp.note('c1', 'nx1', 'x1', 'Fake X words one'), 'ok:stored');
  perform pg_temp.must(pg_temp.note('c1', 'nx2', 'x1', 'Fake X words corrected', 'nx1'), 'ok:stored');
  perform pg_temp.must(pg_temp.event('c1', 'ex1', 'x1', format(', p_device_id => %L, p_is_mock => false',
                                                               pg_temp.u('dev'))), 'ok:stored');
  perform pg_temp.must(pg_temp.note('c2', 'hnx', 'x1', 'Fake X words held'), 'ok:held/visit_not_assigned');
  perform pg_temp.must(pg_temp.event('c2', 'hex', 'x1'), 'ok:held/visit_not_assigned');
  -- A note on a visit the server does not know: held without its words.
  perform pg_temp.must(pg_temp.note('c1', 'hn-none', 'no-such-visit', 'Fake words nobody can link'),
                       'ok:held/visit_not_assigned');
  -- For the dismiss checks: an event and a result with no known visit, and
  -- an event and a result on a colleague's visit (linked to clA).
  perform pg_temp.must(pg_temp.event('c1', 'he-none', 'no-such-visit'), 'ok:held/visit_not_assigned');
  perform pg_temp.must(pg_temp.result('c1', 'hr-none', 'no-such-visit'), 'ok:held/visit_not_assigned');
  perform pg_temp.must(pg_temp.event('c1', 'he-cl', 'vA4'), 'ok:held/visit_not_assigned');
  perform pg_temp.must(pg_temp.result('c1', 'hr-cl', 'vA4'), 'ok:held/visit_not_assigned');
  -- The held note about clX is dismissed with a note of why, before the erasure.
  perform pg_temp.must(pg_temp.dis('k', 'visit_notes', 'hnx', 'Fake X words in the decision'), 'ok:done');
end $$;

-- ===== X01-X05: a note does not stop a visit being cancelled =====
select is(pg_temp.cancel('k', 'vA1'), 'ok:done',
  'X01 a visit with only a note can be cancelled');
select is(
  (select count(*)::text from public.visit_notes n where n.visit_id = pg_temp.u('vA1')) || ' ' ||
  pg_temp.as_user('c1', format('select count(*)::text from public.visit_notes where visit_id = %L', pg_temp.u('vA1')))
  || ' ' ||
  pg_temp.as_user('k', format('select count(*)::text from public.visit_notes where visit_id = %L', pg_temp.u('vA1'))),
  '1 ok:1 ok:0',
  'X02 its note stays, and the author still reads it; the coordinator does not, directly from the table');
select is(
  pg_temp.as_user('k', format('select public.read_visit(%L) #>> ''{notes,0,body}''', pg_temp.u('vA1'))),
  'ok:' || (select n.body from public.visit_notes n where n.visit_id = pg_temp.u('vA1')),
  'X05 the coordinator still reads that note through read_visit');
select is(pg_temp.cancel('k', 'vA3'), 'ok:done',
  'X03 a visit with only a held note can be cancelled');
select is(pg_temp.cancel('k', 'vA2'), 'error:This visit has already started',
  'X04 a visit with a check-in still cannot be cancelled');

-- ===== E01-E08: erasure =====
select is(pg_temp.traces_x(), 4,
  'E01 before: two notes, a held note and a decision hold words about clX');

do $$
begin
  perform pg_temp.must(pg_temp.as_user('k', format('select ''done'' from public.set_client_status(%L, %L)',
    pg_temp.u('clX'), 'discharged')), 'ok:done');
end $$;

select is(pg_temp.erase('clX'), 'ok:done',
  'E02 an operator erases the discharged client who has notes and extras');
select is(
  concat_ws('/',
    (select count(*) from public.visit_notes n where n.visit_id in (pg_temp.u('x1'), pg_temp.u('x2'))),
    (select count(*) from public.visit_event_extras x where x.event_id = pg_temp.u('ex1')),
    (select count(*) from public.visit_events e where e.visit_id in (pg_temp.u('x1'), pg_temp.u('x2'))),
    (select count(*) from public.visits v where v.id in (pg_temp.u('x1'), pg_temp.u('x2')))),
  '0/0/0/0',
  'E03 the client''s notes (a correction included), extras, events and visits are gone');
select is(
  (select count(*)::int from public.held_records h
    where h.record_id in (pg_temp.u('hnx'), pg_temp.u('hex'))
      and h.payload is null and h.client_id is null and h.dismiss_note is null),
  2,
  'E04 their held note and held event stay, emptied of content, client and note of why');
select is(pg_temp.traces_x(), 0,
  'E05 no words about the erased client are left anywhere');
select is(
  (select h.status || ' ' || (h.payload ? 'text_removed')::text || ' ' || (h.payload ? 'body')::text
     from public.held_records h where h.id = pg_temp.hid('visit_notes', 'hn-none')),
  'held true false',
  'E06 a held note linked to no client is untouched: it never had its words');
select is(
  (select count(*)::text from public.visit_notes n where n.id = pg_temp.u('n-a1')) || ' ' ||
  (select count(*)::text from public.visit_event_extras x where x.event_id = pg_temp.u('e-a2')) || ' ' ||
  (select (h.payload->>'body' = 'Fake note held about A' and h.client_id = pg_temp.u('clA'))::text
     from public.held_records h where h.id = pg_temp.hid('visit_notes', 'hn-a3')),
  '1 1 true',
  'E07 the other client''s note, extras and held note are untouched');
select is(
  (select e.details from public.audit_events e
    where e.action = 'client.erased' and e.subject_id = pg_temp.u('clX')),
  '{"request_ref": "ERASE-TEST-037"}'::jsonb,
  'E08 the erasure event holds the reference only');

-- ===== K01-K06: no note of why for a record linked to no client =====
select is(pg_temp.dis('k', 'visit_events', 'he-none', 'Fake words about a decision')
          || ' ' || pg_temp.status('visit_events', 'he-none'),
  'error:This record is not linked to a client; dismiss it without a note held',
  'K01 a held event with no known visit: a note of why is refused, and it stays held');
select is(pg_temp.dis('k', 'visit_events', 'he-none'), 'ok:done',
  'K02 it is dismissed without a note');
select is(pg_temp.dis('k', 'visit_task_results', 'hr-none', 'Fake words about a decision')
          || ' ' || pg_temp.status('visit_task_results', 'hr-none'),
  'error:This record is not linked to a client; dismiss it without a note held',
  'K03 a held task result with no known visit: a note of why is refused, and it stays held');
select is(pg_temp.dis('k', 'visit_task_results', 'hr-none'), 'ok:done',
  'K04 it is dismissed without a note');
select is(
  pg_temp.dis('k', 'visit_events', 'he-cl', 'Fake words about a decision') || ' ' ||
  pg_temp.dnote('visit_events', 'he-cl'),
  'ok:done Fake words about a decision',
  'K05 a held event linked to a client is still dismissed with a note of why');
select is(
  pg_temp.dis('k', 'visit_task_results', 'hr-cl', 'Fake words about a decision') || ' ' ||
  pg_temp.dnote('visit_task_results', 'hr-cl'),
  'ok:done Fake words about a decision',
  'K06 so is a held task result linked to a client');

select * from finish();
rollback;
