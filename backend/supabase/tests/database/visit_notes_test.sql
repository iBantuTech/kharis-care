-- Task 18b: the visit_notes and visit_event_extras tables (migration 35):
-- protection, links and checks, the append-only guards, who sees what, and no
-- direct writes. Rules: backend/docs/visit-notes.md. Fake data only.
-- Everything rolls back.
begin;
create extension if not exists pgtap with schema extensions;
select plan(82);

-- ===== Temporary helpers (they disappear when the test ends) =====
-- Fake, deterministic ids from a short name.
create function pg_temp.u(n text) returns uuid language sql immutable as $$
  select md5('kharis-vno-' || n)::uuid
$$;

-- Membership id of a fake user.
create function pg_temp.mid(n text) returns uuid language sql stable as $$
  select m.id from public.memberships m where m.user_id = pg_temp.u(n)
$$;

-- Run a statement as a role and user; returns 'ok:<rows>' or 'error:<message>'.
create function pg_temp.exec_as(r text, uid uuid, q text) returns text
language plpgsql as $$
declare cnt bigint; msg text;
begin
  perform set_config('request.jwt.claims',
    case when uid is null then json_build_object('role', r)::text
         else json_build_object('sub', uid, 'role', r)::text end, true);
  begin
    execute 'set local role ' || quote_ident(r);
    execute q;
    get diagnostics cnt = row_count;
    msg := 'ok:' || cnt;
  exception when others then
    msg := 'error:' || sqlerrm;
  end;
  reset role;
  perform set_config('request.jwt.claims', '', true);
  return msg;
end $$;

-- Run a query as a role and user; returns 'ok:<first value>' or 'error:<message>'.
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

-- Run statements as postgres, force the deferred checks to run now, then undo
-- everything. Returns 'ok' or 'error:<message>'.
create function pg_temp.try(q text) returns text
language plpgsql as $$
declare msg text;
begin
  begin
    execute q;
    set constraints all immediate;
    raise exception 'kharis-test-undo';
  exception when others then
    msg := case when sqlerrm = 'kharis-test-undo' then 'ok' else 'error:' || sqlerrm end;
  end;
  set constraints all deferred;
  return msg;
end $$;

-- A valid fake note in Agency A: carer c1 writes about visit vA1.
create function pg_temp.base_note() returns jsonb language sql stable as $$
  select jsonb_build_object(
    'id', gen_random_uuid(), 'agency_id', pg_temp.u('agencyA'),
    'visit_id', pg_temp.u('vA1'), 'membership_id', pg_temp.mid('c1'),
    'body', 'A fake note about nothing real', 'corrects', null,
    'occurred_at', '2027-01-10 09:30:00+00', 'received_at', now(), 'late_entry', false)
$$;

-- The insert statement for the base note with some fields changed.
create function pg_temp.ins_note(changes jsonb default '{}') returns text language sql stable as $$
  select format(
    'insert into public.visit_notes select * from jsonb_populate_record(null::public.visit_notes, %L::jsonb)',
    pg_temp.base_note() || changes)
$$;

-- The insert statement for extras of an event (changes on top of an empty row
-- in Agency A).
create function pg_temp.ins_extra(ev text, changes jsonb) returns text language sql stable as $$
  select format(
    'insert into public.visit_event_extras select * from jsonb_populate_record(null::public.visit_event_extras, %L::jsonb)',
    jsonb_build_object('event_id', pg_temp.u(ev), 'agency_id', pg_temp.u('agencyA')) || changes)
$$;

-- A delete of one row while the erase marker names a client. Fails unless
-- exactly one row goes.
create function pg_temp.del_marked(cl text, tbl text, col text, id text) returns text
language sql stable as $$
  select format(
    'do $x$ declare n bigint; begin '
    'perform set_config(''kharis.erasing_client'', %L, true); '
    'delete from public.%I where %I = %L; '
    'get diagnostics n = row_count; '
    'if n <> 1 then raise exception ''deleted %% rows'', n; end if; end $x$',
    pg_temp.u(cl), tbl, col, pg_temp.u(id))
$$;

