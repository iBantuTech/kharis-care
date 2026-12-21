-- Task 13: deciding held records (migration 21): accept_held_record,
-- dismiss_held_record, who may decide, the sync_probe writer fence (the one
-- extra case, and respecting the held shelf), and erase_client emptying a client's held rows.
-- Docs: backend/docs/held-records.md. Fake data only (@test.local). Everything rolls back.
--
-- Everything here runs in one transaction, so now() never moves. Where a test
-- needs an earlier time (A02, F03), the row is planted with one.
begin;
create extension if not exists pgtap with schema extensions;
select plan(75);

-- ===== Temporary helpers (they disappear when the test ends) =====
-- Fake, deterministic ids from a short name.
create function pg_temp.u(n text) returns uuid language sql immutable as $$
  select md5('kharis-decide-' || n)::uuid
$$;

-- Membership id of a fake user.
create function pg_temp.mid(n text) returns uuid language sql stable as $$
  select m.id from public.memberships m where m.user_id = pg_temp.u(n)
$$;

-- The held row's id, from the name of its record.
create function pg_temp.hid(rid text) returns uuid language sql stable as $$
  select h.id from public.held_records h where h.record_id = pg_temp.u(rid)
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

-- submit_probe_note as a signed-in user, as themselves. Returns
-- 'ok:<outcome>/<reason or ->' or 'error:<message>'.
create function pg_temp.submit(who text, rid text, note text, corr text default null)
returns text language sql as $$
  select pg_temp.q_as('authenticated', pg_temp.u(who), format(
    'select f.r->>''outcome'' || ''/'' || coalesce(f.r->>''reason_code'', ''-'') '
    'from public.submit_probe_note(%L, %L, %L, %L, %L, %L) as f(r)',
    pg_temp.u(rid),
    (select m.agency_id from public.memberships m where m.user_id = pg_temp.u(who)),
    pg_temp.mid(who), note, pg_temp.u(corr), '2026-12-01 10:00:00+00'))
$$;

-- The same, for fixtures: fails loudly unless the note was held.
create function pg_temp.must_hold(who text, rid text, note text, corr text default null)
returns void language plpgsql as $$
declare r text := pg_temp.submit(who, rid, note, corr);
begin
  if r not like 'ok:held/%' then
    raise exception 'fixture: % was not held: %', rid, r;
  end if;
end $$;

-- The two decisions, as a signed-in user (or another role).
create function pg_temp.acc(who text, held uuid, r text default 'authenticated')
returns text language sql as $$
  select pg_temp.exec_as(r, pg_temp.u(who),
    format('select public.accept_held_record(%L)', held))
$$;
create function pg_temp.dis(who text, held uuid, reason text default 'other',
                            note text default null, r text default 'authenticated')
returns text language sql as $$
  select pg_temp.exec_as(r, pg_temp.u(who),
    format('select public.dismiss_held_record(%L, %L, %L)', held, reason, note))
$$;
-- Tries both: '<accept result> | <dismiss result>'.
create function pg_temp.both(who text, held uuid, r text default 'authenticated')
returns text language sql as $$
  select pg_temp.acc(who, held, r) || ' | ' || pg_temp.dis(who, held, 'other', null, r)
$$;

-- The content of a note, as the phone sends it.
create function pg_temp.pay(rid text, who text, note text) returns jsonb
language sql stable as $$
  select jsonb_build_object(
    'id', pg_temp.u(rid), 'agency_id', pg_temp.u('agencyA'),
    'membership_id', pg_temp.mid(who), 'note', note, 'corrects', null,
    'device_created_at', '2026-12-01 10:00:00+00'::timestamptz)
$$;

-- The direct insert a signed-in user could try on sync_probe.
create function pg_temp.ins(rid text, who text) returns text language sql stable as $$
  select format(
    'insert into public.sync_probe (id, agency_id, membership_id, note, device_created_at) '
    'values (%L, %L, %L, %L, now())',
    pg_temp.u(rid), pg_temp.u('agencyA'), pg_temp.mid(who), 'direct')
$$;

-- How many events of one action a held record has.
create function pg_temp.events(rid text, act text) returns integer language sql stable as $$
  select count(*)::int from public.audit_events e
   where e.action = act and e.subject_type = 'held_record' and e.subject_id = pg_temp.hid(rid)
$$;

