-- Task 13: held records (migration 20): the table's protection and row checks,
-- the upload door submit_probe_note (stored, duplicate, held, already_held,
-- tampering, invalid records, a contained agency), the caps, and who sees what.
-- Docs: backend/docs/held-records.md. Fake data only (@test.local). Everything rolls back.
--
-- Not covered here: the fence race (an author deactivated between the first
-- check and the re-read after the lock, held as access_changed). It needs two
-- connections, which pgTAP cannot open inside one test transaction. Its two
-- sides are covered: a deactivated author is held (S07), an active author is
-- stored (S01, S04). The planned two-connection concurrency script must cover
-- the race itself.
begin;
create extension if not exists pgtap with schema extensions;
select plan(94);

-- ===== Temporary helpers (they disappear when the test ends) =====
-- Fake, deterministic ids from a short name.
create function pg_temp.u(n text) returns uuid language sql immutable as $$
  select md5('kharis-held-' || n)::uuid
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

-- Run one statement as postgres (the SQL editor), then undo everything.
-- Returns 'ok' or 'error:<message>'.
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

-- submit_probe_note as a signed-in user. Agency and member default to the
-- caller's own; pass them to tamper. Returns 'ok:<outcome>/<reason or ->'
-- or 'error:<message>'.
create function pg_temp.submit(who text, rid uuid, note text, corr uuid default null,
                               ag uuid default null, mem uuid default null,
                               dev timestamptz default '2026-12-01 10:00:00+00')
returns text language sql as $$
  select pg_temp.q_as('authenticated', pg_temp.u(who), format(
    'select f.r->>''outcome'' || ''/'' || coalesce(f.r->>''reason_code'', ''-'') '
    'from public.submit_probe_note(%L, %L, %L, %L, %L, %L) as f(r)',
    rid,
    coalesce(ag, (select m.agency_id from public.memberships m where m.user_id = pg_temp.u(who))),
    coalesce(mem, pg_temp.mid(who)),
    note, corr, dev))
$$;

-- An insert into held_records on the operator path, for the row checks.
create function pg_temp.hins(rid text, target text default 'sync_probe',
                             reason text default 'invalid_record', st text default 'held',
                             pay jsonb default '{}', by_ uuid default null,
                             at_ timestamptz default null, dr text default null,
                             dn text default null, mem text default 'k2',
                             ag text default 'agencyA')
returns text language sql stable as $$
  select format(
    'insert into public.held_records (agency_id, membership_id, target_table, record_id, '
    'payload, reason_code, status, decided_by, decided_at, dismiss_reason, dismiss_note) '
    'values (%L, %L, %L, %L, %L, %L, %L, %L, %L, %L, %L)',
    pg_temp.u(ag), pg_temp.mid(mem), target, pg_temp.u(rid), pay, reason, st, by_, at_, dr, dn)
$$;

-- How many held rows with this record id a signed-in user sees.
create function pg_temp.vis(who text, rid text) returns text language sql as $$
  select pg_temp.q_as('authenticated', pg_temp.u(who), format(
    'select count(*)::text from public.held_records where record_id = %L', pg_temp.u(rid)))
$$;

-- Open a held record with read_held_record (migration 40, logged): 'ok:<the
-- phone's record id>' or the words of the refusal.
create function pg_temp.opens(who text, rid text) returns text language sql as $$
  select pg_temp.q_as('authenticated', pg_temp.u(who), format(
    'select public.read_held_record(%L) ->> ''record_id''',
    (select h.id from public.held_records h where h.record_id = pg_temp.u(rid))))
$$;

-- ===== Fake data =====
-- Agency A: owner a > manager m > coordinators co and co2 (peers);
--   co > carers k1, k2, kd (kd deactivated by co); co2 > carer k3.
-- Agency B: owner b > carer bk.
-- Agency C: owner c > carer ck, then contained.
-- ps is platform staff (no membership).
-- sync_probe rows (operator path): row-k2 (k2) and row-bk (bk).
-- One planted held row (operator path): record 'planted', author k2.
insert into auth.users (id, email)
select pg_temp.u(n), n || '@test.local'
  from unnest(array['a', 'm', 'co', 'co2', 'k1', 'k2', 'kd', 'k3',
                    'b', 'bk', 'c', 'ck', 'ps']) n;

