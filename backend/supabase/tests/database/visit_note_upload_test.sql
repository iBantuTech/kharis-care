-- Task 18b: the upload door for visit notes and the held shelf (migrations 36
-- and 37): what is stored, what is held and why (and when the words are left
-- out), what is refused, corrections, accept and dismiss, and who may decide.
-- Rules: backend/docs/visit-notes.md and backend/docs/held-records.md.
-- Fake data only. Everything rolls back.
begin;
create extension if not exists pgtap with schema extensions;
select plan(71);

-- ===== Temporary helpers (they disappear when the test ends) =====
-- Fake, deterministic ids from a short name.
create function pg_temp.u(n text) returns uuid language sql immutable as $$
  select md5('kharis-vnu-' || n)::uuid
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

-- What a phone sends: a note about a visit, with some values changed.
create function pg_temp.sent(actor text, note text, vis text, ch jsonb default '{}')
returns jsonb language sql stable as $$
  select jsonb_build_object(
    'id', pg_temp.u(note),
    'agency_id', (select m.agency_id from public.memberships m where m.user_id = pg_temp.u(actor)),
    'membership_id', pg_temp.mid(actor), 'visit_id', pg_temp.u(vis),
    'body', 'Fake note ' || note, 'corrects', null,
    'occurred_at', '2027-01-10 09:10:00+00'::timestamptz) || ch
$$;

-- Send a note as a signed-in user: 'ok:<outcome>[/<reason>]' or 'error:<message>'.
create function pg_temp.sub(actor text, note text, vis text, ch jsonb default '{}')
returns text language sql as $$
  select pg_temp.q_as('authenticated', pg_temp.u(actor), format(
    'select concat_ws(''/'', x->>''outcome'', x->>''reason_code'') '
    'from public.submit_visit_note(%L, %L, %L, %L, %L, %L, %L) x',
    p->>'id', p->>'agency_id', p->>'membership_id', p->>'visit_id',
    p->>'body', p->>'corrects', p->>'occurred_at'))
    from pg_temp.sent(actor, note, vis, ch) p
$$;

-- How many notes with this id were filed, and how many are on the shelf.
create function pg_temp.filed(note text) returns int language sql stable as $$
  select count(*)::int from public.visit_notes n where n.id = pg_temp.u(note)
$$;
create function pg_temp.shelved(note text) returns int language sql stable as $$
  select count(*)::int from public.held_records h
   where h.target_table = 'visit_notes' and h.record_id = pg_temp.u(note)
$$;
create function pg_temp.hid(note text) returns uuid language sql stable as $$
  select h.id from public.held_records h
   where h.target_table = 'visit_notes' and h.record_id = pg_temp.u(note)
$$;

-- The two decisions as a signed-in user: 'ok:done' or 'error:<message>'.
create function pg_temp.acc(who text, note text) returns text language sql as $$
  select pg_temp.q_as('authenticated', pg_temp.u(who),
    format('select ''done'' from public.accept_held_record(%L)', pg_temp.hid(note)))
$$;
create function pg_temp.dis(who text, note text, words text default null) returns text language sql as $$
  select pg_temp.q_as('authenticated', pg_temp.u(who),
    format('select ''done'' from public.dismiss_held_record(%L, %L, %L)',
           pg_temp.hid(note), 'entered_elsewhere', words))
$$;

-- Put a note on the shelf by hand, received a day ago (operator path).
create function pg_temp.shelve(actor text, note text, vis text, cl text, ch jsonb default '{}')
returns void language sql as $$
  insert into public.held_records
    (agency_id, membership_id, target_table, record_id, payload, client_id, reason_code, received_at)
  values
    (pg_temp.u('agencyA'), pg_temp.mid(actor), 'visit_notes', pg_temp.u(note),
     pg_temp.sent(actor, note, vis, ch), pg_temp.u(cl), 'author_not_active', now() - interval '1 day')
$$;

-- The current notes of a visit (the rule in visit-notes.md): leave out every
-- note that another note corrects; the rest, newest first.
create function pg_temp.current_notes(vis text) returns text language sql stable as $$
  select string_agg(n.body, ' | ' order by n.occurred_at desc, n.received_at desc, n.id desc)
    from public.visit_notes n
   where n.visit_id = pg_temp.u(vis)
     and not exists (select 1 from public.visit_notes c where c.corrects = n.id)