-- ===== Fake data =====
-- Agency A: owner a > managers m and m2;
--   m > coordinators co, co2 and cod (cod deactivated by m);
--   co > carers k1, k2 and kd (kd deactivated by co).
-- Agency B: owner b.
-- ps is platform staff (no membership).
-- Clients cl1 and cl2 (Agency A, discharged, responsible: co).
insert into auth.users (id, email)
select pg_temp.u(n), n || '@test.local'
  from unnest(array['a', 'm', 'm2', 'co', 'co2', 'cod', 'k1', 'k2', 'kd', 'b', 'ps']) n;

insert into public.agencies (id, name, country_code, time_zone) values
  (pg_temp.u('agencyA'), 'Agency A', 'GB', 'Europe/London'),
  (pg_temp.u('agencyB'), 'Agency B', 'GB', 'Europe/London');

insert into private.platform_staff (user_id) values (pg_temp.u('ps'));

do $$
declare r text;
begin
  perform private.create_owner(pg_temp.u('agencyA'), pg_temp.u('a'), 'A');
  perform pg_temp.add_as('a', 'm', 'registered_manager', 'M');
  perform pg_temp.add_as('a', 'm2', 'registered_manager', 'M2');
  perform pg_temp.add_as('m', 'co', 'coordinator', 'CO');
  perform pg_temp.add_as('m', 'co2', 'coordinator', 'CO2');
  perform pg_temp.add_as('m', 'cod', 'coordinator', 'COD');
  perform pg_temp.add_as('co', 'k1', 'carer', 'K1');
  perform pg_temp.add_as('co', 'k2', 'carer', 'K2');
  perform pg_temp.add_as('co', 'kd', 'carer', 'KD');
  perform private.create_owner(pg_temp.u('agencyB'), pg_temp.u('b'), 'B');

  r := pg_temp.exec_as('authenticated', pg_temp.u('co'),
         format('select public.deactivate_member(%L)', pg_temp.mid('kd')));
  if r not like 'ok:%' then raise exception 'fixture: deactivate kd failed: %', r; end if;
  r := pg_temp.exec_as('authenticated', pg_temp.u('m'),
         format('select public.deactivate_member(%L)', pg_temp.mid('cod')));
  if r not like 'ok:%' then raise exception 'fixture: deactivate cod failed: %', r; end if;
end $$;

insert into public.clients
  (id, agency_id, display_name, date_of_birth, address_line1, town, postcode,
   status, responsible_member_id)
values
  (pg_temp.u('cl1'), pg_temp.u('agencyA'), 'Decide Testclient One', '1950-05-05',
   '1 Test Lane', 'Testville', 'ZZ9 9ZZ', 'discharged', pg_temp.mid('co')),
  (pg_temp.u('cl2'), pg_temp.u('agencyA'), 'Decide Testclient Two', '1951-05-05',
   '2 Test Lane', 'Testville', 'ZZ9 9ZZ', 'discharged', pg_temp.mid('co'));

-- k2's own note, so its id is taken.
insert into public.sync_probe (id, agency_id, membership_id, note, device_created_at)
values (pg_temp.u('row-k2'), pg_temp.u('agencyA'), pg_temp.mid('k2'), 'fixture k2', now());

-- Held through the real upload door.
do $$
begin
  perform pg_temp.must_hold('kd', 'n1', 'late note one');
  perform pg_temp.must_hold('kd', 'n2', 'late note two');
  perform pg_temp.must_hold('kd', 'n3', 'late fix of two', 'n2');
  perform pg_temp.must_hold('kd', 'd2', 'late note to dismiss');
  perform pg_temp.must_hold('kd', 'w', 'late note for authority');
  perform pg_temp.must_hold('kd', 'r-held', 'late note, not decided');
  perform pg_temp.must_hold('kd', 'r-dis', 'late note, dismissed');
  perform pg_temp.must_hold('k1', 'bad', '   ');
  perform pg_temp.must_hold('k1', 'row-k2', 'an id already used');
  perform pg_temp.must_hold('co', 'w-co', '');
  perform pg_temp.must_hold('m', 'w-m', '');
  perform pg_temp.must_hold('a', 'w-a', '');
end $$;

-- Planted on the operator path: 'old' reached the server on 10 December;
-- e1 and e2 are about client cl1, e3 about client cl2.
insert into public.held_records
  (agency_id, membership_id, target_table, record_id, payload, reason_code, received_at, client_id)