insert into public.agencies (id, name, country_code, time_zone) values
  (pg_temp.u('agencyA'), 'Agency A', 'GB', 'Europe/London'),
  (pg_temp.u('agencyB'), 'Agency B', 'GB', 'Europe/London'),
  (pg_temp.u('agencyC'), 'Agency C', 'GB', 'Europe/London');

insert into private.platform_staff (user_id) values (pg_temp.u('ps'));

do $$
begin
  perform private.create_owner(pg_temp.u('agencyA'), pg_temp.u('a'), 'A');
  perform pg_temp.add_as('a', 'm', 'registered_manager', 'M');
  perform pg_temp.add_as('m', 'co', 'coordinator', 'CO');
  perform pg_temp.add_as('m', 'co2', 'coordinator', 'CO2');
  perform pg_temp.add_as('co', 'k1', 'carer', 'K1');
  perform pg_temp.add_as('co', 'k2', 'carer', 'K2');
  perform pg_temp.add_as('co', 'kd', 'carer', 'KD');
  perform pg_temp.add_as('co2', 'k3', 'carer', 'K3');
  perform private.create_owner(pg_temp.u('agencyB'), pg_temp.u('b'), 'B');
  perform pg_temp.add_as('b', 'bk', 'carer', 'BK');
  perform private.create_owner(pg_temp.u('agencyC'), pg_temp.u('c'), 'C');
  perform pg_temp.add_as('c', 'ck', 'carer', 'CK');
end $$;

insert into public.sync_probe (id, agency_id, membership_id, note, device_created_at) values
  (pg_temp.u('row-k2'), pg_temp.u('agencyA'), pg_temp.mid('k2'), 'fixture k2', now()),
  (pg_temp.u('row-bk'), pg_temp.u('agencyB'), pg_temp.mid('bk'), 'fixture bk', now());

insert into public.held_records
  (agency_id, membership_id, target_table, record_id, payload, reason_code)
values
  (pg_temp.u('agencyA'), pg_temp.mid('k2'), 'sync_probe', pg_temp.u('planted'),
   '{}', 'author_not_active');

-- Run every pending deferred check once now, so the steps below start clean.
set constraints all immediate;
set constraints all deferred;

do $$
declare r text;
begin
  -- kd is deactivated by their coordinator through the real function.
  r := pg_temp.q_as('authenticated', pg_temp.u('co'),
         format('select public.deactivate_member(%L)::text', pg_temp.mid('kd')));
  if r not like 'ok:%' then
    raise exception 'fixture: deactivate kd failed: %', r;
  end if;
  -- Agency C is contained by an operator.
  perform private.contain_agency(pg_temp.u('agencyC'));
end $$;

set constraints all immediate;
set constraints all deferred;

-- ===== P01-P22: protection =====
select ok((select c.relrowsecurity from pg_class c where c.oid = 'public.held_records'::regclass),
  'P01 row-level security is on');
select is(
  (select 'whole table: ' || coalesce(string_agg(p, ',' order by p), 'nothing')
     from unnest(array['select', 'insert', 'update', 'delete', 'truncate']) p
    where has_table_privilege('authenticated', 'public.held_records', p))
  || '; not readable: '
  || (select coalesce(string_agg(a.attname::text, ',' order by a.attname::text), 'nothing')
        from pg_attribute a
       where a.attrelid = 'public.held_records'::regclass and a.attnum > 0 and not a.attisdropped
         and not has_column_privilege('authenticated', a.attrelid, a.attnum, 'select')),
  'whole table: nothing; not readable: client_id',
  'P02 signed-in users may only select, and every column but client_id');
select ok(not has_any_column_privilege('authenticated', 'public.held_records', 'insert')
      and not has_any_column_privilege('authenticated', 'public.held_records', 'update'),
  'P03 signed-in users hold no column insert or update right');
select is(
  (select coalesce(string_agg(p, ',' order by p), '')
     from unnest(array['select', 'insert', 'update', 'delete', 'truncate', 'references', 'trigger']) p
    where has_table_privilege('anon', 'public.held_records', p)),
  '',
  'P04 anon holds no privilege');
select is(
  (select coalesce(string_agg(p, ',' order by p), '')
     from unnest(array['select', 'insert', 'update', 'delete', 'truncate']) p
    where has_table_privilege('service_role', 'public.held_records', p)),
  'select',
  'P05 the service role may only select');
select is(pg_temp.try('delete from public.held_records'),
  'error:Held records cannot be deleted',
  'P06 postgres cannot delete a held record');
