-- Task 18: the care task tables (migration 30): client_tasks, visit_tasks and
-- visit_task_results. Protection, links and checks, the guards, who sees what,
-- and no direct writes.
-- Rules: backend/docs/care-tasks.md. Fake data only. Everything rolls back.
begin;
create extension if not exists pgtap with schema extensions;
select plan(103);

-- ===== Temporary helpers (they disappear when the test ends) =====
-- Fake, deterministic ids from a short name.
create function pg_temp.u(n text) returns uuid language sql immutable as $$
  select md5('kharis-ctk-' || n)::uuid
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

-- One valid new row for each table, all in Agency A:
--   client_tasks: a task for client clA;
--   visit_tasks: a task for visit vA1 only (no source);
--   visit_task_results: carer c1 did task xA2 of visit vA1.
create function pg_temp.base(tbl text) returns jsonb language sql stable as $$
  select case tbl
    when 'client_tasks' then jsonb_build_object(
      'id', gen_random_uuid(), 'agency_id', pg_temp.u('agencyA'), 'client_id', pg_temp.u('clA'),
      'label', 'Make breakfast', 'area', 'eating_drinking', 'sort_order', 1,
      'created_by', pg_temp.mid('k'), 'created_at', now())
    when 'visit_tasks' then jsonb_build_object(
      'id', gen_random_uuid(), 'agency_id', pg_temp.u('agencyA'), 'visit_id', pg_temp.u('vA1'),
      'label', 'Make breakfast', 'area', 'eating_drinking', 'sort_order', 1,
      'created_by', pg_temp.mid('k'), 'created_at', now())
    else jsonb_build_object(
      'id', gen_random_uuid(), 'agency_id', pg_temp.u('agencyA'), 'visit_id', pg_temp.u('vA1'),
      'visit_task_id', pg_temp.u('xA2'), 'membership_id', pg_temp.mid('c1'),
      'outcome', 'done', 'occurred_at', '2027-01-10 09:20:00+00', 'received_at', now(),
      'late_entry', false)
  end
$$;

-- The insert statement for that row with some fields changed.
create function pg_temp.ins(tbl text, changes jsonb default '{}') returns text language sql stable as $$
  select format(
    'insert into public.%1$I select * from jsonb_populate_record(null::public.%1$I, %2$L::jsonb)',
    tbl, pg_temp.base(tbl) || changes)
$$;

-- An update of one row.
create function pg_temp.upd(tbl text, row_id text, what text) returns text language sql stable as $$
  select format('update public.%I set %s where id = %L', tbl, what, pg_temp.u(row_id))
$$;

-- A delete while the erase marker names a client. Fails unless exactly the
-- expected number of rows goes.
create function pg_temp.del_marked(cl text, tbl text, condition text, expected integer)
returns text language sql stable as $$
  select format(
    'do $x$ declare n bigint; begin '
    'perform set_config(''kharis.erasing_client'', %L, true); '
    'delete from public.%I where %s; '
    'get diagnostics n = row_count; '
    'if n <> %s then raise exception ''deleted %% rows'', n; end if; end $x$',
    pg_temp.u(cl), tbl, condition, expected)
$$;

-- What a signed-in user sees: 'client_tasks/visit_tasks/visit_task_results'.
create function pg_temp.seen(n text) returns text language sql as $$
  select replace(pg_temp.q_as('authenticated', pg_temp.u(n), 'select count(*)::text from public.client_tasks'),
                 'error:permission denied for table client_tasks', 'denied')
         || ' ' ||
         pg_temp.q_as('authenticated', pg_temp.u(n),
    'select (select count(*) from public.visit_tasks) || ''/'' || '
    '(select count(*) from public.visit_task_results)')
$$;

-- What they get from the logged functions (migration 39): the ids of the usual
-- tasks (read_client of these clients), and of the visit tasks and every answer
-- (read_visit of these visits); or the words of the first refusal.
create function pg_temp.through(n text, clients text[], visits text[]) returns text language sql as $$
  select pg_temp.q_as('authenticated', pg_temp.u(n), format(
    'select string_agg(x.id, '' '' order by x.id) from ('
    'select t ->> ''id'' as id from unnest(%L::uuid[]) c, jsonb_array_elements(public.read_client(c) -> ''tasks'') t '
    'union all select y.id from unnest(%L::uuid[]) v, jsonb_array_elements(public.read_visit(v) -> ''tasks'') t, '
    'lateral (select t ->> ''id'' as id union all '
    'select r ->> ''id'' from jsonb_array_elements(t -> ''answers'') r) y) x',
    (select coalesce(array_agg(pg_temp.u(s)), '{}') from unnest(clients) s),
    (select coalesce(array_agg(pg_temp.u(s)), '{}') from unnest(visits) s)))