-- How many rows of a table a signed-in user sees through the API.
create function pg_temp.seen(n text, tbl text) returns text language sql as $$
  select pg_temp.q_as('authenticated', pg_temp.u(n),
    format('select count(*)::text from public.%I', tbl))
$$;

-- What a signed-in user gets from read_visit (migration 39, logged) of some
-- visits: the ids of one part ('events' or 'notes'), or the words of the refusal.
create function pg_temp.opened(n text, visits text[], part text) returns text language sql as $$
  select pg_temp.q_as('authenticated', pg_temp.u(n), format(
    'select string_agg(x ->> ''id'', '' '' order by x ->> ''id'') '
    'from unnest(%L::uuid[]) v, jsonb_array_elements(public.read_visit(v) -> %L) x',
    (select array_agg(pg_temp.u(s)) from unnest(visits) s), part))
$$;
-- The answer opened() must give for these rows.
create function pg_temp.these(names text[]) returns text language sql immutable as $$
  select 'ok:' || string_agg(pg_temp.u(s)::text, ' ' order by pg_temp.u(s)::text) from unnest(names) s
$$;

-- The extras a signed-in user gets from read_visit (migration 39, logged) of some
-- visits: 'event/device/reason/mock' for each event that has any.
create function pg_temp.opened_extras(n text, visits uuid[]) returns text language sql as $$
  select pg_temp.q_as('authenticated', pg_temp.u(n), format(
    'select string_agg(concat_ws(''/'', x ->> ''id'', coalesce(x ->> ''device_id'', ''-''), '
    'coalesce(x ->> ''location_reason'', ''-''), coalesce(x ->> ''is_mock'', ''-'')), '' '' order by x ->> ''id'') '
    'from unnest(%L::uuid[]) v, jsonb_array_elements(public.read_visit(v) -> ''events'') x '
    'where coalesce(x ->> ''device_id'', x ->> ''location_reason'', x ->> ''is_mock'') is not null', visits))
$$;
-- The same from the table itself, for a whole agency.
create function pg_temp.all_extras(agency text) returns text language sql stable as $$
  select 'ok:' || string_agg(concat_ws('/', x.event_id, coalesce(x.device_id::text, '-'), coalesce(x.location_reason, '-'),
                                       coalesce(x.is_mock::text, '-')), ' ' order by x.event_id::text)
    from public.visit_event_extras x where x.agency_id = pg_temp.u(agency)
$$;

-- ===== Fake data =====
-- Agency A: owner a > manager m > coordinator k > carers c1 and c2.
--   Clients clA and clA2 (responsible k). Visits vA1 (clA, c1), vA2 (clA2, c2).
--   Events: eA1 (c1 into vA1, with a location), eA2 (c1 out of vA1, no
--   location), eA3 (c2 into vA2, no location), eA4 (c2 out of vA2, no location).
--   Extras: on eA2 (device and timed_out) and eA3 (device only).
--   Notes: nA1 (c1 on vA1), nA2 (c1 corrects nA1), nA3 (c2 on vA2).
-- Agency B: owner bo > coordinator bk > carer bc. Client clB, visit vB1, event
--   eB1 (no location) with extras, event eB2 (out of vB1, no location, no
--   extras), note nB1.
-- ps is platform staff (no membership).
insert into auth.users (id, email)
select pg_temp.u(n), 'vno.' || n || '@test.local'
  from unnest(array['a', 'm', 'k', 'c1', 'c2', 'bo', 'bk', 'bc', 'ps']) n;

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
  perform pg_temp.do_as('k', format('select public.add_member(%L, %L, %L)',
    pg_temp.u('c1'), 'carer', 'Carer One A'));
  perform pg_temp.do_as('k', format('select public.add_member(%L, %L, %L)',
    pg_temp.u('c2'), 'carer', 'Carer Two A'));
  perform private.create_owner(pg_temp.u('agencyB'), pg_temp.u('bo'), 'Owner B');
  perform pg_temp.do_as('bo', format('select public.add_member(%L, %L, %L)',
    pg_temp.u('bk'), 'coordinator', 'Coord B'));
  perform pg_temp.do_as('bk', format('select public.add_member(%L, %L, %L)',
    pg_temp.u('bc'), 'carer', 'Carer B'));