select is(pg_temp.try('truncate public.held_records'),
  'error:Held records cannot be deleted',
  'P07 postgres cannot truncate held records');
select is(pg_temp.try(format(
    'update public.held_records set reason_code = %L where record_id = %L',
    'invalid_record', pg_temp.u('planted'))),
  'error:Held records can only be decided or erased',
  'P08 the reason code cannot be changed');
select is(pg_temp.try(format(
    'update public.held_records set payload = %L where record_id = %L',
    '{"note": "changed"}', pg_temp.u('planted'))),
  'error:Held records can only be decided or erased',
  'P09 the content cannot be changed');
select is(pg_temp.try(format(
    'update public.held_records set status = %L, decided_by = %L, decided_at = now(), '
    'dismiss_reason = %L where record_id = %L',
    'dismissed', pg_temp.mid('co'), 'other', pg_temp.u('planted'))),
  'ok',
  'P10 a decision (held to dismissed) passes the guard');
select is(pg_temp.try(format(
    'do $x$ begin '
    'update public.held_records set status = %L, decided_by = %L, decided_at = now(), '
    'dismiss_reason = %L where record_id = %L; '
    'update public.held_records set status = %L, dismiss_reason = null where record_id = %L; '
    'end $x$',
    'dismissed', pg_temp.mid('co'), 'other', pg_temp.u('planted'),
    'accepted', pg_temp.u('planted'))),
  'error:Held records can only be decided or erased',
  'P11 a decided record cannot be decided again');
select is(pg_temp.try(format(
    'update public.held_records set payload = null where record_id = %L', pg_temp.u('planted'))),
  'error:Held records can only be decided or erased',
  'P12 a record with no client cannot be "erased"');
select matches(pg_temp.exec_as('service_role', null, 'delete from public.held_records'),
  '^error:permission denied',
  'P13 the service role cannot delete');
select matches(pg_temp.exec_as('service_role', null, 'truncate public.held_records'),
  '^error:permission denied',
  'P14 the service role cannot truncate');
select matches(pg_temp.exec_as('service_role', null,
    'update public.held_records set status = ''dismissed'''),
  '^error:permission denied',
  'P15 the service role cannot update');
select is(pg_temp.q_as('service_role', null, 'select count(*)::text from public.held_records'),
  'ok:' || (select count(*) from public.held_records)::text,
  'P16 the service role can read every held record');
select matches(pg_temp.exec_as('authenticated', pg_temp.u('k1'),
    pg_temp.hins('p17', mem => 'k1')),
  '^error:permission denied',
  'P17 a signed-in user cannot insert a held record directly');
select matches(pg_temp.exec_as('authenticated', pg_temp.u('m'),
    'update public.held_records set status = ''dismissed'''),
  '^error:permission denied',
  'P18 a signed-in manager cannot update a held record directly');
select is((select count(*)::int from pg_publication_tables t where t.tablename = 'held_records'),
  0,
  'P19 held_records is in no publication');
select ok(has_function_privilege('authenticated',
            'public.submit_probe_note(uuid,uuid,uuid,text,uuid,timestamptz)', 'execute')
      and not has_function_privilege('anon',
            'public.submit_probe_note(uuid,uuid,uuid,text,uuid,timestamptz)', 'execute'),
  'P20 submit_probe_note: signed-in users may call it, anon may not');
select ok(not has_function_privilege('authenticated', 'private.held_records_guard()', 'execute')
      and not has_function_privilege('anon', 'private.held_records_guard()', 'execute'),
  'P21 the guard function cannot be called from the API');
select ok((select p.prosecdef and 'search_path=""' = any(p.proconfig)
             from pg_proc p
            where p.oid = 'public.submit_probe_note(uuid,uuid,uuid,text,uuid,timestamptz)'::regprocedure),
  'P22 submit_probe_note is security definer with an empty search_path');

-- ===== C01-C14: row checks (operator path, each undone) =====
select is(pg_temp.try(pg_temp.hins('c01')), 'ok',
  'C01 a valid held row');
select matches(pg_temp.try(pg_temp.hins('c02', target => 'clients')),
  'held_records_target_table_check',
  'C02 an unknown target table is refused');
select matches(pg_temp.try(pg_temp.hins('c03', reason => 'other')),
  'held_records_reason_code_check',
  'C03 an unknown reason code is refused');