values
  (pg_temp.u('agencyA'), pg_temp.mid('kd'), 'sync_probe', pg_temp.u('old'),
   pg_temp.pay('old', 'kd', 'old note'), 'author_not_active', '2026-12-10 08:00:00+00', null),
  (pg_temp.u('agencyA'), pg_temp.mid('k1'), 'sync_probe', pg_temp.u('e1'),
   pg_temp.pay('e1', 'k1', 'about client one'), 'access_changed', now(), pg_temp.u('cl1')),
  (pg_temp.u('agencyA'), pg_temp.mid('k1'), 'sync_probe', pg_temp.u('e2'),
   pg_temp.pay('e2', 'k1', 'also about client one'), 'access_changed', now(), pg_temp.u('cl1')),
  (pg_temp.u('agencyA'), pg_temp.mid('k1'), 'sync_probe', pg_temp.u('e3'),
   pg_temp.pay('e3', 'k1', 'about client two'), 'access_changed', now(), pg_temp.u('cl2'));

-- Accepted rows planted for the fence checks (F02-F05), their notes not filed.
insert into public.held_records
  (agency_id, membership_id, target_table, record_id, payload, reason_code,
   status, decided_by, decided_at)
values
  (pg_temp.u('agencyA'), pg_temp.mid('kd'), 'sync_probe', pg_temp.u('f-other'),
   pg_temp.pay('f-other', 'kd', 'x'), 'author_not_active', 'accepted', pg_temp.mid('co'), now()),
  (pg_temp.u('agencyA'), pg_temp.mid('kd'), 'sync_probe', pg_temp.u('f-earlier'),
   pg_temp.pay('f-earlier', 'kd', 'x'), 'author_not_active', 'accepted', pg_temp.mid('m'),
   now() - interval '1 hour'),
  (pg_temp.u('agencyA'), pg_temp.mid('kd'), 'sync_probe', pg_temp.u('f-now'),
   pg_temp.pay('f-now', 'kd', 'x'), 'author_not_active', 'accepted', pg_temp.mid('m'), now());

-- Run every pending deferred check once now, so the tests below start clean.
set constraints all immediate;
set constraints all deferred;

-- ===== G01-G04: grants =====
select ok(has_function_privilege('authenticated', 'public.accept_held_record(uuid)', 'execute')
      and not has_function_privilege('anon', 'public.accept_held_record(uuid)', 'execute'),
  'G01 accept_held_record: signed-in users may call it, anon may not');
select ok(has_function_privilege('authenticated', 'public.dismiss_held_record(uuid,text,text)', 'execute')
      and not has_function_privilege('anon', 'public.dismiss_held_record(uuid,text,text)', 'execute'),
  'G02 dismiss_held_record: signed-in users may call it, anon may not');
select is((select count(*)::int from pg_proc p
            where p.oid in ('public.accept_held_record(uuid)'::regprocedure,
                            'public.dismiss_held_record(uuid,text,text)'::regprocedure)
              and p.prosecdef and 'search_path=""' = any(p.proconfig)),
  2,
  'G03 both are security definer with an empty search_path');
select ok(has_function_privilege('service_role', 'private.erase_client(uuid,text)', 'execute')
      and not has_function_privilege('authenticated', 'private.erase_client(uuid,text)', 'execute')
      and not has_function_privilege('anon', 'private.erase_client(uuid,text)', 'execute'),
  'G04 erase_client is still for the service role only');

-- ===== A01-A14: accept =====
select is(pg_temp.acc('co', pg_temp.hid('old')), 'ok:1',
  'A01 the author''s coordinator accepts a held note');
select is((select count(*)::int from public.sync_probe s
            where s.id = pg_temp.u('old') and s.agency_id = pg_temp.u('agencyA')
              and s.membership_id = pg_temp.mid('kd') and s.note = 'old note'
              and s.corrects is null
              and s.device_created_at = '2026-12-01 10:00:00+00'
              and s.created_at = '2026-12-10 08:00:00+00'),
  1,
  'A02 it is filed as the original author, with the original id, text and times');
select is((select count(*)::int from public.held_records h
            where h.record_id = pg_temp.u('old') and h.status = 'accepted'
              and h.decided_by = pg_temp.mid('co') and h.decided_at = now()
              and h.dismiss_reason is null and h.dismiss_note is null
              and h.reason_code = 'author_not_active' and h.payload is not null),
  1,
  'A03 the held row stays, accepted, with who and when');