$$;
-- The answer through() must give for these rows.
create function pg_temp.these(names text[]) returns text language sql immutable as $$
  select 'ok:' || string_agg(pg_temp.u(s)::text, ' ' order by pg_temp.u(s)::text) from unnest(names) s
$$;

-- The columns of a table that signed-in users may select, in alphabetical order.
create function pg_temp.readable(tbl text) returns text language sql stable as $$
  select string_agg(a.attname::text, ', ' order by a.attname::text collate "C")
    from pg_attribute a
   where a.attrelid = ('public.' || tbl)::regclass and a.attnum > 0 and not a.attisdropped
     and has_column_privilege('authenticated', a.attrelid, a.attnum, 'select')
$$;

create function pg_temp.the_tables() returns setof text language sql immutable as $$
  select unnest(array['client_tasks', 'visit_tasks', 'visit_task_results'])
$$;

-- ===== Fake data =====
-- Agency A: owner a > manager m > coordinator k > carers c1 and c2.
--   Clients clA and clA2 (responsible k). Visits vA1 (clA, c1), vA2 (clA2, c2).
--   Usual tasks: tA1 and tA2 (retired) for clA, tA3 for clA2.
--   Visit tasks: vA1 has xA1 (from tA1), xA2 (this visit only) and xA4
--     (withdrawn); vA2 has xA3 (from tA3).
--   Results: rA1 (c1, xA1 not done), rA2 (c1, corrects rA1: done), rA3 (c2, xA3 done).
-- Agency B: owner bo > coordinator bk > carer bc. One of everything: clB, vB1,
--   tB1, xB1, rB1.
-- ps is platform staff (no membership).
insert into auth.users (id, email)
select pg_temp.u(n), 'ctk.' || n || '@test.local'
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
  (pg_temp.u('clA'),  pg_temp.u('agencyA'), 'Task Testclient A',  '1940-01-01', '1 Fake Street', 'Faketown', 'ZZ1 1ZZ', pg_temp.mid('k')),
  (pg_temp.u('clA2'), pg_temp.u('agencyA'), 'Task Testclient A2', '1941-02-02', '2 Fake Street', 'Faketown', 'ZZ1 1ZZ', pg_temp.mid('k')),
  (pg_temp.u('clB'),  pg_temp.u('agencyB'), 'Task Testclient B',  '1942-03-03', '3 Fake Street', 'Faketown', 'ZZ2 2ZZ', pg_temp.mid('bk'));

insert into public.visits
  (id, agency_id, client_id, assigned_member_id, planned_start, planned_end, created_by)
values
  (pg_temp.u('vA1'), pg_temp.u('agencyA'), pg_temp.u('clA'), pg_temp.mid('c1'),
   '2027-01-10 09:00+00', '2027-01-10 10:00+00', pg_temp.mid('k')),
  (pg_temp.u('vA2'), pg_temp.u('agencyA'), pg_temp.u('clA2'), pg_temp.mid('c2'),
   '2027-01-10 11:00+00', '2027-01-10 12:00+00', pg_temp.mid('k')),
  (pg_temp.u('vB1'), pg_temp.u('agencyB'), pg_temp.u('clB'), pg_temp.mid('bc'),
   '2027-01-10 09:00+00', '2027-01-10 10:00+00', pg_temp.mid('bk'));

insert into public.client_tasks
  (id, agency_id, client_id, label, area, created_by, retired_at, retired_by)
values
  (pg_temp.u('tA1'), pg_temp.u('agencyA'), pg_temp.u('clA'), 'Help with a shower',
   'personal_cleansing_dressing', pg_temp.mid('k'), null, null),
  (pg_temp.u('tA2'), pg_temp.u('agencyA'), pg_temp.u('clA'), 'Make lunch',
   'eating_drinking', pg_temp.mid('k'), now(), pg_temp.mid('k')),
  (pg_temp.u('tA3'), pg_temp.u('agencyA'), pg_temp.u('clA2'), 'Make tea',
   'eating_drinking', pg_temp.mid('k'), null, null),
  (pg_temp.u('tB1'), pg_temp.u('agencyB'), pg_temp.u('clB'), 'Help to bed',
   'sleeping', pg_temp.mid('bk'), null, null);

insert into public.visit_tasks
  (id, agency_id, visit_id, source_task_id, label, area, created_by, withdrawn_at, withdrawn_by)