end $$;

insert into public.clients
  (id, agency_id, display_name, date_of_birth, address_line1, town, postcode, responsible_member_id)
values
  (pg_temp.u('clA'),  pg_temp.u('agencyA'), 'Note Testclient A',  '1940-01-01', '1 Fake Street', 'Faketown', 'ZZ1 1ZZ', pg_temp.mid('k')),
  (pg_temp.u('clA2'), pg_temp.u('agencyA'), 'Note Testclient A2', '1941-02-02', '2 Fake Street', 'Faketown', 'ZZ1 1ZZ', pg_temp.mid('k')),
  (pg_temp.u('clB'),  pg_temp.u('agencyB'), 'Note Testclient B',  '1942-03-03', '3 Fake Street', 'Faketown', 'ZZ2 2ZZ', pg_temp.mid('bk'));

insert into public.visits
  (id, agency_id, client_id, assigned_member_id, planned_start, planned_end, created_by)
values
  (pg_temp.u('vA1'), pg_temp.u('agencyA'), pg_temp.u('clA'), pg_temp.mid('c1'),
   '2027-01-10 09:00+00', '2027-01-10 10:00+00', pg_temp.mid('k')),
  (pg_temp.u('vA2'), pg_temp.u('agencyA'), pg_temp.u('clA2'), pg_temp.mid('c2'),
   '2027-01-10 11:00+00', '2027-01-10 12:00+00', pg_temp.mid('k')),
  (pg_temp.u('vB1'), pg_temp.u('agencyB'), pg_temp.u('clB'), pg_temp.mid('bc'),
   '2027-01-10 09:00+00', '2027-01-10 10:00+00', pg_temp.mid('bk'));

insert into public.visit_events
  (id, agency_id, visit_id, membership_id, kind, occurred_at, latitude, longitude, accuracy_m, location_unavailable)
values
  (pg_temp.u('eA1'), pg_temp.u('agencyA'), pg_temp.u('vA1'), pg_temp.mid('c1'), 'check_in',
   '2027-01-10 09:02+00', 51.5, -0.12, 10, false),
  (pg_temp.u('eA2'), pg_temp.u('agencyA'), pg_temp.u('vA1'), pg_temp.mid('c1'), 'check_out',
   '2027-01-10 09:58+00', null, null, null, true),
  (pg_temp.u('eA3'), pg_temp.u('agencyA'), pg_temp.u('vA2'), pg_temp.mid('c2'), 'check_in',
   '2027-01-10 11:01+00', null, null, null, true),
  (pg_temp.u('eA4'), pg_temp.u('agencyA'), pg_temp.u('vA2'), pg_temp.mid('c2'), 'check_out',
   '2027-01-10 11:59+00', null, null, null, true),
  (pg_temp.u('eB1'), pg_temp.u('agencyB'), pg_temp.u('vB1'), pg_temp.mid('bc'), 'check_in',
   '2027-01-10 09:03+00', null, null, null, true),
  (pg_temp.u('eB2'), pg_temp.u('agencyB'), pg_temp.u('vB1'), pg_temp.mid('bc'), 'check_out',
   '2027-01-10 09:57+00', null, null, null, true);

insert into public.visit_event_extras (event_id, agency_id, device_id, location_reason, is_mock) values
  (pg_temp.u('eA2'), pg_temp.u('agencyA'), pg_temp.u('device-c1'), 'timed_out', null),
  (pg_temp.u('eA3'), pg_temp.u('agencyA'), pg_temp.u('device-c2'), null, null),
  (pg_temp.u('eB1'), pg_temp.u('agencyB'), null, null, false);

insert into public.visit_notes
  (id, agency_id, visit_id, membership_id, body, corrects, occurred_at)