select is((select jsonb_agg(jsonb_build_object('source', e.source, 'actor', e.actor_membership_id,
                                               'agency', e.agency_id, 'details', e.details))
             from public.audit_events e
            where e.action = 'held_record.accepted' and e.subject_type = 'held_record'
              and e.subject_id = pg_temp.hid('old')),
  jsonb_build_array(jsonb_build_object(
    'source', 'app', 'actor', pg_temp.mid('co'), 'agency', pg_temp.u('agencyA'),
    'details', jsonb_build_object('reason_code', 'author_not_active',
                                  'record_id', pg_temp.u('old')))),
  'A04 one held_record.accepted event, actor the decider, exactly its catalogue keys');
select is(pg_temp.submit('kd', 'old', 'old note'), 'ok:duplicate/-',
  'A05 the phone sending an accepted note again gets duplicate');
select is(pg_temp.acc('m', pg_temp.hid('n1')), 'ok:1',
  'A06 a manager further up accepts a note held by the upload door');
select is((select s.note from public.sync_probe s
            where s.id = pg_temp.u('n1') and s.membership_id = pg_temp.mid('kd')),
  'late note one',
  'A07 that note is in sync_probe as its author''s');
select is(pg_temp.acc('co', pg_temp.hid('n3')), 'error:Accept the note it corrects first',
  'A08 a correction waits until the note it corrects is filed');
select is(pg_temp.acc('co', pg_temp.hid('n2')), 'ok:1',
  'A09 the corrected note is accepted');
select is(pg_temp.acc('co', pg_temp.hid('n3')), 'ok:1',
  'A10 then the correction is accepted');
select is((select s.corrects from public.sync_probe s where s.id = pg_temp.u('n3')),
  pg_temp.u('n2'),
  'A11 the correction still points at the note it corrects');
select is(pg_temp.acc('co', pg_temp.hid('bad')),
  'error:This record cannot be accepted as it is; dismiss it',
  'A12 an invalid (blank) note cannot be accepted');
select is(pg_temp.acc('co', pg_temp.hid('row-k2')),
  'error:This record cannot be accepted as it is; dismiss it',
  'A13 a note whose id is already used cannot be accepted');
select is((select count(*)::int from public.held_records h
            where h.record_id in (pg_temp.u('bad'), pg_temp.u('row-k2')) and h.status = 'held')
        * 10 + pg_temp.events('bad', 'held_record.accepted')
             + pg_temp.events('row-k2', 'held_record.accepted')
             + (select count(*)::int from public.sync_probe s where s.id = pg_temp.u('bad')),
  20,
  'A14 both are still held, with no event and nothing filed');

-- ===== D01-D12: dismiss =====
-- A probe note is linked to no client, so since migration 36 it is dismissed
-- without a note of the decision (D12 proves the refusal).
select is(pg_temp.dis('co', pg_temp.hid('bad'), 'cannot_use_as_sent'), 'ok:1',
  'D01 the author''s coordinator dismisses an invalid note');
select is((select count(*)::int from public.held_records h
            where h.record_id = pg_temp.u('bad') and h.status = 'dismissed'
              and h.decided_by = pg_temp.mid('co') and h.decided_at = now()
              and h.dismiss_reason = 'cannot_use_as_sent'
              and h.dismiss_note is null
              and h.payload->>'note' = '   '),
  1,
  'D02 the held row and its content stay, with who, when and why, and no note');
select is((select count(*)::int from public.sync_probe s where s.id = pg_temp.u('bad')),
  0,
  'D03 a dismissed note is not filed');
select is((select jsonb_agg(jsonb_build_object('source', e.source, 'actor', e.actor_membership_id,
                                               'agency', e.agency_id, 'details', e.details))
             from public.audit_events e
            where e.action = 'held_record.dismissed' and e.subject_type = 'held_record'
              and e.subject_id = pg_temp.hid('bad')),
  jsonb_build_array(jsonb_build_object(
    'source', 'app', 'actor', pg_temp.mid('co'), 'agency', pg_temp.u('agencyA'),
    'details', jsonb_build_object('reason_code', 'invalid_record',
                                  'dismiss_reason', 'cannot_use_as_sent'))),
  'D04 one held_record.dismissed event, exactly its catalogue keys (no note)');