$$;

-- ===== Fake data =====
-- Agency A: owner a > manager m > coordinators k and k2.
--   k manages carers c1, c2 and cd (deactivated); k2 manages carer c3.
--   Clients clA (responsible k) and clA3 (responsible k2).
--   Visits to clA: c1v1 and c1vx (cancelled) for c1; c2v1 for c2; cdv1 for cd;
--   kv1 for coordinator k. Visit to clA3: c3v1 for c3.
-- Agency B: owner bo > carer bc. Client clB, visit bv1.
-- Agency C: owner co > carer cc. Client clC, visit cv1. Then contained.
-- ps is platform staff (no membership).
insert into auth.users (id, email)
select pg_temp.u(n), 'vnu.' || n || '@test.local'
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
select pg_temp.u(x.n), pg_temp.u(x.ag), 'Note Testclient ' || x.n, '1940-01-01',
       '1 Fake Street', 'Faketown', 'ZZ1 1ZZ', pg_temp.mid(x.resp)
  from (values ('clA', 'agencyA', 'k'), ('clA3', 'agencyA', 'k2'),
               ('clB', 'agencyB', 'bo'), ('clC', 'agencyC', 'co')) x(n, ag, resp);

insert into public.visits
  (id, agency_id, client_id, assigned_member_id, planned_start, planned_end, created_by,
   cancelled_at, cancelled_by, cancel_reason)
select pg_temp.u(x.vis), c.agency_id, c.id, pg_temp.mid(x.who),
       '2027-01-10 09:00+00', '2027-01-10 10:00+00', c.responsible_member_id,
       case when x.cancelled then now() end,
       case when x.cancelled then c.responsible_member_id end,
       case when x.cancelled then 'client_cancelled' end
  from (values
    ('c1v1', 'clA',  'c1', false), ('c1vx', 'clA', 'c1', true), ('c2v1', 'clA', 'c2', false),
    ('cdv1', 'clA',  'cd', false), ('kv1',  'clA', 'k',  false), ('c3v1', 'clA3', 'c3', false),
    ('bv1',  'clB',  'bc', false), ('cv1',  'clC', 'cc', false)) x(vis, cl, who, cancelled)
  join public.clients c on c.id = pg_temp.u(x.cl);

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
            where p.oid = 'public.submit_visit_note(uuid,uuid,uuid,uuid,text,uuid,timestamptz)'::regprocedure),
  'P01 the door is security definer with an empty search_path');
select ok(has_function_privilege('authenticated',
            'public.submit_visit_note(uuid,uuid,uuid,uuid,text,uuid,timestamptz)', 'execute')
          and not has_function_privilege('anon',
            'public.submit_visit_note(uuid,uuid,uuid,uuid,text,uuid,timestamptz)', 'execute'),
  'P02 signed-in users may call the door, anon may not');
select ok(not has_function_privilege('authenticated', 'private.visit_note_is_valid(text,timestamptz)', 'execute')
      and not has_function_privilege('anon', 'private.visit_note_is_valid(text,timestamptz)', 'execute'),
  'P03 the content check cannot be called from the API');

-- ===== S01-S10: stored =====
select is(pg_temp.sub('c1', 's1', 'c1v1'), 'ok:stored',
  'S01 a carer''s note is stored, with no check-in on the visit');
select is(
  (select jsonb_build_object('id', n.id, 'agency_id', n.agency_id, 'membership_id', n.membership_id,
            'visit_id', n.visit_id, 'body', n.body, 'corrects', n.corrects, 'occurred_at', n.occurred_at)
            || jsonb_build_object('late', n.late_entry, 'received_now', n.received_at = now())
     from public.visit_notes n where n.id = pg_temp.u('s1')),
  pg_temp.sent('c1', 's1', 'c1v1') || '{"late": false, "received_now": true}'::jsonb,
  'S02 it is stored exactly as sent, with the server''s time, and not as a late entry');
select is(pg_temp.sub('k', 's3', 'kv1'), 'ok:stored',
  'S03 a coordinator''s note on their own visit is stored');
select is(pg_temp.sub('c1', 's4', 'c1vx'), 'ok:stored',
  'S04 a note on a cancelled visit is stored');