values
  (pg_temp.u('nA1'), pg_temp.u('agencyA'), pg_temp.u('vA1'), pg_temp.mid('c1'),
   'Fake note one', null, '2027-01-10 09:20+00'),
  (pg_temp.u('nA2'), pg_temp.u('agencyA'), pg_temp.u('vA1'), pg_temp.mid('c1'),
   'Fake note one, corrected', pg_temp.u('nA1'), '2027-01-10 09:25+00'),
  (pg_temp.u('nA3'), pg_temp.u('agencyA'), pg_temp.u('vA2'), pg_temp.mid('c2'),
   'Fake note three', null, '2027-01-10 11:20+00'),
  (pg_temp.u('nB1'), pg_temp.u('agencyB'), pg_temp.u('vB1'), pg_temp.mid('bc'),
   'Fake note B', null, '2027-01-10 09:20+00');

-- Run every pending deferred check once now, so the tests below start clean.
set constraints all immediate;
set constraints all deferred;

-- ===== P01-P12: protection =====
select ok((select c.relrowsecurity from pg_class c where c.oid = 'public.visit_notes'::regclass),
  'P01 row-level security is on for visit_notes');
select is(
  (select string_agg(a.attname::text, ', ' order by a.attname::text collate "C")
     from pg_attribute a
    where a.attrelid = 'public.visit_notes'::regclass and a.attnum > 0 and not a.attisdropped
      and has_column_privilege('authenticated', 'public.visit_notes'::regclass, a.attnum, 'select')),
  'agency_id, body, corrects, id, late_entry, membership_id, occurred_at, received_at, visit_id',
  'P02 signed-in users may select exactly the 9 note columns');
select ok(not has_table_privilege('authenticated', 'public.visit_notes', 'insert,update,delete,truncate')
          and not has_any_column_privilege('authenticated', 'public.visit_notes', 'insert,update'),
  'P03 signed-in users may not insert, update, delete or truncate notes');
select ok(not has_table_privilege('anon', 'public.visit_notes',
                                  'select,insert,update,delete,truncate,references,trigger')
          and not has_any_column_privilege('anon', 'public.visit_notes', 'select,insert,update,references'),
  'P04 anon holds no privilege on visit_notes');
select ok(has_table_privilege('service_role', 'public.visit_notes', 'select')
          and not has_table_privilege('service_role', 'public.visit_notes', 'insert,update,delete,truncate')
          and not has_any_column_privilege('service_role', 'public.visit_notes', 'insert,update'),
  'P05 the service role may read notes, but not insert, update, delete or truncate them');
select ok(not has_function_privilege('authenticated', 'private.visit_notes_guard()', 'execute')
          and not has_function_privilege('anon', 'private.visit_notes_guard()', 'execute'),
  'P06 the notes guard cannot be called from the API');
select ok((select c.relrowsecurity from pg_class c where c.oid = 'public.visit_event_extras'::regclass),
  'P07 row-level security is on for visit_event_extras');
select is(
  (select string_agg(a.attname::text, ', ' order by a.attname::text collate "C")
     from pg_attribute a
    where a.attrelid = 'public.visit_event_extras'::regclass and a.attnum > 0 and not a.attisdropped
      and has_column_privilege('authenticated', 'public.visit_event_extras'::regclass, a.attnum, 'select')),
  'agency_id, device_id, event_id, is_mock, location_reason',
  'P08 signed-in users may select exactly the 5 extras columns');
select ok(not has_table_privilege('authenticated', 'public.visit_event_extras', 'insert,update,delete,truncate')
          and not has_any_column_privilege('authenticated', 'public.visit_event_extras', 'insert,update'),
  'P09 signed-in users may not insert, update, delete or truncate extras');
select ok(not has_table_privilege('anon', 'public.visit_event_extras',
                                  'select,insert,update,delete,truncate,references,trigger')
          and not has_any_column_privilege('anon', 'public.visit_event_extras', 'select,insert,update,references'),
  'P10 anon holds no privilege on visit_event_extras');
select ok(has_table_privilege('service_role', 'public.visit_event_extras', 'select')
          and not has_table_privilege('service_role', 'public.visit_event_extras', 'insert,update,delete,truncate')
          and not has_any_column_privilege('service_role', 'public.visit_event_extras', 'insert,update'),
  'P11 the service role may read extras, but not insert, update, delete or truncate them');
