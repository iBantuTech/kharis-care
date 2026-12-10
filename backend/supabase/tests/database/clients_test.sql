-- Task 6: the clients table (migration 11): protection, row checks, the
-- commit-time responsible-person rule, and who sees what.
-- Rules: backend/docs/clients.md. Fake data only. Everything rolls back.
begin;
create extension if not exists pgtap with schema extensions;
select plan(50);

-- ===== Temporary helpers (they disappear when the test ends) =====
-- Fake, deterministic ids from a short name.
create function pg_temp.u(n text) returns uuid language sql immutable as $$
  select md5('kharis-cl-' || n)::uuid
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

-- Run statements as postgres (optionally with a signed-in user id on the
-- session, so auth.uid() returns it), force the deferred checks to run now,
-- then undo everything. Returns 'ok' or 'error:<message>'.
create function pg_temp.try(q text, uid uuid default null) returns text
language plpgsql as $$
declare msg text;
begin
  begin
    if uid is not null then
      perform set_config('request.jwt.claims',
        json_build_object('sub', uid, 'role', 'authenticated')::text, true);
    end if;
    execute q;
    set constraints all immediate;
    raise exception 'kharis-test-undo';
  exception when others then
    msg := case when sqlerrm = 'kharis-test-undo' then 'ok' else 'error:' || sqlerrm end;
  end;
  perform set_config('request.jwt.claims', '', true);
  set constraints all deferred;
  return msg;
end $$;

-- A valid fake client in Agency A, responsible coordinator b1.
create function pg_temp.base() returns jsonb language sql stable as $$
  select jsonb_build_object(
    'id', gen_random_uuid(), 'agency_id', pg_temp.u('agencyA'),
    'display_name', 'Test Client', 'date_of_birth', '1940-01-01',
    'address_line1', '1 Fake Street', 'town', 'Faketown', 'postcode', 'ZZ1 1ZZ',
    'status', 'active', 'responsible_member_id', pg_temp.mid('b1'),
    'created_at', now(), 'updated_at', now())
$$;

-- The insert statement for the base client with some fields changed.
create function pg_temp.ins(changes jsonb) returns text language sql stable as $$
  select format(
    'insert into public.clients select * from jsonb_populate_record(null::public.clients, %L::jsonb)',
    pg_temp.base() || changes)
$$;

-- How many clients a signed-in user sees through the API.
create function pg_temp.seen(n text) returns text language sql as $$
  select pg_temp.q_as('authenticated', pg_temp.u(n), 'select count(*)::text from public.clients')
$$;

-- ===== Fake data =====
-- Agency A: owner a manages admin p and managers b and c.
--   b manages coordinators b1, b2 (deactivated) and b3; b1 manages carer b1k.
--   c manages coordinator c1; c1 manages carer c1k.
-- Agency X: owner x manages coordinator x1.
-- ps is platform staff (no membership).
-- Clients: kb1 (responsible b1), kb (b), kb3 (b3), kc1 (c1) in Agency A;
--   kx (x1) in Agency X.
insert into auth.users (id, email)
select pg_temp.u(n), n || '@test.local'
  from unnest(array['a', 'p', 'b', 'c', 'b1', 'b2', 'b3', 'b1k', 'c1', 'c1k',
                    'x', 'x1', 'ps']) n;

insert into public.agencies (id, name, country_code, time_zone) values
  (pg_temp.u('agencyA'), 'Agency A', 'GB', 'Europe/London'),
  (pg_temp.u('agencyX'), 'Agency X', 'GB', 'Europe/London');

insert into private.platform_staff (user_id) values (pg_temp.u('ps'));

do $$
begin
  perform private.create_owner(pg_temp.u('agencyA'), pg_temp.u('a'), 'A');
  perform pg_temp.add_as('a', 'p', 'admin', 'P');
  perform pg_temp.add_as('a', 'b', 'registered_manager', 'B');
  perform pg_temp.add_as('a', 'c', 'registered_manager', 'C');
  perform pg_temp.add_as('b', 'b1', 'coordinator', 'B1');
  perform pg_temp.add_as('b', 'b2', 'coordinator', 'B2');
  perform pg_temp.add_as('b', 'b3', 'coordinator', 'B3');
  perform pg_temp.add_as('b1', 'b1k', 'carer', 'B1K');
  perform pg_temp.add_as('c', 'c1', 'coordinator', 'C1');
  perform pg_temp.add_as('c1', 'c1k', 'carer', 'C1K');
  perform private.create_owner(pg_temp.u('agencyX'), pg_temp.u('x'), 'X');
  perform pg_temp.add_as('x', 'x1', 'coordinator', 'X1');