select is(pg_temp.sub('c1', 's1', 'c1v1'), 'ok:duplicate',
  'S05 the same note sent again is a duplicate');
select is(pg_temp.sub('c1', 's1', 'c1v1', '{"body": "Different fake words"}'), 'ok:duplicate',
  'S06 also when the words differ');
select is(
  (select string_agg(n.body, ',') from public.visit_notes n where n.id = pg_temp.u('s1')),
  'Fake note s1',
  'S07 there is still one row, unchanged');
select is(
  (select count(*)::int from public.audit_events e
    where e.agency_id = pg_temp.u('agencyA')
      and (e.subject_type = 'held_record' or e.details::text like '%' || pg_temp.u('s1') || '%')),
  0,
  'S08 storing writes no audit event');
-- chr(8364) is the euro sign: one character, three bytes in UTF-8.
select is(
  pg_temp.sub('c1', 's9-chars', 'c1vx', jsonb_build_object('body', repeat('n', 1500))) || ' ' ||
  pg_temp.sub('c1', 's9-bytes', 'c1vx', jsonb_build_object('body', repeat(chr(8364), 1000))),
  'ok:stored ok:stored',
  'S09 1,500 characters, and 1,000 three-byte characters (3,000 bytes), are stored');
-- A quote mark is written as two bytes in JSON: 1,500 of them are 3,000 bytes as sent.
select is(pg_temp.sub('c1', 's10-quotes', 'c1vx', jsonb_build_object('body', repeat('"', 1500))),
  'ok:stored',
  'S10 1,500 quote marks (3,000 bytes as sent) are stored: a note within both limits always fits');

-- ===== C01-C06: corrections and the current notes =====
-- The phone's clock was set back in between: the correction looks older.
select is(pg_temp.sub('c1', 'c1', 'c1v1', jsonb_build_object(
    'body', 'Fake note s1, corrected', 'corrects', pg_temp.u('s1'),
    'occurred_at', '2027-01-10 09:05:00+00')),
  'ok:stored',
  'C01 a carer corrects their own note');
select is(pg_temp.current_notes('c1v1'), 'Fake note s1, corrected',
  'C02 the corrected note is left out, although the phone''s clock was set back');
select is(pg_temp.sub('c1', 'c3', 'c1v1', jsonb_build_object(
    'body', 'Fake note s1, again', 'corrects', pg_temp.u('c1'), 'occurred_at', '2027-01-10 09:06:00+00')),
  'ok:stored',
  'C03 a correction can be corrected');
select is(pg_temp.current_notes('c1v1'), 'Fake note s1, again',
  'C04 and then only that one is current');
select is(pg_temp.sub('c1', 'c5', 'c1v1', '{"occurred_at": "2027-01-10 09:30:00+00"}'), 'ok:stored',
  'C05 a second note that corrects nothing is stored too');
select is(pg_temp.current_notes('c1v1'), 'Fake note c5 | Fake note s1, again',
  'C06 a visit can have several current notes, newest first');

-- ===== H01-H18: held =====
select is(pg_temp.sub('c1', 'h1', 'c2v1'), 'ok:held/visit_not_assigned',
  'H01 a colleague''s visit: held');
select is(pg_temp.sub('c1', 'h2', 'no-such-visit'), 'ok:held/visit_not_assigned',
  'H02 an unknown visit: held with the same reason');
select is(pg_temp.sub('c1', 'h3', 'bv1'), 'ok:held/visit_not_assigned',
  'H03 another agency''s visit: held with the same reason');
select is(
  (select string_agg(n || ' ' || answer, ', ') from (
     select n, pg_temp.sub('c1', 'h4-' || n, 'c1v1', ch) as answer
       from unnest(array[
         '{"body": " \n\t "}', '{"body": null}',
         jsonb_build_object('body', repeat('n', 1501)),
         jsonb_build_object('body', repeat(chr(8364), 1001)),
         '{"occurred_at": null}', '{"occurred_at": "infinity"}',
         '{"visit_id": null}']::jsonb[]) with ordinality x(ch, n)) s
    where answer <> 'ok:held/invalid_record'),
  null,
  'H04 blank or missing words, 1,501 characters, 3,003 bytes, a missing or endless time, or no visit: held as invalid');