select ok(not has_function_privilege('authenticated', 'private.visit_event_extras_guard()', 'execute')
          and not has_function_privilege('anon', 'private.visit_event_extras_guard()', 'execute')
          and not has_function_privilege('authenticated', 'private.visit_event_extras_check_reason()', 'execute')
          and not has_function_privilege('anon', 'private.visit_event_extras_check_reason()', 'execute'),
  'P12 the extras guard and reason check cannot be called from the API');

-- ===== K01-K16: note links and checks (as postgres, so the table itself refuses) =====
select is(pg_temp.try(pg_temp.ins_note()), 'ok',
  'K01 a normal note is accepted');
select matches(pg_temp.try(pg_temp.ins_note(jsonb_build_object('visit_id', pg_temp.u('vB1')))),
  'visit_notes_visit_same_agency_fkey',
  'K02 a note cannot point at another agency''s visit');
select matches(pg_temp.try(pg_temp.ins_note(jsonb_build_object('membership_id', pg_temp.mid('bc')))),
  'visit_notes_author_same_agency_fkey',
  'K03 a note cannot be written by a member of another agency');
select matches(pg_temp.try(pg_temp.ins_note(jsonb_build_object('body', E' \n\t '))),
  'visit_notes_body_check',
  'K04 a blank note is refused');
select is(pg_temp.try(pg_temp.ins_note(jsonb_build_object('body', repeat('n', 1500)))), 'ok',
  'K05 a note of exactly 1,500 characters is accepted');
select matches(pg_temp.try(pg_temp.ins_note(jsonb_build_object('body', repeat('n', 1501)))),
  'visit_notes_body_check',
  'K06 a note of 1,501 characters is refused');
-- chr(8364) is the euro sign: one character, three bytes in UTF-8.
select is(pg_temp.try(pg_temp.ins_note(jsonb_build_object('body', repeat(chr(8364), 1000)))), 'ok',
  'K07 1,000 three-byte characters (exactly 3,000 bytes) are accepted');
select matches(pg_temp.try(pg_temp.ins_note(jsonb_build_object('body', repeat(chr(8364), 1001)))),
  'visit_notes_body_check',
  'K08 1,001 three-byte characters (3,003 bytes, under 1,500 characters) are refused');
select matches(pg_temp.try(pg_temp.ins_note('{"occurred_at": "infinity"}')),
  'visit_notes_occurred_at_check',
  'K09 an endless time is refused');
select matches(pg_temp.try(pg_temp.ins_note(jsonb_build_object(
    'id', pg_temp.u('n-self'), 'corrects', pg_temp.u('n-self')))),
  'visit_notes_corrects_not_self_check',
  'K10 a note cannot correct itself');
select matches(pg_temp.try(pg_temp.ins_note(jsonb_build_object('corrects', pg_temp.u('nA3')))),
  'visit_notes_corrects_own_note_fkey',
  'K11 a note cannot correct another author''s note on another visit');
select matches(pg_temp.try(pg_temp.ins_note(jsonb_build_object(
    'membership_id', pg_temp.mid('c2'), 'corrects', pg_temp.u('nA1')))),
  'visit_notes_corrects_own_note_fkey',
  'K12 a note cannot correct another author''s note on the same visit');
select is(pg_temp.try(pg_temp.ins_note(jsonb_build_object('corrects', pg_temp.u('nA1')))), 'ok',
  'K13 the author can correct their own note on the same visit');
select matches(pg_temp.try(pg_temp.ins_note(jsonb_build_object('id', pg_temp.u('nA1')))),
  'visit_notes_pkey',
  'K14 a repeated note id is refused');
-- chr(1) is a control character: one byte, but six when written as JSON (\u0001).
select is(pg_temp.try(pg_temp.ins_note(jsonb_build_object('body', repeat(chr(1), 500)))), 'ok',
  'K15 500 control characters (exactly 3,000 bytes as sent) are accepted');