end $$;

-- Operator path: b2 is deactivated (no reports, no clients).
update public.memberships set status = 'deactivated', deactivated_at = now()
 where user_id = pg_temp.u('b2');

-- Fixture clients, on the operator path (the client functions come in migration 12).
insert into public.clients
select r.*
  from (values
    (jsonb_build_object('id', pg_temp.u('kb1'), 'display_name', 'Client KB1')),
    (jsonb_build_object('id', pg_temp.u('kb'), 'display_name', 'Client KB',
                        'responsible_member_id', pg_temp.mid('b'))),
    (jsonb_build_object('id', pg_temp.u('kb3'), 'display_name', 'Client KB3',
                        'responsible_member_id', pg_temp.mid('b3'))),
    (jsonb_build_object('id', pg_temp.u('kc1'), 'display_name', 'Client KC1',
                        'responsible_member_id', pg_temp.mid('c1'))),
    (jsonb_build_object('id', pg_temp.u('kx'), 'display_name', 'Client KX',
                        'agency_id', pg_temp.u('agencyX'),
                        'responsible_member_id', pg_temp.mid('x1')))
  ) v(x)
  cross join lateral jsonb_populate_record(null::public.clients, pg_temp.base() || v.x) r;

-- Run every pending deferred check once now, so the tests below start clean.
set constraints all immediate;
set constraints all deferred;

-- ===== P01-P11: protection =====
select ok(pg_temp.exec_as('authenticated', pg_temp.u('a'),
    'insert into public.clients (display_name) values (''Nope'')') like '%permission denied%',
  'P01 a signed-in user (the owner) cannot insert a client directly');
select ok(pg_temp.exec_as('authenticated', pg_temp.u('a'),
    'update public.clients set town = ''Elsewhere''') like '%permission denied%',
  'P02 a signed-in user cannot update clients directly');
select ok(pg_temp.exec_as('authenticated', pg_temp.u('a'),
    'delete from public.clients') like '%permission denied%',
  'P03 a signed-in user (the owner) cannot delete clients');
select ok(pg_temp.exec_as('anon', null, 'select 1 from public.clients') like '%permission denied%',
  'P04 anon cannot read clients');
select ok(pg_temp.exec_as('service_role', null,
    format('delete from public.clients where id = %L', pg_temp.u('kb1'))) like '%permission denied%',
  'P05 the service role cannot delete a client directly');
select ok(pg_temp.exec_as('service_role', null, 'truncate public.clients') like '%permission denied%',
  'P06 the service role cannot truncate clients');
select is(pg_temp.q_as('service_role', null,
    format('select count(*)::text from public.clients where agency_id in (%L, %L)',
           pg_temp.u('agencyA'), pg_temp.u('agencyX'))),
  'ok:5',
  'P07 the service role can read every client');
select ok(has_table_privilege('service_role', 'public.clients', 'select')
      and has_table_privilege('service_role', 'public.clients', 'insert')
      and has_table_privilege('service_role', 'public.clients', 'update'),
  'P08 the service role keeps select, insert and update for operator repairs');
select ok((select c.relrowsecurity from pg_class c where c.oid = 'public.clients'::regclass),
  'P09 row-level security is on for clients');
select ok(not has_table_privilege('authenticated', 'public.clients', 'insert')
      and not has_table_privilege('authenticated', 'public.clients', 'delete')
      and not has_any_column_privilege('authenticated', 'public.clients', 'update')
      and not has_any_column_privilege('anon', 'public.clients', 'select'),
  'P10 no insert, update or delete grant for signed-in users, nothing for anon');