-- An unknown status breaks both checks; Postgres reports whichever it runs first.
select matches(pg_temp.try(pg_temp.hins('c04', st => 'lost')),
  'violates check constraint "held_records_(status|decision)_check"',
  'C04 an unknown status is refused');
select matches(pg_temp.try(pg_temp.hins('c05', pay => '[]')),
  'held_records_payload_check',
  'C05 a payload that is not an object is refused');
select matches(pg_temp.try(pg_temp.hins('c06', pay => jsonb_build_object('note', repeat('x', 4100)))),
  'held_records_payload_check',
  'C06 a payload over 4096 bytes is refused');
select matches(pg_temp.try(pg_temp.hins('c07', st => 'accepted')),
  'held_records_decision_check',
  'C07 accepted with nobody deciding is refused');
select matches(pg_temp.try(pg_temp.hins('c08', by_ => pg_temp.mid('co'), at_ => now())),
  'held_records_decision_check',
  'C08 held with a decision is refused');
select matches(pg_temp.try(pg_temp.hins('c09', st => 'dismissed', by_ => pg_temp.mid('co'),
                                        at_ => now())),
  'held_records_decision_check',
  'C09 dismissed with no reason is refused');
select matches(pg_temp.try(pg_temp.hins('c10', st => 'dismissed', by_ => pg_temp.mid('co'),
                                        at_ => now(), dr => 'bored')),
  'held_records_dismiss_reason_check',
  'C10 an unknown dismiss reason is refused');
select matches(pg_temp.try(pg_temp.hins('c11', st => 'dismissed', by_ => pg_temp.mid('co'),
                                        at_ => now(), dr => 'other', dn => '   ')),
  'held_records_dismiss_note_check',
  'C11 a blank dismiss note is refused');
select matches(pg_temp.try(pg_temp.hins('c12', st => 'dismissed', by_ => pg_temp.mid('co'),
                                        at_ => now(), dr => 'other', dn => repeat('n', 501))),
  'held_records_dismiss_note_check',
  'C12 a dismiss note over 500 characters is refused');
select matches(pg_temp.try(pg_temp.hins('c13', mem => 'bk', ag => 'agencyA')),
  'held_records_author_same_agency_fkey',
  'C13 an author from another agency is refused');
select matches(pg_temp.try(pg_temp.hins('planted')),
  'held_records_record_key',
  'C14 the same record cannot be held twice');

-- ===== S01-S33: submit_probe_note =====
-- (a) an active author: stored.
select is(pg_temp.submit('k1', pg_temp.u('rec-s01'), 'hello'), 'ok:stored/-',
  'S01 an active carer''s note is stored');
select is((select count(*)::int from public.sync_probe s
            where s.id = pg_temp.u('rec-s01') and s.membership_id = pg_temp.mid('k1')
              and s.note = 'hello' and s.device_created_at = '2026-12-01 10:00:00+00'),
  1,
  'S02 the note is in sync_probe as sent');
select is((select count(*)::int from public.held_records h where h.record_id = pg_temp.u('rec-s01'))
        + (select count(*)::int from public.audit_events e
            where e.action like 'held_record.%' and e.details->>'record_id' = pg_temp.u('rec-s01')::text),
  0,
  'S03 a stored note is not held and writes no held event');
select is(pg_temp.submit('co', pg_temp.u('rec-s04'), 'from the office'), 'ok:stored/-',
  'S04 an active coordinator''s note is stored (the agency-lock path)');
-- (b) the same note again: duplicate.
select is(pg_temp.submit('k1', pg_temp.u('rec-s01'), 'hello'), 'ok:duplicate/-',
  'S05 the same note sent again is a duplicate');
select is((select count(*)::int from public.sync_probe s where s.id = pg_temp.u('rec-s01'))
        * 10 + (select count(*)::int from public.held_records h where h.record_id = pg_temp.u('rec-s01')),
  10,
  'S06 still one row in sync_probe and none held');
-- (c) a deactivated author: held.
select is(pg_temp.submit('kd', pg_temp.u('rec-s07'), 'late note'), 'ok:held/author_not_active',
  'S07 a deactivated author''s note is held (author_not_active)');
select is((select count(*)::int from public.sync_probe s where s.id = pg_temp.u('rec-s07')),
  0,
  'S08 the held note is not in sync_probe');