select matches(pg_temp.try(pg_temp.ins_note(jsonb_build_object('body', repeat(chr(1), 501)))),
  'visit_notes_body_check',
  'K16 501 control characters (3,006 bytes as sent, 501 in storage) are refused');

-- ===== X01-X09: extras links and checks (as postgres) =====
select is(pg_temp.try(pg_temp.ins_extra('eA1', jsonb_build_object('device_id', pg_temp.u('device-c1')))),
  'ok',
  'X01 a device id for an event with a location is accepted');
select is(pg_temp.try(pg_temp.ins_extra('eA1', '{"is_mock": true}')), 'ok',
  'X02 "the location was faked" alone is accepted');
select is(pg_temp.try(pg_temp.ins_extra('eA1', '{"location_reason": "timed_out"}')),
  'error:A reason for no location cannot be stored for an event that has a location',
  'X03 a reason for no location is refused when the event has a location');
select is(pg_temp.try(pg_temp.ins_extra('eA4', '{"location_reason": "permission_denied"}')), 'ok',
  'X04 a reason is accepted when the event has no location');
select matches(pg_temp.try(pg_temp.ins_extra('eA4', '{"location_reason": "gps_broke"}')),
  'visit_event_extras_location_reason_check',
  'X05 an unknown reason code is refused by the table');
select matches(pg_temp.try(pg_temp.ins_extra('eA4', '{}')),
  'visit_event_extras_not_empty_check',
  'X06 a row with nothing in it is refused');
select matches(pg_temp.try(pg_temp.ins_extra('eB2', '{"is_mock": false}')),
  'visit_event_extras_event_same_agency_fkey',
  'X07 extras cannot point at another agency''s event');
select matches(pg_temp.try(pg_temp.ins_extra('no-such-event', '{"is_mock": false}')),
  'visit_event_extras_event_same_agency_fkey',
  'X08 extras cannot point at an event that does not exist');
select matches(pg_temp.try(pg_temp.ins_extra('eA2', '{"is_mock": false}')),
  'visit_event_extras_pkey',
  'X09 an event has at most one row of extras');

-- ===== G01-G14: the guards (as postgres, so they hold on every path) =====
select is(pg_temp.try(format(
    'update public.visit_notes set body = ''changed'' where id = %L', pg_temp.u('nA3'))),
  'error:Visit notes cannot be changed or deleted',
  'G01 a note cannot be changed');
select is(pg_temp.try(format('delete from public.visit_notes where id = %L', pg_temp.u('nA3'))),
  'error:Visit notes cannot be changed or deleted',
  'G02 a note cannot be deleted');
select is(pg_temp.try('truncate public.visit_notes'),
  'error:Visit notes cannot be changed or deleted',
  'G03 the notes table cannot be truncated');
select is(pg_temp.try(pg_temp.del_marked('clA2', 'visit_notes', 'id', 'nA3')), 'ok',
  'G04 with the erase marker, a note of that client can be deleted');
select is(pg_temp.try(pg_temp.del_marked('clA', 'visit_notes', 'id', 'nA3')),
  'error:Visit notes cannot be changed or deleted',
  'G05 the erase marker does not open another client''s notes');
select is(pg_temp.try(format(
    'select set_config(''kharis.erasing_client'', %L, true); '
    'update public.visit_notes set body = ''changed'' where id = %L',
    pg_temp.u('clA2'), pg_temp.u('nA3'))),
  'error:Visit notes cannot be changed or deleted',
  'G06 the erase marker never allows a change to a note');
select is(pg_temp.exec_as('service_role', null, pg_temp.del_marked('clA2', 'visit_notes', 'id', 'nA3')),
  'error:permission denied for table visit_notes',
  'G07 the service role cannot delete a note, even with the marker');
select is(pg_temp.exec_as('authenticated', pg_temp.u('a'), pg_temp.del_marked('clA2', 'visit_notes', 'id', 'nA3')),
  'error:permission denied for table visit_notes',
  'G08 the owner cannot delete a note, even with the marker');
select is(pg_temp.try(format(
    'update public.visit_event_extras set is_mock = true where event_id = %L', pg_temp.u('eA2'))),
  'error:Visit event extras cannot be changed or deleted',
  'G09 extras cannot be changed');