select ok(pg_temp.exec_as('service_role', null,
    format('update public.clients set id = gen_random_uuid() where id = %L', pg_temp.u('kb1')))
    like '%A client''s id cannot be changed%'
      and pg_temp.try(format('update public.clients set id = gen_random_uuid() where id = %L',
                             pg_temp.u('kb1')))
          = 'error:A client''s id cannot be changed',
  'P11 a client''s id cannot be changed, by the service role or in the SQL editor');

-- ===== C01-C17: row checks =====
select ok(pg_temp.try(pg_temp.ins('{"display_name": "   "}')) like '%clients_display_name_check%',
  'C01 a blank name is refused');
select ok(pg_temp.try(pg_temp.ins(jsonb_build_object('display_name', repeat('n', 201))))
    like '%clients_display_name_check%',
  'C02 a name over 200 characters is refused');
select ok(pg_temp.try(pg_temp.ins('{"preferred_name": " "}')) like '%clients_preferred_name_check%',
  'C03 a blank preferred name is refused');
select ok(pg_temp.try(pg_temp.ins(jsonb_build_object('preferred_name', repeat('n', 201))))
    like '%clients_preferred_name_check%',
  'C04 a preferred name over 200 characters is refused');
select ok(pg_temp.try(pg_temp.ins(jsonb_build_object('date_of_birth', current_date + 1)))
    like '%clients_date_of_birth_check%',
  'C05 a date of birth in the future is refused');
select ok(pg_temp.try(pg_temp.ins('{"status": "paused"}')) like '%clients_status_check%',
  'C06 an unknown status is refused');
select ok(pg_temp.try(pg_temp.ins('{"address_line1": ""}')) like '%clients_address_line1_check%',
  'C07 a blank first address line is refused');
select ok(pg_temp.try(pg_temp.ins('{"address_line2": "  "}')) like '%clients_address_line2_check%',
  'C08 a blank second address line is refused (leave it empty instead)');
select ok(pg_temp.try(pg_temp.ins('{"town": " "}')) like '%clients_town_check%',
  'C09 a blank town is refused');
select ok(pg_temp.try(pg_temp.ins('{"postcode": " "}')) like '%clients_postcode_check%',
  'C10 a blank postcode is refused');
select ok(pg_temp.try(pg_temp.ins('{"postcode": "ZZ1 1ZZ ZZ1 1"}')) like '%clients_postcode_check%',
  'C11 a postcode over 12 characters is refused');
select ok(pg_temp.try(pg_temp.ins('{"latitude": 51.5}')) like '%clients_location_pair_check%',
  'C12 a latitude without a longitude is refused');
select ok(pg_temp.try(pg_temp.ins('{"longitude": -0.1}')) like '%clients_location_pair_check%',
  'C13 a longitude without a latitude is refused');
select ok(pg_temp.try(pg_temp.ins('{"latitude": 91, "longitude": 0}')) like '%clients_latitude_check%',
  'C14 a latitude outside -90 to 90 is refused');
select ok(pg_temp.try(pg_temp.ins('{"latitude": 0, "longitude": -181}')) like '%clients_longitude_check%',
  'C15 a longitude outside -180 to 180 is refused');
select ok(pg_temp.try(pg_temp.ins(jsonb_build_object('responsible_member_id', pg_temp.mid('x1'))))
    like '%clients_responsible_same_agency_fkey%',
  'C16 a responsible person from another agency is refused');
select is(pg_temp.try(pg_temp.ins(
    '{"preferred_name": "Testy", "address_line2": "Flat 2", "latitude": 51.501234, "longitude": -0.141234, "status": "on_hold"}')),
  'ok',
  'C17 a complete valid client with a location is accepted');

-- ===== R01-R09: the commit-time responsible-person rule =====
select ok(pg_temp.try(pg_temp.ins(jsonb_build_object('responsible_member_id', pg_temp.mid('b1k'))))
    like '%responsible person must be an active member of the agency who is not a carer%',
  'R01 a carer as responsible person is refused at commit');
select ok(pg_temp.try(pg_temp.ins(jsonb_build_object('responsible_member_id', pg_temp.mid('b2'))))
    like '%responsible person must be an active member of the agency who is not a carer%',
  'R02 a deactivated member as responsible person is refused at commit');