select is((select h.status || '/' || h.reason_code || '/' || h.target_table
             from public.held_records h
            where h.record_id = pg_temp.u('rec-s07') and h.membership_id = pg_temp.mid('kd')
              and h.agency_id = pg_temp.u('agencyA') and h.client_id is null),
  'held/author_not_active/sync_probe',
  'S09 the held row names the author, the reason and the target table');
select is((select h.payload from public.held_records h where h.record_id = pg_temp.u('rec-s07')),
  jsonb_build_object('id', pg_temp.u('rec-s07'), 'agency_id', pg_temp.u('agencyA'),
                     'membership_id', pg_temp.mid('kd'), 'note', 'late note', 'corrects', null,
                     'device_created_at', '2026-12-01 10:00:00+00'::timestamptz),
  'S10 the payload is exactly the record as sent');
select is((select count(*)::int
             from public.audit_events e
             join public.held_records h on h.id = e.subject_id
            where h.record_id = pg_temp.u('rec-s07')
              and e.action = 'held_record.created' and e.source = 'app'
              and e.agency_id = pg_temp.u('agencyA')
              and e.actor_membership_id = pg_temp.mid('kd')
              and e.subject_type = 'held_record'
              and e.details = jsonb_build_object('reason_code', 'author_not_active',
                                                 'target_table', 'sync_probe',
                                                 'record_id', pg_temp.u('rec-s07'))),
  1,
  'S11 one held_record.created event, actor the author, exactly its catalogue keys');
-- (d) the same held note again: already held.
select is(pg_temp.submit('kd', pg_temp.u('rec-s07'), 'late note'), 'ok:already_held/author_not_active',
  'S12 the same held note sent again is already_held, with its reason');
select is((select count(*)::int from public.held_records h where h.record_id = pg_temp.u('rec-s07'))
        * 10 + (select count(*)::int from public.audit_events e
                 where e.action = 'held_record.created'
                   and e.details->>'record_id' = pg_temp.u('rec-s07')::text),
  11,
  'S13 still one held row and one event');
-- (e) tampering and other refusals.
select is(pg_temp.submit('k1', pg_temp.u('rec-s14'), 'attack', mem => pg_temp.mid('k2')),
  'error:You can only send records as yourself, in your own agency',
  'S14 a note claiming another member is refused');
select is(pg_temp.submit('k1', pg_temp.u('rec-s15'), 'attack', ag => pg_temp.u('agencyB')),
  'error:You can only send records as yourself, in your own agency',
  'S15 a note claiming another agency is refused');
select is(pg_temp.submit('k1', pg_temp.u('rec-s16'), 'attack',
                         ag => pg_temp.u('agencyB'), mem => pg_temp.mid('bk')),
  'error:You can only send records as yourself, in your own agency',
  'S16 a note claiming another agency''s member is refused');
select is((select count(*)::int from public.sync_probe s
            where s.id in (pg_temp.u('rec-s14'), pg_temp.u('rec-s15'), pg_temp.u('rec-s16')))
        + (select count(*)::int from public.held_records h
            where h.record_id in (pg_temp.u('rec-s14'), pg_temp.u('rec-s15'), pg_temp.u('rec-s16')))
        + (select count(*)::int from public.audit_events e
            where e.details->>'record_id' in (pg_temp.u('rec-s14')::text, pg_temp.u('rec-s15')::text,
                                              pg_temp.u('rec-s16')::text)),
  0,
  'S17 tampering stores nothing, holds nothing and records nothing');
select is(pg_temp.submit('ps', pg_temp.u('rec-s18'), 'operator note'),
  'error:You are not a member of an agency',
  'S18 platform staff (no membership) are refused');
select is(pg_temp.submit('k1', null, 'no id'),
  'error:A record id is required',
  'S19 a note with no id is refused');
select matches(pg_temp.q_as('anon', null, format(
    'select public.submit_probe_note(%L, %L, %L, %L, null, now())::text',
    pg_temp.u('rec-s20'), pg_temp.u('agencyA'), pg_temp.mid('k1'), 'anon')),
  '^error:permission denied',
  'S20 anon cannot call submit_probe_note');
-- (f) a contained agency.
select is(pg_temp.submit('ck', pg_temp.u('rec-s21'), 'contained note'), 'ok:held/agency_contained',
  'S21 a note from a contained agency is held (agency_contained)');
select is((select count(*)::int from public.sync_probe s where s.id = pg_temp.u('rec-s21')),
  0,
  'S22 the contained agency''s note is not in sync_probe');