select is(pg_temp.try(format('delete from public.visit_event_extras where event_id = %L', pg_temp.u('eA2'))),
  'error:Visit event extras cannot be changed or deleted',
  'G10 extras cannot be deleted');
select is(pg_temp.try('truncate public.visit_event_extras'),
  'error:Visit event extras cannot be changed or deleted',
  'G11 the extras table cannot be truncated');
select is(pg_temp.try(pg_temp.del_marked('clA', 'visit_event_extras', 'event_id', 'eA2')), 'ok',
  'G12 with the erase marker, extras of that client''s event can be deleted');
select is(pg_temp.try(pg_temp.del_marked('clA2', 'visit_event_extras', 'event_id', 'eA2')),
  'error:Visit event extras cannot be changed or deleted',
  'G13 the erase marker does not open another client''s extras');
select is(pg_temp.exec_as('service_role', null, pg_temp.del_marked('clA', 'visit_event_extras', 'event_id', 'eA2')),
  'error:permission denied for table visit_event_extras',
  'G14 the service role cannot delete extras, even with the marker');

-- ===== R01-R25: who sees what =====
-- Directly from the table everybody reads only their own (since migration 41).
-- Managers get the rest from read_visit, which is logged.
select is(pg_temp.seen('a', 'visit_notes'), 'ok:0', 'R01 the owner, with no note of their own, reads none directly');
select is(pg_temp.opened('a', array['vA1', 'vA2'], 'notes'), pg_temp.these(array['nA1', 'nA2', 'nA3']),
  'R19 the owner gets all 3 of the agency''s notes from read_visit');
select is(pg_temp.seen('m', 'visit_notes'), 'ok:0', 'R02 the manager, with no note of their own, reads none directly');
select is(pg_temp.opened('m', array['vA1', 'vA2'], 'notes'), pg_temp.these(array['nA1', 'nA2', 'nA3']),
  'R20 the manager gets all 3 of the agency''s notes from read_visit');
select is(pg_temp.seen('k', 'visit_notes'), 'ok:0', 'R03 the coordinator, with no note of their own, reads none directly');
select is(pg_temp.opened('k', array['vA1', 'vA2'], 'notes'), pg_temp.these(array['nA1', 'nA2', 'nA3']),
  'R21 the coordinator gets all 3 of the agency''s notes from read_visit');
select is(pg_temp.seen('c1', 'visit_notes'), 'ok:2', 'R04 Carer 1 sees exactly their own 2 notes');
select is(pg_temp.seen('c2', 'visit_notes'), 'ok:1', 'R05 Carer 2 sees exactly their own 1 note');
select is(pg_temp.q_as('authenticated', pg_temp.u('c2'),
    format('select count(*)::text from public.visit_notes where membership_id = %L', pg_temp.mid('c1'))),
  'ok:0',
  'R06 Carer 2 sees none of Carer 1''s notes');
select is(pg_temp.q_as('authenticated', pg_temp.u('bc'),
    format('select count(*)::text from public.visit_notes where agency_id = %L', pg_temp.u('agencyA'))),
  'ok:0',
  'R07 Agency B''s carer sees none of Agency A''s notes');
select is(pg_temp.seen('bk', 'visit_notes'), 'ok:0',
  'R08 Agency B''s coordinator, with no note of their own, reads none directly');
select is(pg_temp.opened('bk', array['vB1'], 'notes') || ' / ' || pg_temp.opened('bk', array['vA1'], 'notes'),
  pg_temp.these(array['nB1']) || ' / error:You cannot see this visit',
  'R22 Agency B''s coordinator gets only Agency B''s note from read_visit');
select is(pg_temp.seen('ps', 'visit_notes'), 'ok:0', 'R09 platform staff see no notes through the API');
select matches(pg_temp.q_as('anon', null, 'select count(*)::text from public.visit_notes'),
  '^error:permission denied',
  'R10 anon cannot read notes');
select is(pg_temp.seen('k', 'visit_event_extras'), 'ok:0',
  'R11 the coordinator, with no event of their own, reads no extras directly');