select is(
  (select string_agg(n || ' ' || answer, ', ') from (
     select n, pg_temp.sub('c1', 'h5-' || n, 'c1v1', ch) as answer
       from unnest(array[
         jsonb_build_object('corrects', pg_temp.u('not-sent-yet')),
         jsonb_build_object('corrects', pg_temp.u('s3')),
         jsonb_build_object('corrects', pg_temp.u('s4')),
         jsonb_build_object('corrects', pg_temp.u('h5-4'))]::jsonb[]) with ordinality x(ch, n)) s
    where answer <> 'ok:held/invalid_record'),
  null,
  'H05 a correction that arrives before its note, of someone else''s note, of a note on another visit, or of itself: held as invalid');
select is(pg_temp.sub('c2', 's1', 'c2v1'), 'ok:held/invalid_record',
  'H06 an id that is already someone else''s note: held as invalid');
select is(pg_temp.sub('cd', 'h7', 'cdv1'), 'ok:held/author_not_active',
  'H07 a deactivated author: held');
select is(pg_temp.sub('cc', 'h8', 'cv1'), 'ok:held/agency_contained',
  'H08 a contained agency: held');
select is(
  (select sum(pg_temp.filed(n))::int from unnest(array['h1', 'h2', 'h3', 'h4-1', 'h5-1', 'h7', 'h8']) n)
    || ' filed, ' ||
  (select sum(pg_temp.shelved(n))::int from unnest(array['h1', 'h2', 'h3', 'h4-1', 'h5-1', 'h7', 'h8']) n)
    || ' held',
  '0 filed, 7 held',
  'H09 each of them is on the shelf once and nowhere else');
select is(
  (select string_agg(n || '=' || coalesce((select c from unnest(array['clA', 'clB', 'clC']) c
                                            where pg_temp.u(c) = h.client_id), 'none'), ', ' order by n)
     from unnest(array['h1', 'h2', 'h3', 'h4-1', 'h7', 'h8']) n
     join public.held_records h on h.id = pg_temp.hid(n)),
  'h1=clA, h2=none, h3=none, h4-1=clA, h7=clA, h8=clC',
  'H10 the client is kept whenever the visit is known in the agency, so an erasure finds the words');
select is((select h.payload from public.held_records h where h.id = pg_temp.hid('h1')),
  pg_temp.sent('c1', 'h1', 'c2v1'),
  'H11 a known visit: the note is kept exactly as sent, words included');
select is(
  (select jsonb_object_agg(n, h.payload)
     from unnest(array['h2', 'h3']) n
     join public.held_records h on h.id = pg_temp.hid(n) and h.client_id is null),
  jsonb_build_object(
    'h2', (pg_temp.sent('c1', 'h2', 'no-such-visit') - 'body') || '{"text_removed": true}'::jsonb,
    'h3', (pg_temp.sent('c1', 'h3', 'bv1') - 'body') || '{"text_removed": true}'::jsonb),
  'H12 a visit not known in the agency: the words are left out and marked; ids and time stay');
select is(pg_temp.sub('c1', 'h1', 'c2v1'), 'ok:already_held/visit_not_assigned',
  'H13 sent again: already held, with the same reason');
select is(pg_temp.shelved('h1'), 1,
  'H14 and there is still one row');
select is(
  (select e.details || jsonb_build_object('actor', e.actor_membership_id) from public.audit_events e
    where e.action = 'held_record.created' and e.subject_id = pg_temp.hid('h7')),
  jsonb_build_object('reason_code', 'author_not_active', 'target_table', 'visit_notes',
                     'record_id', pg_temp.u('h7'), 'actor', pg_temp.mid('cd')),
  'H15 holding writes one audit event: ids and codes only, with the author as actor');
select is(
  (select count(*)::int from public.audit_events e where e.details::text like '%Fake note%'),
  0,
  'H16 no audit event holds any words of a note');
select is(
  pg_temp.q_as('authenticated', pg_temp.u('c1'),
    format('select client_id::text from public.held_records where record_id = %L', pg_temp.u('h1'))),
  'error:permission denied for table held_records',
  'H17 the author cannot read whose visit it was');
-- chr(1) is a control character: six bytes when written as JSON.
select is(pg_temp.sub('c1', 'h18', 'c1v1', jsonb_build_object('body', repeat(chr(1), 501))),
  'ok:held/invalid_record',
  'H18 501 control characters (3,006 bytes as sent) are held as invalid, not refused');