values
  (pg_temp.u('xA1'), pg_temp.u('agencyA'), pg_temp.u('vA1'), pg_temp.u('tA1'), 'Help with a shower',
   'personal_cleansing_dressing', pg_temp.mid('k'), null, null),
  (pg_temp.u('xA2'), pg_temp.u('agencyA'), pg_temp.u('vA1'), null, 'Bring in the bins',
   'other', pg_temp.mid('k'), null, null),
  (pg_temp.u('xA4'), pg_temp.u('agencyA'), pg_temp.u('vA1'), null, 'Change the bed',
   'sleeping', pg_temp.mid('k'), now(), pg_temp.mid('k')),
  (pg_temp.u('xA3'), pg_temp.u('agencyA'), pg_temp.u('vA2'), pg_temp.u('tA3'), 'Make tea',
   'eating_drinking', pg_temp.mid('k'), null, null),
  (pg_temp.u('xB1'), pg_temp.u('agencyB'), pg_temp.u('vB1'), pg_temp.u('tB1'), 'Help to bed',
   'sleeping', pg_temp.mid('bk'), null, null);

insert into public.visit_task_results
  (id, agency_id, visit_id, visit_task_id, membership_id, outcome, reason, corrects, occurred_at)
values
  (pg_temp.u('rA1'), pg_temp.u('agencyA'), pg_temp.u('vA1'), pg_temp.u('xA1'), pg_temp.mid('c1'),
   'not_done', 'client_declined', null, '2027-01-10 09:10+00'),
  (pg_temp.u('rA2'), pg_temp.u('agencyA'), pg_temp.u('vA1'), pg_temp.u('xA1'), pg_temp.mid('c1'),
   'done', null, pg_temp.u('rA1'), '2027-01-10 09:15+00'),
  (pg_temp.u('rA3'), pg_temp.u('agencyA'), pg_temp.u('vA2'), pg_temp.u('xA3'), pg_temp.mid('c2'),
   'done', null, null, '2027-01-10 11:10+00'),
  (pg_temp.u('rB1'), pg_temp.u('agencyB'), pg_temp.u('vB1'), pg_temp.u('xB1'), pg_temp.mid('bc'),
   'done', null, null, '2027-01-10 09:20+00');

-- Run every pending deferred check once now, so the tests below start clean.
set constraints all immediate;
set constraints all deferred;

-- ===== P01-P09: protection =====
select is(
  (select count(*)::int from pg_class c
    where c.oid in (select ('public.' || t)::regclass from pg_temp.the_tables() t) and c.relrowsecurity),
  3,
  'P01 row-level security is on for all three tables');
select is(pg_temp.readable('client_tasks'),
  null,
  'P02 signed-in users may select no column of client_tasks (managers use read_client, which is logged)');
select is(pg_temp.readable('visit_tasks'),
  'agency_id, area, created_at, created_by, id, label, sort_order, source_task_id, visit_id, '
  'withdrawn_at, withdrawn_by',
  'P03 signed-in users may select exactly the 11 columns of visit_tasks');
select is(pg_temp.readable('visit_task_results'),
  'agency_id, corrects, id, late_entry, membership_id, occurred_at, outcome, reason, received_at, '
  'visit_id, visit_task_id',
  'P04 signed-in users may select exactly the 11 columns of visit_task_results');
select is(
  (select count(*)::int from pg_attribute a
    where a.attrelid in (select ('public.' || t)::regclass from pg_temp.the_tables() t)
      and a.attnum > 0 and not a.attisdropped),
  32,
  'P05 the three tables have those 32 columns and no others');
select ok(
  (select bool_and(not has_table_privilege(r, 'public.' || t, 'insert,update,delete,truncate')
                   and not has_any_column_privilege(r, 'public.' || t, 'insert,update'))
     from pg_temp.the_tables() t cross join unnest(array['authenticated', 'service_role']) r),
  'P06 neither signed-in users nor the service role may write to any of them');
select ok(
  (select bool_and(not has_table_privilege('anon', 'public.' || t,
                                           'select,insert,update,delete,truncate,references,trigger')
                   and not has_any_column_privilege('anon', 'public.' || t, 'select,insert,update,references'))
     from pg_temp.the_tables() t),
  'P07 anon holds no privilege on any of them');
select ok(
  (select bool_and(has_table_privilege('service_role', 'public.' || t, 'select')) from pg_temp.the_tables() t),
  'P08 the service role may read all three');
select ok(
  (select bool_and(not has_function_privilege(r, 'private.' || t || '_guard()', 'execute'))
     from pg_temp.the_tables() t cross join unnest(array['authenticated', 'anon']) r),
  'P09 the guard functions cannot be called from the API');

-- ===== K01-K11: client_tasks (as postgres, so the table itself refuses) =====
select is(pg_temp.try(pg_temp.ins('client_tasks')), 'ok',
  'K01 a normal task is accepted');
select is(
  (select string_agg(t || ' ' || x.area, ', ')
     from unnest(array['safe_environment', 'communication', 'breathing', 'eating_drinking',
                       'elimination', 'personal_cleansing_dressing', 'body_temperature',
                       'mobilising', 'sleeping', 'other']) x(area)
     cross join unnest(array['client_tasks', 'visit_tasks']) t
    where pg_temp.try(pg_temp.ins(t, jsonb_build_object('area', x.area))) <> 'ok'),
  null,
  'K02 all ten areas are accepted, on both task tables');