select is(pg_temp.submit('k1', 'bad', '   '), 'ok:already_held/invalid_record',
  'D05 the phone sending a dismissed note again gets already_held');
select is(pg_temp.dis('co', pg_temp.hid('d2'), 'bored'), 'error:Unknown dismiss reason',
  'D06 an unknown reason is refused');
select is(pg_temp.dis('co', pg_temp.hid('d2'), null), 'error:Unknown dismiss reason',
  'D07 a missing reason is refused');
select is(pg_temp.dis('co', pg_temp.hid('d2'), 'other', repeat('n', 501)),
  'error:A note must be at most 500 characters',
  'D08 a 501-character note is refused');
select is(pg_temp.dis('co', pg_temp.hid('d2'), 'other', 'Words about someone')
          || ' ' || (select h.status from public.held_records h where h.id = pg_temp.hid('d2')),
  'error:This record is not linked to a client; dismiss it without a note held',
  'D12 a note is refused for a record linked to no client, and it stays held (migration 36)');
select is(pg_temp.dis('co', pg_temp.hid('d2'), 'other', '   '), 'ok:1',
  'D09 a blank note is allowed');
select is((select count(*)::int from public.held_records h
            where h.record_id = pg_temp.u('d2') and h.status = 'dismissed'
              and h.dismiss_reason = 'other' and h.dismiss_note is null),
  1,
  'D10 a blank note is saved as no note');
select is((select count(*)::int from public.audit_events e
            where e.action like 'held_record.%'
              and (e.details::text like '%mistake%' or e.details::text like '%late note%'
                   or e.details ? 'note' or e.details ? 'dismiss_note')),
  0,
  'D11 no held_record event holds any text of a note');

-- ===== K01-K05: a record is decided once =====
select is(pg_temp.acc('co', pg_temp.hid('n1')), 'error:This record was already decided',
  'K01 an accepted record cannot be accepted again');
select is(pg_temp.dis('co', pg_temp.hid('n1')), 'error:This record was already decided',
  'K02 an accepted record cannot be dismissed');
select is(pg_temp.acc('co', pg_temp.hid('bad')), 'error:This record was already decided',
  'K03 a dismissed record cannot be accepted');
select is(pg_temp.dis('co', pg_temp.hid('bad')), 'error:This record was already decided',
  'K04 a dismissed record cannot be dismissed again');
select is(array[pg_temp.events('n1', 'held_record.accepted'), pg_temp.events('n1', 'held_record.dismissed'),
                pg_temp.events('bad', 'held_record.accepted'), pg_temp.events('bad', 'held_record.dismissed')],
  array[1, 0, 0, 1],
  'K05 each still has its one decision event');

-- ===== W01-W17: who can decide (each tries accept, then dismiss) =====
select is(pg_temp.both('k1', pg_temp.hid('w')),
  'error:You cannot decide this record | error:You cannot decide this record',
  'W01 a peer carer cannot decide');
select is(pg_temp.both('co', pg_temp.hid('w-co')),
  'error:You cannot decide this record | error:You cannot decide this record',
  'W02 a coordinator cannot decide their own record');
select is(pg_temp.both('k1', pg_temp.hid('w-co')),
  'error:You cannot decide this record | error:You cannot decide this record',
  'W03 a carer cannot decide their coordinator''s record');
select is(pg_temp.both('co', pg_temp.hid('w-m')),
  'error:You cannot decide this record | error:You cannot decide this record',
  'W04 a coordinator cannot decide their manager''s record');
select is(pg_temp.both('co2', pg_temp.hid('w')),
  'error:You cannot decide this record | error:You cannot decide this record',
  'W05 a peer coordinator cannot decide for another''s carer');
select is(pg_temp.both('m2', pg_temp.hid('w')),
  'error:You cannot decide this record | error:You cannot decide this record',
  'W06 a manager of another branch cannot decide');
select is(pg_temp.both('b', pg_temp.hid('w')),
  'error:You cannot decide this record | error:You cannot decide this record',
  'W07 another agency''s owner cannot decide');
select is(pg_temp.both('cod', pg_temp.hid('w')),
  'error:Your access changed while this request was running | '
  'error:Your access changed while this request was running',
  'W08 a deactivated coordinator cannot decide');
select is(pg_temp.both('kd', pg_temp.hid('w')),
  'error:Your access changed while this request was running | '
  'error:Your access changed while this request was running',
  'W09 the deactivated author cannot decide their own record');