-- ===== T01-T13: refused with an error (the phone keeps its copy) =====
select is(pg_temp.sub('c1', 't-member', 'c1v1', jsonb_build_object('membership_id', pg_temp.mid('c2'))),
  'error:You can only send records as yourself, in your own agency',
  'T01 a carer cannot send a note as a colleague');
select is(pg_temp.sub('c1', 't-agency', 'c1v1', jsonb_build_object('agency_id', pg_temp.u('agencyB'))),
  'error:You can only send records as yourself, in your own agency',
  'T02 nor for another agency');
select is(pg_temp.sub('c1', 't-noid', 'c1v1', '{"id": null}'), 'error:A record id is required',
  'T03 a note without an id is refused');
select is(pg_temp.sub('c1', 't-large', 'c1v1', jsonb_build_object('body', repeat('x', 5000))),
  'error:This record is too large to send',
  'T04 a record over 4,096 bytes is refused');
select is(pg_temp.sub('ps', 't-ps', 'c1v1'), 'error:You are not a member of an agency',
  'T05 platform staff cannot send a note');
select is(pg_temp.sub('nobody', 't-nobody', 'c1v1'), 'error:You are not a member of an agency',
  'T06 nor can a login without a membership');
select is(pg_temp.q_as('authenticated', null,
    'select public.submit_visit_note(gen_random_uuid(), null, null, null, null, null, null)::text'),
  'error:You must be signed in to send a record',
  'T07 with nobody signed in nothing is sent');
select is(pg_temp.sub('c2', 'h1', 'c2v1'), 'error:This record id is already in use',
  'T08 an id on a colleague''s shelf is refused');
select is(
  (select sum(pg_temp.filed(n) + pg_temp.shelved(n))::int
     from unnest(array['t-member', 't-agency', 't-noid', 't-large', 't-ps', 't-nobody']) n),
  0,
  'T09 a refused note is neither filed nor held');

-- Fill c3's shelf to one below its limit, with every kind of record (operator path).
insert into public.held_records (agency_id, membership_id, target_table, record_id, payload, reason_code)
select pg_temp.u('agencyA'), pg_temp.mid('c3'),
       (array['visit_events', 'visit_task_results', 'visit_notes'])[g % 3 + 1],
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
  'T13 a good note is still stored');

-- ===== A01-A15: accept =====
do $$
begin
  perform pg_temp.shelve('cd', 'a-late', 'cdv1', 'clA');
  perform pg_temp.shelve('c1', 'a-cancelled', 'c1vx', 'clA');
  -- A note and its correction, both held.
  perform pg_temp.shelve('cd', 'a-first', 'cdv1', 'clA');
  perform pg_temp.shelve('cd', 'a-second', 'cdv1', 'clA',
    jsonb_build_object('body', 'Fake note a-first, corrected', 'corrects', pg_temp.u('a-first'),
                       'occurred_at', '2027-01-10 09:20:00+00'));
  -- Notes that can never be filed.
  perform pg_temp.shelve('c1', 'x1', 'c1v1', 'clA', '{"body": "   "}');
  perform pg_temp.shelve('c1', 'x2', 'c1v1', 'clA', '{"body": null, "text_removed": true}');
  perform pg_temp.shelve('c1', 'x3', 'no-such-visit', null);
  perform pg_temp.shelve('c1', 'c5', 'c1v1', 'clA');
  perform pg_temp.shelve('c1', 'x5', 'c1v1', 'clA', jsonb_build_object('corrects', pg_temp.u('x5')));
  perform pg_temp.shelve('c1', 'x6', 'c1v1', 'clA', jsonb_build_object('corrects', pg_temp.u('s3')));
  -- c1 covered a visit of the other branch.
  perform pg_temp.shelve('c1', 'a-cover', 'c3v1', 'clA3');
  -- For the dismiss checks: one linked to its client, one not.
  perform pg_temp.shelve('c1', 'd1', 'c1v1', 'clA');
  perform pg_temp.shelve('c1', 'd2', 'no-such-visit', null, '{"body": null, "text_removed": true}');
end $$;

select is(pg_temp.acc('k', 'a-late'), 'ok:done',
  'A01 the coordinator above the author accepts a held note');