select matches(pg_temp.try(pg_temp.ins('client_tasks', '{"area": "gardening"}')),
  'client_tasks_area_check',
  'K03 an unknown area is refused');
select matches(pg_temp.try(pg_temp.ins('client_tasks', '{"label": "   "}')),
  'client_tasks_label_check',
  'K04 a blank label is refused');
select is(pg_temp.try(pg_temp.ins('client_tasks', jsonb_build_object('label', repeat('x', 200)))), 'ok',
  'K05 a label of 200 characters is accepted');
select matches(pg_temp.try(pg_temp.ins('client_tasks', jsonb_build_object('label', repeat('x', 201)))),
  'client_tasks_label_check',
  'K06 a label of 201 characters is refused');
select matches(pg_temp.try(pg_temp.ins('client_tasks', '{"sort_order": -1}')),
  'client_tasks_sort_order_check',
  'K07 a negative order is refused');
select matches(pg_temp.try(pg_temp.ins('client_tasks', '{"retired_at": "2027-01-01"}')),
  'client_tasks_retired_complete_check',
  'K08 retired without saying who is refused');
select matches(pg_temp.try(pg_temp.ins('client_tasks', jsonb_build_object('client_id', pg_temp.u('clB')))),
  'client_tasks_client_same_agency_fkey',
  'K09 a task cannot be for another agency''s client');
select matches(pg_temp.try(pg_temp.ins('client_tasks', jsonb_build_object('created_by', pg_temp.mid('bk')))),
  'client_tasks_created_by_same_agency_fkey',
  'K10 a task cannot be added by another agency''s member');
select matches(pg_temp.try(pg_temp.ins('client_tasks',
    jsonb_build_object('retired_at', now(), 'retired_by', pg_temp.mid('bk')))),
  'client_tasks_retired_by_same_agency_fkey',
  'K11 a task cannot be retired by another agency''s member');

-- ===== K12-K23: visit_tasks =====
select is(pg_temp.try(pg_temp.ins('visit_tasks')), 'ok',
  'K12 a task for one visit only is accepted');
select is(pg_temp.try(pg_temp.ins('visit_tasks', jsonb_build_object('source_task_id', pg_temp.u('tA2')))), 'ok',
  'K13 a task copied from a usual task is accepted');
select matches(pg_temp.try(pg_temp.ins('visit_tasks', jsonb_build_object('source_task_id', pg_temp.u('tA1')))),
  'visit_tasks_source_once_key',
  'K14 the same usual task cannot be on a visit twice');
select matches(pg_temp.try(pg_temp.ins('visit_tasks', jsonb_build_object('source_task_id', pg_temp.u('tB1')))),
  'visit_tasks_source_same_agency_fkey',
  'K15 a visit''s task cannot come from another agency''s task');
select matches(pg_temp.try(pg_temp.ins('visit_tasks', jsonb_build_object('visit_id', pg_temp.u('vB1')))),
  'visit_tasks_visit_same_agency_fkey',
  'K16 a task cannot be on another agency''s visit');
select matches(pg_temp.try(pg_temp.ins('visit_tasks', '{"area": "gardening"}')),
  'visit_tasks_area_check',
  'K17 an unknown area is refused');
select matches(pg_temp.try(pg_temp.ins('visit_tasks', '{"label": " "}')),
  'visit_tasks_label_check',
  'K18 a blank label is refused');
select matches(pg_temp.try(pg_temp.ins('visit_tasks', jsonb_build_object('label', repeat('x', 201)))),
  'visit_tasks_label_check',
  'K19 a label of 201 characters is refused');
select matches(pg_temp.try(pg_temp.ins('visit_tasks', '{"sort_order": -1}')),
  'visit_tasks_sort_order_check',
  'K20 a negative order is refused');
select matches(pg_temp.try(pg_temp.ins('visit_tasks', jsonb_build_object('withdrawn_by', pg_temp.mid('k')))),
  'visit_tasks_withdrawn_complete_check',
  'K21 withdrawn without saying when is refused');
select matches(pg_temp.try(pg_temp.ins('visit_tasks', jsonb_build_object('created_by', pg_temp.mid('bk')))),
  'visit_tasks_created_by_same_agency_fkey',
  'K22 a visit''s task cannot be added by another agency''s member');
select matches(pg_temp.try(pg_temp.ins('visit_tasks',
    jsonb_build_object('withdrawn_at', now(), 'withdrawn_by', pg_temp.mid('bk')))),
  'visit_tasks_withdrawn_by_same_agency_fkey',
  'K23 a visit''s task cannot be withdrawn by another agency''s member');

-- ===== K24-K40: visit_task_results =====
select is(pg_temp.try(pg_temp.ins('visit_task_results')), 'ok',
  'K24 done, without a reason, is accepted');