select is(pg_temp.both('ps', pg_temp.hid('w')),
  'error:You are not a member of an agency | error:You are not a member of an agency',
  'W10 platform staff cannot decide');
select matches(pg_temp.both(null, pg_temp.hid('w'), 'anon'),
  '^error:permission denied.* \| error:permission denied',
  'W11 anon cannot decide');
select is(pg_temp.both('a', pg_temp.u('no such record')),
  'error:You cannot decide this record | error:You cannot decide this record',
  'W12 an unknown record gets the same error');
select throws_ok(format('select public.accept_held_record(%L)', pg_temp.hid('w')),
  'You must be signed in to decide a held record',
  'W13 with nobody signed in (the SQL editor) there is no decision');
select is(pg_temp.both('a', pg_temp.hid('w-a')),
  'error:You cannot decide this record | error:You cannot decide this record',
  'W14 the owner cannot decide their own record (nobody is above them)');
select is((select count(*)::int from public.held_records h
            where h.record_id in (pg_temp.u('w'), pg_temp.u('w-co'), pg_temp.u('w-m'), pg_temp.u('w-a'))
              and h.status = 'held')
        * 10 + (select count(*)::int from public.audit_events e
                 where e.action in ('held_record.accepted', 'held_record.dismissed')
                   and e.subject_id in (pg_temp.hid('w'), pg_temp.hid('w-co'),
                                        pg_temp.hid('w-m'), pg_temp.hid('w-a'))),
  40,
  'W15 after every refusal the four records are still held, with no decision event');
select is(pg_temp.acc('a', pg_temp.hid('w')), 'ok:1',
  'W16 the owner can decide for anyone below them');
select is(pg_temp.dis('m', pg_temp.hid('w-co')), 'ok:1',
  'W17 a manager can decide their coordinator''s record');

-- ===== F01-F13: the writer fence: the one extra case, and the held shelf =====
select is(pg_temp.exec_as('authenticated', pg_temp.u('m'), pg_temp.ins('f-none', 'kd')),
  'error:You can only add notes as yourself, in your own agency',
  'F01 a manager cannot insert a note for a carer directly');
select is(pg_temp.exec_as('authenticated', pg_temp.u('m'), pg_temp.ins('f-other', 'kd')),
  'error:You can only add notes as yourself, in your own agency',
  'F02 nor when someone else accepted the held record');
select is(pg_temp.exec_as('authenticated', pg_temp.u('m'), pg_temp.ins('f-earlier', 'kd')),
  'error:You can only add notes as yourself, in your own agency',
  'F03 nor when they accepted it in an earlier transaction');
select is(pg_temp.exec_as('authenticated', pg_temp.u('m'), pg_temp.ins('f-now', 'k1')),
  'error:You can only add notes as yourself, in your own agency',
  'F04 nor as a different author than the held record''s');
select matches(pg_temp.exec_as('authenticated', pg_temp.u('m'), pg_temp.ins('f-now', 'kd')),
  '^error:new row violates row-level security policy',
  'F05 and where the fence would allow it, the insert policy still refuses');
select ok((select p.prosecdef and 'search_path=""' = any(p.proconfig)
             from pg_proc p where p.oid = 'private.sync_probe_fence_writer()'::regprocedure)
      and not has_function_privilege('authenticated', 'private.sync_probe_fence_writer()', 'execute')
      and not has_function_privilege('anon', 'private.sync_probe_fence_writer()', 'execute'),
  'F06 the fence is still security definer and cannot be called from the API');

-- The direct insert respects the shelf (added after review). One of kd's two
-- late notes is dismissed, then kd is active again.
do $$
declare r text;
begin
  r := pg_temp.dis('co', pg_temp.hid('r-dis'), 'not_care_record');
  if r not like 'ok:%' then raise exception 'fixture: dismiss r-dis failed: %', r; end if;
  r := pg_temp.exec_as('authenticated', pg_temp.u('co'),
         format('select public.reactivate_member(%L)', pg_temp.mid('kd')));
  if r not like 'ok:%' then raise exception 'fixture: reactivate kd failed: %', r; end if;
end $$;
set constraints all immediate;
set constraints all deferred;

select is(pg_temp.exec_as('authenticated', pg_temp.u('kd'), pg_temp.ins('r-held', 'kd')),
  'error:This record is on the held shelf; it cannot be filed directly',
  'F07 a reactivated author cannot file a held note directly');
