-- Task 16 (review): carer_client_details (migration 25), the narrow copy of
-- the client columns a carer's phone may receive. Protection, the copy
-- following its client on every path, the guard, no API read, erasure, keys.
-- Rules: backend/docs/visits.md. Fake data only. Everything rolls back.
begin;
create extension if not exists pgtap with schema extensions;
select plan(24);

-- ===== Temporary helpers (they disappear when the test ends) =====
-- Fake, deterministic ids from a short name.
create function pg_temp.u(n text) returns uuid language sql immutable as $$
  select md5('kharis-ccd-' || n)::uuid
$$;

-- Membership id of a fake user.
create function pg_temp.mid(n text) returns uuid language sql stable as $$
  select m.id from public.memberships m where m.user_id = pg_temp.u(n)
$$;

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

-- Run a query as a signed-in user and keep it; returns its first value.
-- Fails loudly (for fixtures and setup steps).
create function pg_temp.do_as(actor text, q text) returns text
language plpgsql as $$
declare v text;
begin
  perform set_config('request.jwt.claims',
    json_build_object('sub', pg_temp.u(actor), 'role', 'authenticated')::text, true);
  set local role authenticated;
  execute q into v;
  reset role;
  perform set_config('request.jwt.claims', '', true);
  return v;
end $$;

-- Run statements as postgres, then undo everything. Returns 'ok' or 'error:<message>'.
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

-- add_client as a signed-in user, responsible coordinator k; returns the id.
create function pg_temp.addc(actor text, name text, resp uuid) returns uuid
language sql as $$
  select pg_temp.do_as(actor, format(
    'select public.add_client(%L, null, %L, %L, null, %L, %L, null, null, %L)::text',
    name, '1950-05-05', '1 Test Lane', 'Testville', 'ZZ9 9ZZ', resp))::uuid
$$;

-- Named client ids.
create temp table ids (name text primary key, id uuid not null);
create function pg_temp.cid(n text) returns uuid language sql stable as $$
  select i.id from ids i where i.name = n
$$;

-- The copy holds exactly the client's 11 values.
create function pg_temp.same(cl uuid) returns boolean language sql stable as $$
  select exists (
    select 1 from public.clients c
      join public.carer_client_details d on d.client_id = c.id
     where c.id = cl
       and (c.agency_id, c.display_name, c.preferred_name, c.date_of_birth, c.address_line1,
            c.address_line2, c.town, c.postcode, c.latitude, c.longitude)
           is not distinct from
           (d.agency_id, d.display_name, d.preferred_name, d.date_of_birth, d.address_line1,
            d.address_line2, d.town, d.postcode, d.latitude, d.longitude))
$$;

-- The physical row version of a copy: it changes whenever the row is written.
create function pg_temp.ver(cl uuid) returns text language sql stable as $$
  select d.ctid::text from public.carer_client_details d where d.client_id = cl
$$;

-- ===== Fake data =====
-- Agency A: owner a > coordinators k and k2; k > carer c.
--   Clients cl1 and cl2 (responsible k), added through add_client.
-- Agency B: owner bo. Client clB (responsible bo).
insert into auth.users (id, email)
select pg_temp.u(n), 'ccd.' || n || '@test.local'
  from unnest(array['a', 'k', 'k2', 'c', 'bo']) n;

insert into public.agencies (id, name, country_code, time_zone) values
  (pg_temp.u('agencyA'), 'Agency A', 'GB', 'Europe/London'),
  (pg_temp.u('agencyB'), 'Agency B', 'GB', 'Europe/London');