select is(
  (select string_agg(r, ', ')
     from unnest(array['client_declined', 'client_unwell', 'client_unavailable',
                       'not_needed_today', 'could_not_complete', 'other']) r
    where pg_temp.try(pg_temp.ins('visit_task_results',
            jsonb_build_object('outcome', 'not_done', 'reason', r))) <> 'ok'),
  null,
  'K25 not done is accepted with each of the six reasons');
select matches(pg_temp.try(pg_temp.ins('visit_task_results', '{"outcome": "not_done"}')),
  'visit_task_results_reason_check',
  'K26 not done without a reason is refused');
select matches(pg_temp.try(pg_temp.ins('visit_task_results', '{"outcome": "not_done", "reason": "too tired"}')),
  'visit_task_results_reason_check',
  'K27 an unknown reason is refused');
select matches(pg_temp.try(pg_temp.ins('visit_task_results', '{"reason": "other"}')),
  'visit_task_results_reason_check',
  'K28 done with a reason is refused');
select matches(pg_temp.try(pg_temp.ins('visit_task_results', '{"outcome": "maybe", "reason": "other"}')),
  'visit_task_results_outcome_check',
  'K29 an unknown outcome is refused');
select matches(pg_temp.try(pg_temp.ins('visit_task_results', '{"occurred_at": "infinity"}')),
  'visit_task_results_occurred_at_check',
  'K30 an endless time is refused');
select matches(pg_temp.try(pg_temp.ins('visit_task_results',
    jsonb_build_object('visit_task_id', pg_temp.u('xA3')))),
  'visit_task_results_task_same_visit_fkey',
  'K31 a task of another visit is refused');
select matches(pg_temp.try(pg_temp.ins('visit_task_results',
    jsonb_build_object('visit_id', pg_temp.u('vB1'), 'visit_task_id', pg_temp.u('xB1')))),
  'visit_task_results_task_same_visit_fkey',
  'K32 another agency''s visit and task are refused');
select matches(pg_temp.try(pg_temp.ins('visit_task_results',
    jsonb_build_object('membership_id', pg_temp.mid('bc')))),
  'visit_task_results_author_same_agency_fkey',
  'K33 an author from another agency is refused');
select is(pg_temp.try(pg_temp.ins('visit_task_results',
    jsonb_build_object('visit_task_id', pg_temp.u('xA1'), 'corrects', pg_temp.u('rA2')))), 'ok',
  'K34 a correction of your own result for the same task is accepted');
select matches(pg_temp.try(pg_temp.ins('visit_task_results',
    jsonb_build_object('visit_task_id', pg_temp.u('xA1'), 'membership_id', pg_temp.mid('c2'),
                       'corrects', pg_temp.u('rA2')))),
  'visit_task_results_corrects_own_result_fkey',
  'K35 a correction of someone else''s result is refused');
select matches(pg_temp.try(pg_temp.ins('visit_task_results',
    jsonb_build_object('corrects', pg_temp.u('rA2')))),
  'visit_task_results_corrects_own_result_fkey',
  'K36 a correction of another task''s result is refused');
select matches(pg_temp.try(pg_temp.ins('visit_task_results',
    jsonb_build_object('corrects', pg_temp.u('nothing')))),
  'visit_task_results_corrects_own_result_fkey',
  'K37 a correction of a missing result is refused');
select matches(pg_temp.try(pg_temp.ins('visit_task_results',
    jsonb_build_object('id', pg_temp.u('self'), 'corrects', pg_temp.u('self')))),
  'visit_task_results_corrects_not_self_check',
  'K38 a result cannot correct itself');
select matches(pg_temp.try(pg_temp.ins('visit_task_results', jsonb_build_object('id', pg_temp.u('rA1')))),
  'visit_task_results_pkey',
  'K39 a repeated result id is refused');
select is(pg_temp.try(pg_temp.ins('visit_task_results',
    jsonb_build_object('visit_task_id', pg_temp.u('xA4')))), 'ok',
  'K40 a result for a withdrawn task is accepted (the care was given)');

-- ===== G01-G07: the client_tasks guard (as postgres, so it holds on every path) =====
select is(pg_temp.try(pg_temp.upd('client_tasks', 'tA1',
    format('retired_at = now(), retired_by = %L', pg_temp.mid('k')))), 'ok',
  'G01 a usual task can be retired');
select is(pg_temp.try(pg_temp.upd('client_tasks', 'tA2', 'retired_at = null, retired_by = null')),
  'error:A retired task cannot be changed',
  'G02 a retired task cannot come back');