select is(pg_temp.exec_as('authenticated', pg_temp.u('kd'), pg_temp.ins('r-dis', 'kd')),
  'error:This record is on the held shelf; it cannot be filed directly',
  'F08 nor a dismissed one');
select is((select count(*)::int from public.sync_probe s
            where s.id in (pg_temp.u('r-held'), pg_temp.u('r-dis'))),
  0,
  'F09 neither note reached sync_probe');
select is(pg_temp.acc('co', pg_temp.hid('r-held')), 'ok:1',
  'F10 the held note can still be accepted');
select matches(pg_temp.exec_as('authenticated', pg_temp.u('kd'), pg_temp.ins('r-held', 'kd')),
  '^error:duplicate key value violates unique constraint "sync_probe_pkey"',
  'F11 sending the accepted note directly gives the normal duplicate error');
select is(pg_temp.exec_as('authenticated', pg_temp.u('kd'), pg_temp.ins('r-new', 'kd')), 'ok:1',
  'F12 a new note still goes in directly');
-- k2 has sent nothing in this test, so the lock can only come from this insert.
select is(
  (select pg_temp.exec_as('authenticated', pg_temp.u('k2'), pg_temp.ins('k2-direct', 'k2')))
  || ' ' ||
  (select count(*)::text from pg_locks l
    where l.locktype = 'advisory' and l.pid = pg_backend_pid() and l.objsubid = 1
      and ((l.classid::bigint << 32) | l.objid::bigint)
          = hashtextextended('held_records:' || pg_temp.mid('k2')::text, 0)),
  'ok:1 1',
  'F13 a direct insert takes the author lock, like submit_probe_note');

-- ===== E01-E10: erasure =====
-- e2 is dismissed with a note before its client is erased.
do $$
declare r text := pg_temp.dis('co', pg_temp.hid('e2'), 'entered_elsewhere', 'Words about the client');
begin
  if r not like 'ok:%' then raise exception 'fixture: dismiss e2 failed: %', r; end if;
end $$;

select is(pg_temp.exec_as('service_role', null,
    format('select private.erase_client(%L, %L)', pg_temp.u('cl1'), 'ERASE-2027-001')),
  'ok:1',
  'E01 an operator erases a discharged client who has held records');
select is((select count(*)::int from public.clients c where c.id = pg_temp.u('cl1')),
  0,
  'E02 the client is gone');
select is((select count(*)::int from public.held_records h
            where h.record_id = pg_temp.u('e1') and h.membership_id = pg_temp.mid('k1')
              and h.reason_code = 'access_changed' and h.status = 'held'
              and h.payload is null and h.client_id is null),
  1,
  'E03 an undecided held row stays, without its content and client');
select is((select count(*)::int from public.held_records h
            where h.record_id = pg_temp.u('e2') and h.status = 'dismissed'
              and h.decided_by = pg_temp.mid('co') and h.decided_at = now()
              and h.dismiss_reason = 'entered_elsewhere'
              and h.payload is null and h.client_id is null and h.dismiss_note is null),
  1,
  'E04 a dismissed row keeps its decision, without its content, client and note');
select is(pg_temp.events('e2', 'held_record.dismissed'), 1,
  'E05 its audit event stays');
select is((select count(*)::int from public.held_records h
            where h.record_id = pg_temp.u('e3') and h.client_id = pg_temp.u('cl2')
              and h.payload->>'note' = 'about client two'),
  1,
  'E06 another client''s held row is untouched');
select is(pg_temp.acc('co', pg_temp.hid('e1')),
  'error:This record''s content was erased; it can only be dismissed',
  'E07 an erased record cannot be accepted');
select is(pg_temp.dis('co', pg_temp.hid('e1'), 'other', 'New words about the client'),
  'error:This record''s content was erased; dismiss it without a note',
  'E08 an erased record cannot be dismissed with a note');
select is(pg_temp.dis('co', pg_temp.hid('e1'), 'other'), 'ok:1',
  'E09 an erased record can be dismissed without a note');
select is((select count(*)::int from public.held_records h
            where h.record_id = pg_temp.u('e1') and h.status = 'dismissed'
              and h.payload is null and h.client_id is null and h.dismiss_note is null),
  1,
  'E10 it is dismissed and still holds no content');

select * from finish();
rollback;