do $$
begin
  perform private.create_owner(pg_temp.u('agencyA'), pg_temp.u('a'), 'Owner A');
  perform pg_temp.do_as('a', format('select public.add_member(%L, %L, %L)::text',
    pg_temp.u('k'), 'coordinator', 'Coord A'));
  perform pg_temp.do_as('a', format('select public.add_member(%L, %L, %L)::text',
    pg_temp.u('k2'), 'coordinator', 'Coord A Two'));
  perform pg_temp.do_as('k', format('select public.add_member(%L, %L, %L)::text',
    pg_temp.u('c'), 'carer', 'Carer A'));
  perform private.create_owner(pg_temp.u('agencyB'), pg_temp.u('bo'), 'Owner B');
  insert into ids values
    ('cl1', pg_temp.addc('k', 'Copy Testclient One', pg_temp.mid('k'))),
    ('cl2', pg_temp.addc('k', 'Copy Testclient Two', pg_temp.mid('k'))),
    ('clB', pg_temp.addc('bo', 'Copy Testclient B', pg_temp.mid('bo')));
end $$;

-- Run every pending deferred check once now, so the tests below start clean.
set constraints all immediate;
set constraints all deferred;

-- ===== P01-P06: protection =====
select ok((select c.relrowsecurity from pg_class c where c.oid = 'public.carer_client_details'::regclass),
  'P01 row-level security is on for carer_client_details');
select ok(not has_table_privilege('authenticated', 'public.carer_client_details',
                                  'select,insert,update,delete,truncate,references,trigger')
          and not has_any_column_privilege('authenticated', 'public.carer_client_details',
                                           'select,insert,update,references'),
  'P02 signed-in users hold no privilege on carer_client_details');
select ok(not has_table_privilege('anon', 'public.carer_client_details',
                                  'select,insert,update,delete,truncate,references,trigger')
          and not has_any_column_privilege('anon', 'public.carer_client_details',
                                           'select,insert,update,references'),
  'P03 anon holds no privilege on carer_client_details');
select ok(has_table_privilege('service_role', 'public.carer_client_details', 'select'),
  'P04 the service role may read carer_client_details');
select ok(not has_table_privilege('service_role', 'public.carer_client_details', 'insert,update,delete,truncate')
          and not has_any_column_privilege('service_role', 'public.carer_client_details', 'insert,update'),
  'P05 the service role may not insert, update, delete or truncate carer_client_details');
select is(
  (select string_agg(a.attname::text, ', ' order by a.attnum)
     from pg_attribute a
    where a.attrelid = 'public.carer_client_details'::regclass and a.attnum > 0 and not a.attisdropped),
  'client_id, agency_id, display_name, preferred_name, date_of_birth, address_line1, '
  'address_line2, town, postcode, latitude, longitude',
  'P06 the table holds exactly the 11 approved columns');

-- ===== C01-C06: the copy follows its client =====
select ok(pg_temp.same(pg_temp.cid('cl1')),
  'C01 add_client creates the copy with the client''s 11 values');

do $$
begin
  perform pg_temp.do_as('k', format(
    'select 1 from public.update_client_details(%L, %L, null, %L, %L, null, %L, %L, %L, %L)',
    pg_temp.cid('cl1'), 'Copy Testclient Renamed', '1950-05-05', '1 Test Lane',
    'Testville', 'ZZ9 9ZZ', 51.5, -0.1));
end $$;

select ok(pg_temp.same(pg_temp.cid('cl1'))
          and (select d.display_name = 'Copy Testclient Renamed' and d.latitude = 51.5
                 from public.carer_client_details d where d.client_id = pg_temp.cid('cl1')),
  'C02 update_client_details updates the copy');

create temp table ver_before as select pg_temp.ver(pg_temp.cid('cl2')) as v;

do $$
begin
  perform pg_temp.do_as('k', format('select 1 from public.set_client_status(%L, %L)',
    pg_temp.cid('cl2'), 'on_hold'));
end $$;

select is(pg_temp.ver(pg_temp.cid('cl2')), (select v from ver_before),
  'C03 set_client_status does not touch the copy');

do $$
begin
  perform pg_temp.do_as('a', format('select 1 from public.change_client_responsible(%L, %L)',
    pg_temp.cid('cl2'), pg_temp.mid('k2')));
end $$;

select is(pg_temp.ver(pg_temp.cid('cl2')), (select v from ver_before),
  'C04 change_client_responsible does not touch the copy');