select ok(pg_temp.try(format(
    'update public.clients set responsible_member_id = %L where id = %L',
    pg_temp.mid('b1k'), pg_temp.u('kb1')))
    like '%responsible person must be an active member of the agency who is not a carer%',
  'R03 changing a client''s responsible person to a carer is refused at commit');
select ok(pg_temp.try(format(
    'update public.memberships set role = ''carer'', priority = null where id = %L',
    pg_temp.mid('b3')))
    like '%responsible person must be an active member of the agency who is not a carer%',
  'R04 making a responsible coordinator a carer is refused, even on the operator path');
select ok(pg_temp.try(format(
    'update public.memberships set status = ''deactivated'', deactivated_at = now() where id = %L',
    pg_temp.mid('b1')), pg_temp.u('a'))
    like '%responsible person must be an active member of the agency who is not a carer%',
  'R05 deactivating a responsible person as a signed-in user, without moving their clients, is refused');
select is(pg_temp.try(format(
    'update public.memberships set status = ''deactivated'', deactivated_at = now() where id = %L',
    pg_temp.mid('b1'))),
  'ok',
  'R06 on the operator path (containment, repairs) a responsible person may be deactivated');
select is(pg_temp.try(format(
    'update public.memberships set status = ''deactivated'', deactivated_at = now() where id = %L;
     update public.clients set town = ''Othertown'', status = ''on_hold'' where id = %L',
    pg_temp.mid('b1'), pg_temp.u('kb1'))),
  'ok',
  'R07 a client whose responsible person was deactivated by an operator can still be edited');
select is(pg_temp.try(format(
    'update public.clients set responsible_member_id = %L where id = %L',
    pg_temp.mid('c1'), pg_temp.u('kb1'))),
  'ok',
  'R08 moving a client to another active coordinator is accepted');
select is(pg_temp.try(format(
    'update public.memberships set status = ''deactivated'', deactivated_at = now() where id = %L',
    pg_temp.mid('b1k')), pg_temp.u('a')),
  'ok',
  'R09 deactivating a member with no clients is not affected by the rule');

-- ===== U01: housekeeping =====
update public.clients set updated_at = '2000-01-01' where id = pg_temp.u('kb');
select is((select c.updated_at from public.clients c where c.id = pg_temp.u('kb')), now(),
  'U01 updated_at is stamped by the trigger, not by the writer');

-- ===== V01-V12: who sees what =====
select is(pg_temp.seen('a'), 'ok:4', 'V01 the owner sees all four of the agency''s clients');
select is(pg_temp.seen('p'), 'ok:4', 'V02 an admin sees all of the agency''s clients');
select is(pg_temp.seen('b'), 'ok:4', 'V03 a manager sees all clients, including another manager''s branch');
select is(pg_temp.seen('c'), 'ok:4', 'V04 the other manager sees all clients too');
select is(pg_temp.seen('b1'), 'ok:4', 'V05 a coordinator sees all of the agency''s clients');
select is(pg_temp.q_as('authenticated', pg_temp.u('c1'),
    format('select count(*)::text from public.clients where id = %L', pg_temp.u('kb1'))),
  'ok:1',
  'V06 a coordinator sees a client of a sibling branch');
select is(pg_temp.seen('b1k'), 'ok:0', 'V07 a carer sees no clients');
select is(pg_temp.seen('b2'), 'ok:0', 'V08 a deactivated member sees no clients');
select is(pg_temp.seen('x'), 'ok:1', 'V09 another agency''s owner sees only their own client');
select is(pg_temp.q_as('authenticated', pg_temp.u('x1'),
    format('select count(*)::text from public.clients where agency_id = %L', pg_temp.u('agencyA'))),
  'ok:0',
  'V10 another agency''s coordinator sees none of Agency A''s clients');
select ok(pg_temp.q_as('anon', null, 'select count(*)::text from public.clients') like '%permission denied%',
  'V11 anon sees nothing');
select is(pg_temp.seen('ps'), 'ok:0', 'V12 platform staff see no clients');

select * from finish();
rollback;