select is(pg_temp.opened_extras('k', array[pg_temp.u('vA1'), pg_temp.u('vA2')]), pg_temp.all_extras('agencyA'),
  'R23 the coordinator gets the agency''s 2 rows of extras from read_visit');
select is(pg_temp.seen('c1', 'visit_event_extras'), 'ok:1',
  'R12 Carer 1 sees only the extras of their own event');
select is(pg_temp.seen('c2', 'visit_event_extras'), 'ok:1',
  'R13 Carer 2 sees only the extras of their own event');
select is(pg_temp.q_as('authenticated', pg_temp.u('bk'),
    format('select count(*)::text from public.visit_event_extras where agency_id = %L', pg_temp.u('agencyA'))),
  'ok:0',
  'R14 Agency B''s coordinator sees none of Agency A''s extras');
select is(pg_temp.opened_extras('bk', array[pg_temp.u('vB1')]) || ' / ' || pg_temp.opened_extras('bk', array[pg_temp.u('vA1')]),
  pg_temp.all_extras('agencyB') || ' / error:You cannot see this visit',
  'R24 Agency B''s coordinator gets only Agency B''s extras from read_visit');
select is(pg_temp.seen('ps', 'visit_event_extras'), 'ok:0', 'R15 platform staff see no extras through the API');
select matches(pg_temp.q_as('anon', null, 'select count(*)::text from public.visit_event_extras'),
  '^error:permission denied',
  'R16 anon cannot read extras');

do $$
begin
  perform pg_temp.do_as('m', format('select public.deactivate_member(%L)', pg_temp.mid('c1')));
end $$;

select is(pg_temp.seen('c1', 'visit_notes') || ' ' || pg_temp.seen('c1', 'visit_event_extras'),
  'ok:0 ok:0',
  'R17 the deactivated Carer 1 sees no notes and no extras');
select is(pg_temp.q_as('authenticated', pg_temp.u('k'),
    format('select count(*)::text from public.visit_notes where membership_id = %L', pg_temp.mid('c1'))),
  'ok:0',
  'R18 the coordinator reads none of the deactivated Carer 1''s notes directly');
select is(pg_temp.opened('k', array['vA1'], 'notes'), pg_temp.these(array['nA1', 'nA2']),
  'R25 the coordinator still gets the deactivated Carer 1''s 2 notes from read_visit');

do $$
begin
  perform pg_temp.do_as('m', format('select public.reactivate_member(%L)', pg_temp.mid('c1')));
end $$;

-- ===== W01-W06: no direct writes through the API =====
select is(pg_temp.exec_as('authenticated', pg_temp.u('c1'), pg_temp.ins_note()),
  'error:permission denied for table visit_notes',
  'W01 a carer cannot insert a note directly');
select is(pg_temp.exec_as('authenticated', pg_temp.u('c1'), format(
    'update public.visit_notes set body = ''changed'' where id = %L', pg_temp.u('nA1'))),
  'error:permission denied for table visit_notes',
  'W02 a carer cannot change their own note');
select is(pg_temp.exec_as('authenticated', pg_temp.u('c1'), format(
    'delete from public.visit_notes where id = %L', pg_temp.u('nA2'))),
  'error:permission denied for table visit_notes',
  'W03 a carer cannot delete their own note');
select is(pg_temp.exec_as('authenticated', pg_temp.u('k'), pg_temp.ins_note()),
  'error:permission denied for table visit_notes',
  'W04 a coordinator cannot insert a note directly');
select is(pg_temp.exec_as('authenticated', pg_temp.u('c1'),
    pg_temp.ins_extra('eA1', '{"is_mock": false}')),
  'error:permission denied for table visit_event_extras',
  'W05 a carer cannot insert extras directly');
select is(pg_temp.exec_as('authenticated', pg_temp.u('k'), format(
    'update public.visit_event_extras set is_mock = true where event_id = %L', pg_temp.u('eA2'))),
  'error:permission denied for table visit_event_extras',
  'W06 a coordinator cannot change extras');

select * from finish();
rollback;