select is(
  (select string_agg(w, ' | ')
     from unnest(array['label = ''Changed''', 'area = ''other''', 'sort_order = 9',
                       'id = gen_random_uuid()', 'created_at = now() + interval ''1 day''',
                       format('client_id = %L', pg_temp.u('clA2')),
                       format('agency_id = %L', pg_temp.u('agencyB')),
                       format('created_by = %L', pg_temp.mid('m')),
                       format('label = ''Changed'', retired_at = now(), retired_by = %L', pg_temp.mid('k'))]) w
    where pg_temp.try(pg_temp.upd('client_tasks', 'tA1', w))
          <> 'error:A client''s task cannot be changed; retire it and add a new one'),
  null,
  'G03 nothing else about a usual task can change, not even while retiring it');
select is(pg_temp.try(format('delete from public.client_tasks where id = %L', pg_temp.u('tA2'))),
  'error:Client tasks cannot be deleted',
  'G04 a usual task cannot be deleted');
select is(pg_temp.try('truncate public.client_tasks cascade'),
  'error:Client tasks cannot be deleted',
  'G05 client_tasks cannot be truncated');
select is(pg_temp.try(pg_temp.del_marked('clA', 'client_tasks', format('id = %L', pg_temp.u('tA2')), 1)), 'ok',
  'G06 with the erase marker, a usual task of that client can be deleted');
select is(pg_temp.try(pg_temp.del_marked('clA2', 'client_tasks', format('id = %L', pg_temp.u('tA2')), 1)),
  'error:Client tasks cannot be deleted',
  'G07 the marker does not open another client''s usual tasks');

-- ===== G08-G15: the visit_tasks guard =====
select is(pg_temp.try(pg_temp.upd('visit_tasks', 'xA2',
    format('withdrawn_at = now(), withdrawn_by = %L', pg_temp.mid('k')))), 'ok',
  'G08 a visit''s task can be withdrawn');
select is(pg_temp.try(pg_temp.upd('visit_tasks', 'xA4', 'withdrawn_at = null, withdrawn_by = null')),
  'error:A withdrawn task cannot be changed',
  'G09 a withdrawn task cannot come back');
select is(
  (select string_agg(w, ' | ')
     from unnest(array['label = ''Changed''', 'area = ''other''', 'sort_order = 9',
                       'id = gen_random_uuid()', 'created_at = now() + interval ''1 day''',
                       'source_task_id = null',
                       format('visit_id = %L', pg_temp.u('vA2')),
                       format('agency_id = %L', pg_temp.u('agencyB')),
                       format('created_by = %L', pg_temp.mid('m')),
                       format('label = ''Changed'', withdrawn_at = now(), withdrawn_by = %L', pg_temp.mid('k'))]) w
    where pg_temp.try(pg_temp.upd('visit_tasks', 'xA1', w))
          <> 'error:A visit''s task cannot be changed; withdraw it and add a new one'),
  null,
  'G10 nothing else about a visit''s task can change, not even while withdrawing it');
select is(pg_temp.try(format('delete from public.visit_tasks where id = %L', pg_temp.u('xA2'))),
  'error:Visit tasks cannot be deleted',
  'G11 a visit''s task cannot be deleted');
select is(pg_temp.try('truncate public.visit_tasks cascade'),
  'error:Visit tasks cannot be deleted',
  'G12 visit_tasks cannot be truncated');
select is(pg_temp.try(pg_temp.del_marked('clA', 'visit_tasks', format('id = %L', pg_temp.u('xA2')), 1)), 'ok',
  'G13 with the erase marker, a visit task of that client can be deleted');
select is(pg_temp.try(pg_temp.del_marked('clA2', 'visit_tasks', format('id = %L', pg_temp.u('xA2')), 1)),
  'error:Visit tasks cannot be deleted',
  'G14 the marker does not open another client''s visit tasks');
select matches(pg_temp.try(pg_temp.del_marked('clA', 'visit_tasks', format('id = %L', pg_temp.u('xA1')), 1)),
  'visit_task_results_task_same_visit_fkey',
  'G15 a visit''s task cannot go before its results, even with the marker');

-- ===== G16-G24: the visit_task_results guard, and the marker on every table =====
select is(pg_temp.try(pg_temp.upd('visit_task_results', 'rA3', 'occurred_at = now()')),
  'error:Task results cannot be changed or deleted',
  'G16 a result cannot be changed');
select is(pg_temp.try(format('delete from public.visit_task_results where id = %L', pg_temp.u('rA3'))),
  'error:Task results cannot be changed or deleted',
  'G17 a result cannot be deleted');
select is(pg_temp.try('truncate public.visit_task_results'),
  'error:Task results cannot be changed or deleted',
  'G18 visit_task_results cannot be truncated');
select is(pg_temp.try(pg_temp.del_marked('clA', 'visit_task_results',
    format('visit_id = %L', pg_temp.u('vA1')), 2)), 'ok',
  'G19 with the erase marker, a result and its correction go together');