update public.clients set town = 'Othertown' where id = pg_temp.cid('cl2');

select ok(pg_temp.same(pg_temp.cid('cl2'))
          and (select d.town = 'Othertown' from public.carer_client_details d
                where d.client_id = pg_temp.cid('cl2')),
  'C05 a direct update of clients on the operator path also updates the copy');
select ok((select count(*) from public.carer_client_details) = (select count(*) from public.clients)
          and not exists (select 1 from public.clients c
                           where not pg_temp.same(c.id)),
  'C06 every client has exactly one copy, equal to it');

-- ===== G01-G03: the guard (as postgres, so it holds on every path) =====
select is(pg_temp.try(format(
    'insert into public.carer_client_details (client_id, agency_id, display_name, date_of_birth, '
    'address_line1, town, postcode) values (%L, %L, %L, %L, %L, %L, %L)',
    pg_temp.u('planted'), pg_temp.u('agencyA'), 'Planted', '1950-01-01', '1 Lane', 'Town', 'ZZ1 1ZZ')),
  'error:Carer client details are written only by the copy from clients',
  'G01 a direct insert is refused on every path');
select is(pg_temp.try(format(
    'update public.carer_client_details set display_name = %L where client_id = %L',
    'Changed', pg_temp.cid('cl2'))),
  'error:Carer client details are written only by the copy from clients',
  'G02 a direct update is refused on every path');
select is(pg_temp.try(format(
    'delete from public.carer_client_details where client_id = %L', pg_temp.cid('cl2'))),
  'ok',
  'G03 a delete is not blocked by the guard (erase_client removes the copy)');

-- ===== R01-R04: no API read =====
select is(pg_temp.q_as('authenticated', pg_temp.u('k'), 'select count(*)::text from public.carer_client_details'),
  'error:permission denied for table carer_client_details',
  'R01 a coordinator cannot read carer_client_details through the API');
select is(pg_temp.q_as('authenticated', pg_temp.u('c'), 'select count(*)::text from public.carer_client_details'),
  'error:permission denied for table carer_client_details',
  'R02 a carer cannot read carer_client_details through the API');
select is(pg_temp.q_as('authenticated', pg_temp.u('a'), 'select count(*)::text from public.carer_client_details'),
  'error:permission denied for table carer_client_details',
  'R03 the owner cannot read carer_client_details through the API');
select is(pg_temp.q_as('anon', null, 'select count(*)::text from public.carer_client_details'),
  'error:permission denied for table carer_client_details',
  'R04 anon cannot read carer_client_details');

-- ===== E01-E03: erasure removes the copy =====
do $$
begin
  perform pg_temp.do_as('k', format('select 1 from public.set_client_status(%L, %L)',
    pg_temp.cid('cl1'), 'discharged'));
end $$;

select lives_ok(
  format('select private.erase_client(%L, %L)', pg_temp.cid('cl1'), 'ERASE-TEST-025'),
  'E01 erase_client erases a discharged client who has a copy');
select is((select count(*)::int from public.carer_client_details d where d.client_id = pg_temp.cid('cl1')),
  0,
  'E02 the erased client''s copy is gone');
select ok(pg_temp.same(pg_temp.cid('cl2')) and pg_temp.same(pg_temp.cid('clB')),
  'E03 other clients'' copies are untouched');

-- ===== F01-F02: keys =====
select ok(exists (select 1 from pg_constraint k
                   where k.conname = 'carer_client_details_client_same_agency_fkey'
                     and k.conrelid = 'public.carer_client_details'::regclass
                     and k.contype = 'f'
                     and k.confrelid = 'public.clients'::regclass
                     and k.confdeltype = 'r'),
  'F01 a copy links with (agency_id, client_id) to a client of the same agency, and is never deleted by cascade');
select matches(pg_temp.try(format('delete from public.clients where id = %L', pg_temp.cid('clB'))),
  'carer_client_details_client_same_agency_fkey',
  'F02 a client cannot be deleted directly while its copy exists (erase_client is the way)');

select * from finish();
rollback;