-- Invalid records are held, never lost.
select is(pg_temp.submit('k1', pg_temp.u('rec-s23'), '   '), 'ok:held/invalid_record',
  'S23 a blank note is held (invalid_record)');
select is(pg_temp.submit('k1', pg_temp.u('rec-s24'), repeat('x', 201)), 'ok:held/invalid_record',
  'S24 a 201-character note is held (invalid_record)');
select is(pg_temp.submit('k1', pg_temp.u('rec-s25'), 'no time', dev => null), 'ok:held/invalid_record',
  'S25 a note with no device time is held (invalid_record)');
select is(pg_temp.submit('k1', pg_temp.u('rec-s26'), 'myself', corr => pg_temp.u('rec-s26')),
  'ok:held/invalid_record',
  'S26 a note that corrects itself is held (invalid_record)');
select is(pg_temp.submit('k1', pg_temp.u('rec-s27'), 'fix', corr => pg_temp.u('nowhere')),
  'ok:held/invalid_record',
  'S27 a correction to a missing note is held (invalid_record)');
select is(pg_temp.submit('k1', pg_temp.u('rec-s28'), 'fix', corr => pg_temp.u('row-bk')),
  'ok:held/invalid_record',
  'S28 a correction to another agency''s note is held (invalid_record)');
select is(pg_temp.submit('k1', pg_temp.u('row-k2'), 'same id'), 'ok:held/invalid_record',
  'S29 a note whose id another member already used is held (invalid_record)');
select is((select count(*)::int from public.held_records h
            where h.membership_id = pg_temp.mid('k1') and h.reason_code = 'invalid_record'
              and h.status = 'held')
        * 10 + (select count(*)::int from public.sync_probe s
                 where s.membership_id = pg_temp.mid('k1')
                   and s.id in (pg_temp.u('rec-s23'), pg_temp.u('rec-s24'), pg_temp.u('rec-s25'),
                                pg_temp.u('rec-s26'), pg_temp.u('rec-s27'), pg_temp.u('rec-s28'),
                                pg_temp.u('row-k2'))),
  70,
  'S30 the seven invalid notes are all held and none is in sync_probe');
select is(pg_temp.submit('k1', pg_temp.u('rec-s31'), 'a correction', corr => pg_temp.u('rec-s01')),
  'ok:stored/-',
  'S31 a valid correction is stored');
select is(pg_temp.submit('k1', pg_temp.u('rec-s32'), repeat('é', 2100)),
  'error:This record is too large to send',
  'S32 a record over 4096 bytes is refused');
select is((select count(*)::int from public.held_records h where h.record_id = pg_temp.u('rec-s32'))
        + (select count(*)::int from public.sync_probe s where s.id = pg_temp.u('rec-s32')),
  0,
  'S33 the oversized record is neither stored nor held');

-- ===== M01-M05: the per-author cap (100 held rows) =====
-- k3 gets 99 held rows and one dismissed row (operator path).
insert into public.held_records
  (agency_id, membership_id, target_table, record_id, payload, reason_code)
select pg_temp.u('agencyA'), pg_temp.mid('k3'), 'sync_probe', pg_temp.u('cap-' || g), '{}', 'invalid_record'
  from generate_series(1, 99) g;
insert into public.held_records
  (agency_id, membership_id, target_table, record_id, payload, reason_code,
   status, decided_by, decided_at, dismiss_reason)
values
  (pg_temp.u('agencyA'), pg_temp.mid('k3'), 'sync_probe', pg_temp.u('cap-dismissed'), '{}',
   'invalid_record', 'dismissed', pg_temp.mid('co2'), now(), 'other');

select is(pg_temp.submit('k3', pg_temp.u('cap-100'), '   '), 'ok:held/invalid_record',
  'M01 the 100th held record is accepted onto the shelf (the dismissed one does not count)');
select is(pg_temp.submit('k3', pg_temp.u('cap-101'), '   '),
  'error:Too many records are waiting for a decision; this one will be sent again later',
  'M02 the 101st held record is refused with a clear message');
select is((select count(*)::int from public.held_records h where h.record_id = pg_temp.u('cap-101')),
  0,
  'M03 the refused record is not held');
select is(pg_temp.submit('k3', pg_temp.u('cap-ok'), 'still writing'), 'ok:stored/-',
  'M04 an author at the cap can still store a valid note (care is never blocked)');