select is(pg_temp.try(pg_temp.del_marked('clA2', 'visit_task_results',
    format('visit_id = %L', pg_temp.u('vA1')), 2)),
  'error:Task results cannot be changed or deleted',
  'G20 the marker does not open another client''s results');
select is(
  (select string_agg(x.t, ', ')
     from (values ('client_tasks', 'tA1', 'sort_order = 9'),
                  ('visit_tasks', 'xA1', 'sort_order = 9'),
                  ('visit_task_results', 'rA1', 'occurred_at = now()')) x(t, row_id, what)
    where pg_temp.try(format('select set_config(''kharis.erasing_client'', %L, true); ', pg_temp.u('clA'))
                      || pg_temp.upd(x.t, x.row_id, x.what)) not like 'error:%cannot be changed%'),
  null,
  'G21 the erase marker never allows a change');
select is(pg_temp.exec_as('service_role', null,
    pg_temp.del_marked('clA', 'visit_task_results', format('visit_id = %L', pg_temp.u('vA1')), 2)),
  'error:permission denied for table visit_task_results',
  'G22 the service role cannot delete results, even with the marker');
select is(pg_temp.exec_as('authenticated', pg_temp.u('a'),
    pg_temp.del_marked('clA', 'client_tasks', format('id = %L', pg_temp.u('tA2')), 1)),
  'error:permission denied for table client_tasks',
  'G23 the owner cannot delete a usual task, even with the marker');
select is(pg_temp.exec_as('authenticated', pg_temp.u('a'),
    pg_temp.del_marked('clA', 'visit_tasks', format('id = %L', pg_temp.u('xA2')), 1)),
  'error:permission denied for table visit_tasks',
  'G24 the owner cannot delete a visit''s task, even with the marker');

-- ===== W01-W06: no direct writes through the API =====
select is(
  (select string_agg(x.who || ' ' || t, ', ')
     from pg_temp.the_tables() t
     cross join unnest(array['a', 'k', 'c1']) x(who)
    where pg_temp.exec_as('authenticated', pg_temp.u(x.who), pg_temp.ins(t))
          <> 'error:permission denied for table ' || t),
  null,
  'W01 the owner, the coordinator and a carer cannot insert into any of them');
select is(
  (select string_agg(t, ', ') from pg_temp.the_tables() t
    where pg_temp.exec_as('service_role', null, pg_temp.ins(t))
          <> 'error:permission denied for table ' || t),
  null,
  'W02 the service role cannot insert into any of them');
select is(pg_temp.exec_as('authenticated', pg_temp.u('k'),
    pg_temp.upd('client_tasks', 'tA1', 'label = ''Changed''')),
  'error:permission denied for table client_tasks',
  'W03 a coordinator cannot change a usual task directly');
select is(pg_temp.exec_as('authenticated', pg_temp.u('c1'),
    pg_temp.upd('visit_tasks', 'xA1', 'label = ''Changed''')),
  'error:permission denied for table visit_tasks',
  'W04 a carer cannot change a task on their visit');
select is(pg_temp.exec_as('authenticated', pg_temp.u('c1'),
    pg_temp.upd('visit_task_results', 'rA1', 'outcome = ''done''')),
  'error:permission denied for table visit_task_results',
  'W05 a carer cannot change their own result');
select is(pg_temp.exec_as('authenticated', pg_temp.u('c1'),
    format('delete from public.visit_task_results where id = %L', pg_temp.u('rA2'))),
  'error:permission denied for table visit_task_results',
  'W06 a carer cannot delete their own result');

-- ===== R01-R24: who sees what (usual tasks, then visit tasks / results) =====
-- Directly from the tables: usual tasks nobody, the rest only their own (since
-- migration 41). Managers get everything from read_client and read_visit.
select is(pg_temp.seen('a'), 'denied ok:0/0', 'R01 the owner, with no visit of their own, reads nothing directly');
select is(pg_temp.through('a', array['clA', 'clA2'], array['vA1', 'vA2']), pg_temp.these(array['tA1', 'tA2', 'tA3', 'xA1', 'xA2', 'xA3', 'xA4', 'rA1', 'rA2', 'rA3']),
  'R16 the owner gets everything of the agency from the functions: 3 usual tasks, 4 visit tasks, 3 results');
select is(pg_temp.seen('m'), 'denied ok:0/0', 'R02 the manager, with no visit of their own, reads nothing directly');
select is(pg_temp.through('m', array['clA', 'clA2'], array['vA1', 'vA2']), pg_temp.these(array['tA1', 'tA2', 'tA3', 'xA1', 'xA2', 'xA3', 'xA4', 'rA1', 'rA2', 'rA3']),
  'R17 the manager gets everything of the agency from the functions: 3 usual tasks, 4 visit tasks, 3 results');