select is(
  (select jsonb_build_object('author', n.membership_id, 'visit', n.visit_id, 'body', n.body,
            'occurred', n.occurred_at, 'late', n.late_entry,
            'received', n.received_at = now() - interval '1 day')
     from public.visit_notes n where n.id = pg_temp.u('a-late')),
  jsonb_build_object('author', pg_temp.mid('cd'), 'visit', pg_temp.u('cdv1'), 'body', 'Fake note a-late',
    'occurred', '2027-01-10 09:10:00+00'::timestamptz, 'late', true, 'received', true),
  'A02 it is filed as the original author, with its original id, words and times, as a late entry');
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
select is(pg_temp.acc('k', 'a-cancelled'), 'ok:done',
  'A07 a note on a cancelled visit can be accepted');
select is(pg_temp.acc('k', 'a-second'), 'error:Accept the note it corrects first',
  'A08 a correction waits for the note it corrects');
select is(pg_temp.acc('k', 'a-first') || ' ' || pg_temp.acc('k', 'a-second'), 'ok:done ok:done',
  'A09 in the right order both are accepted');
select is(pg_temp.current_notes('cdv1'), 'Fake note a-first, corrected | Fake note a-late',
  'A10 and the correction replaces the note it corrects');
select is(
  (select string_agg(n || ' ' || pg_temp.acc('k', n), ', ')
     from unnest(array['x1', 'x2', 'x3', 'c5', 'x5', 'x6']) n
    where pg_temp.acc('k', n) <> 'error:This record cannot be accepted as it is; dismiss it'),
  null,
  'A11 blank words, words left out, an unknown visit, a used id, a note correcting itself or someone else''s note are never filed');
select is(pg_temp.acc('k', 'a-cover'),
  'error:This visit belongs to another branch; someone above both must accept it',
  'A12 a note on another branch''s visit is not the author''s coordinator''s to accept');
select is(pg_temp.acc('m', 'a-cover'), 'ok:done',
  'A13 the manager above both accepts it');
select is(
  (select n.membership_id from public.visit_notes n where n.id = pg_temp.u('a-cover')),
  pg_temp.mid('c1'),
  'A14 and it stays the author''s');
select is(
  (select count(*)::int from public.held_records h
    where h.id in (select pg_temp.hid(n) from unnest(array['x1', 'x2', 'x3', 'c5', 'x5', 'x6']) n)
      and h.status = 'held'),
  6,
  'A15 a refused accept leaves the record on the shelf');

-- ===== D01-D06: who may decide, and dismiss =====
select is(
  (select string_agg(who, ', ')
     from (values ('c1', 'You cannot decide this record'), ('c2', 'You cannot decide this record'),
                  ('k2', 'You cannot decide this record'), ('bo', 'You cannot decide this record'),
                  ('cd', 'Your access changed while this request was running'),
                  ('ps', 'You are not a member of an agency')) x(who, msg)
    where pg_temp.acc(who, 'd1') <> 'error:' || msg or pg_temp.dis(who, 'd1') <> 'error:' || msg),
  null,
  'D01 the author, a peer, another branch, another agency, a deactivated member and platform staff cannot decide');
select is(pg_temp.dis('k', 'd1', 'Fake words about the decision'), 'ok:done',
  'D02 the coordinator above the author dismisses a held note, with a note of why');
select is(
  (select h.status || '/' || (h.payload is not null)::text || '/' || h.dismiss_note || '/' || pg_temp.filed('d1')
     from public.held_records h where h.id = pg_temp.hid('d1')),
  'dismissed/true/Fake words about the decision/0',
  'D03 the record, its content and the note of why stay; nothing is filed');
select is(pg_temp.sub('c1', 'd1', 'c1v1'), 'ok:already_held/author_not_active',
  'D04 a phone that sends it again cannot get around the decision');
select is(
  pg_temp.dis('k', 'd2', 'Fake words about the decision') || ' ' ||
  (select h.status from public.held_records h where h.id = pg_temp.hid('d2')),
  'error:This record is not linked to a client; dismiss it without a note held',
  'D05 a note of why is refused for a held note linked to no client, and it stays held');
select is(pg_temp.dis('k', 'd2'), 'ok:done',
  'D06 it is dismissed without a note of why');

select * from finish();
rollback;