select is((select string_agg(h.status || '=' || n, ',' order by h.status)
             from (select h.status, count(*)::text as n from public.held_records h
                    where h.membership_id = pg_temp.mid('k3') group by h.status) h),
  'dismissed=1,held=100',
  'M05 k3 has exactly 100 held and 1 dismissed');

-- ===== V01-V20: who sees what =====
-- Directly from the table everybody reads only their own held records (since
-- migration 41). People above the author open them with read_held_record.
select is(pg_temp.submit('co', pg_temp.u('rec-v01'), ''), 'ok:held/invalid_record',
  'V01 (setup) a coordinator''s empty note is held');
select is(pg_temp.vis('co', 'rec-s07'), 'ok:0',
  'V02 the author''s coordinator cannot read the deactivated author''s held note directly');
select is(pg_temp.opens('co', 'rec-s07'), 'ok:' || pg_temp.u('rec-s07'),
  'V14 the author''s coordinator opens it with read_held_record');
select is(pg_temp.vis('m', 'rec-s07'), 'ok:0',
  'V03 the manager above cannot read the deactivated author''s held note directly');
select is(pg_temp.opens('m', 'rec-s07'), 'ok:' || pg_temp.u('rec-s07'),
  'V15 the manager above opens it with read_held_record');
select is(pg_temp.vis('a', 'rec-s07'), 'ok:0',
  'V04 the owner cannot read the deactivated author''s held note directly');
select is(pg_temp.opens('a', 'rec-s07'), 'ok:' || pg_temp.u('rec-s07'),
  'V16 the owner opens it with read_held_record');
select is(pg_temp.vis('co2', 'rec-s07'), 'ok:0',
  'V05 a peer coordinator in another branch does not');
select is(pg_temp.opens('co2', 'rec-s07'), 'error:You cannot see this record',
  'V17 nor can they open it with read_held_record');
select is(pg_temp.vis('k1', 'rec-s07'), 'ok:0',
  'V06 a peer carer does not');
select is(pg_temp.opens('k1', 'rec-s07'), 'error:Your role cannot see this',
  'V18 nor can they open it with read_held_record');
select is(pg_temp.q_as('authenticated', pg_temp.u('kd'), 'select count(*)::text from public.held_records'),
  'ok:0',
  'V07 the deactivated author sees nothing from the server');
select is(pg_temp.q_as('authenticated', pg_temp.u('b'), 'select count(*)::text from public.held_records'),
  'ok:0',
  'V08 another agency''s owner sees nothing');
select is(pg_temp.opens('b', 'rec-s07'), 'error:You cannot see this record',
  'V19 nor can they open it with read_held_record');
select is(pg_temp.q_as('authenticated', pg_temp.u('ps'), 'select count(*)::text from public.held_records'),
  'ok:0',
  'V09 platform staff see nothing through the API');
select matches(pg_temp.q_as('anon', null, 'select count(*)::text from public.held_records'),
  '^error:permission denied',
  'V10 anon cannot read held records');
select is(pg_temp.q_as('authenticated', pg_temp.u('k1'), format(
    'select count(*) filter (where membership_id <> %L)::text || ''/'' || count(*)::text '
    'from public.held_records', pg_temp.mid('k1'))),
  'ok:0/7',
  'V11 an active carer sees only their own held notes (7)');
select is(pg_temp.vis('co', 'rec-v01') || pg_temp.vis('k1', 'rec-v01') || pg_temp.vis('m', 'rec-v01'),
  'ok:1ok:0ok:0',
  'V12 a coordinator''s held note: only the coordinator reads it directly, their carer and the manager do not');
select is(pg_temp.opens('m', 'rec-v01') || ' / ' || pg_temp.opens('co', 'rec-v01') || ' / ' || pg_temp.opens('k1', 'rec-v01'),
  'ok:' || pg_temp.u('rec-v01') || ' / error:You cannot see this record / error:Your role cannot see this',
  'V20 with read_held_record the manager opens it; the author and their carer do not');
select is(pg_temp.q_as('authenticated', pg_temp.u('m'), format(
    'select count(*)::text from public.audit_events '
    'where action = ''held_record.created'' and actor_membership_id = %L', pg_temp.mid('kd'))),
  'ok:1',
  'V13 the manager sees the deactivated author''s held_record.created event');

select * from finish();
rollback;