select is(pg_temp.seen('k'), 'denied ok:0/0', 'R03 the coordinator, with no visit of their own, reads nothing directly');
select is(pg_temp.through('k', array['clA', 'clA2'], array['vA1', 'vA2']), pg_temp.these(array['tA1', 'tA2', 'tA3', 'xA1', 'xA2', 'xA3', 'xA4', 'rA1', 'rA2', 'rA3']),
  'R18 the coordinator gets everything of the agency from the functions: 3 usual tasks, 4 visit tasks, 3 results');
select is(pg_temp.seen('c1'), 'denied ok:3/2',
  'R04 Carer 1 is refused the usual tasks, and sees the 3 tasks of their visit, and their own 2 results');
select is(pg_temp.seen('c2'), 'denied ok:1/1',
  'R05 Carer 2 is refused the usual tasks, and sees the 1 task of their visit, and their own 1 result');
select is(pg_temp.q_as('authenticated', pg_temp.u('c2'),
    format('select (select count(*) from public.visit_tasks where visit_id = %1$L) + '
           '(select count(*) from public.visit_task_results where visit_id = %1$L)', pg_temp.u('vA1'))),
  'ok:0',
  'R06 Carer 2 sees nothing of Carer 1''s visit');
select is(pg_temp.seen('bk'), 'denied ok:0/0',
  'R07 Agency B''s coordinator, with no visit of their own, reads nothing directly');
select is(pg_temp.through('bk', array['clB'], array['vB1']), pg_temp.these(array['tB1', 'xB1', 'rB1']),
  'R19 Agency B''s coordinator gets Agency B''s rows from the functions');
select is(pg_temp.seen('bc'), 'denied ok:1/1', 'R08 Agency B''s carer sees only their own visit''s rows');
select is(pg_temp.q_as('authenticated', pg_temp.u('bk'),
    format('select (select count(*) from public.client_tasks where agency_id = %1$L) + '
           '(select count(*) from public.visit_tasks where agency_id = %1$L) + '
           '(select count(*) from public.visit_task_results where agency_id = %1$L)', pg_temp.u('agencyA'))),
  'error:permission denied for table client_tasks',
  'R09 Agency B''s coordinator cannot even ask for Agency A''s usual tasks');
select is(pg_temp.through('bk', array['clA'], '{}') || ' / ' || pg_temp.through('bk', '{}', array['vA1']),
  'error:You cannot see this client / error:You cannot see this visit',
  'R20 Agency B''s coordinator gets nothing of Agency A from the functions either');
select is(pg_temp.seen('ps'), 'denied ok:0/0', 'R10 platform staff see nothing through the API');
select is(pg_temp.through('ps', array['clA'], '{}') || ' / ' || pg_temp.through('ps', '{}', array['vA1']),
  'error:You are not a member of an agency / error:You are not a member of an agency',
  'R21 platform staff get nothing from the functions');
select is(pg_temp.through('c1', array['clA'], '{}') || ' / ' || pg_temp.through('c1', '{}', array['vA1']),
  'error:Your role cannot see this / error:Your role cannot see this',
  'R22 a carer gets nothing from the functions, not even their own visit');
select is(
  (select string_agg(t, ', ') from pg_temp.the_tables() t
    where pg_temp.q_as('anon', null, format('select count(*)::text from public.%I', t))
          <> 'error:permission denied for table ' || t),
  null,
  'R11 anon cannot read any of them');

do $$
begin
  perform pg_temp.do_as('m', format('select public.deactivate_member(%L)', pg_temp.mid('c1')));
end $$;

select is(pg_temp.seen('c1'), 'denied ok:0/0', 'R12 the deactivated Carer 1 sees nothing');
select is(pg_temp.seen('k'), 'denied ok:0/0', 'R13 the coordinator reads none of the deactivated carer''s results directly');
select is(pg_temp.through('k', array['clA', 'clA2'], array['vA1', 'vA2']), pg_temp.these(array['tA1', 'tA2', 'tA3', 'xA1', 'xA2', 'xA3', 'xA4', 'rA1', 'rA2', 'rA3']),
  'R23 the coordinator still gets the deactivated carer''s tasks and results from the functions');

do $$
begin
  perform pg_temp.do_as('m', format('select public.reactivate_member(%L)', pg_temp.mid('c1')));
end $$;

select is(pg_temp.seen('c1'), 'denied ok:3/2', 'R14 after reactivation Carer 1 sees their rows again');

do $$
begin
  perform pg_temp.do_as('m', format('select public.deactivate_member(%L)', pg_temp.mid('k')));
end $$;

select is(pg_temp.seen('k'), 'denied ok:0/0', 'R15 the deactivated coordinator sees nothing');
select is(pg_temp.through('k', array['clA'], '{}') || ' / ' || pg_temp.through('k', '{}', array['vA1']),
  'error:Your access changed while this request was running / error:Your access changed while this request was running',
  'R24 the deactivated coordinator gets nothing from the functions');

select * from finish();
rollback;
