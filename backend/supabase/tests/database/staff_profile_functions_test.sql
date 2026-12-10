-- Task 7: the staff profile functions (migration 15): update_staff_phone and
-- update_staff_hours, their refusals, their events and their grants.
-- Rules: backend/docs/staff-profiles.md. Fake data only (Ofcom drama numbers,
-- @test.local). Everything rolls back.
begin;
create extension if not exists pgtap with schema extensions;
select plan(57);

-- ===== Temporary helpers (they disappear when the test ends) =====
-- Fake, deterministic ids from a short name.
create function pg_temp.u(n text) returns uuid language sql immutable as $$
  select md5('kharis-spf-' || n)::uuid
$$;

-- Membership id of a fake user.
create function pg_temp.mid(n text) returns uuid language sql stable as $$
  select m.id from public.memberships m where m.user_id = pg_temp.u(n)
$$;

-- Run a query as a role and user (null user: no sub claim), then run the
-- commit-time checks at once, so a broken rule shows up here as an error.
-- Returns 'ok:<first value>' or 'error:<message>'.
create function pg_temp.run_as(r text, uid uuid, q text) returns text
language plpgsql as $$
declare v text; msg text;
begin
  perform set_config('request.jwt.claims',
    case when uid is null then json_build_object('role', r)::text
         else json_build_object('sub', uid, 'role', r)::text end, true);
  begin
    execute 'set local role ' || quote_ident(r);
    execute q into v;
    set constraints all immediate;
    set constraints all deferred;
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

-- The two calls, as query text.
create function pg_temp.phq(target uuid, phone text) returns text language sql immutable as $$
  select format('select ''done'' from public.update_staff_phone(%L::uuid, %L)', target, phone)
$$;
create function pg_temp.hrq(target uuid, contracted numeric, lim numeric)
returns text language sql immutable as $$
  select format('select ''done'' from public.update_staff_hours(%L::uuid, %L::numeric, %L::numeric)',
                target, contracted, lim)
$$;

-- Every audit event written after a given id, oldest first.
create function pg_temp.ev(since bigint) returns jsonb language sql stable as $$
  select coalesce(jsonb_agg(jsonb_build_object(
           'source', e.source, 'actor', e.actor_membership_id, 'action', e.action,
           'subject_type', e.subject_type, 'subject_id', e.subject_id,
           'details', e.details) order by e.id), '[]'::jsonb)
    from public.audit_events e where e.id > since
$$;

-- One expected event, in the same shape as ev().
create function pg_temp.e(actor uuid, act text, sid uuid, det jsonb)
returns jsonb language sql immutable as $$
  select jsonb_build_object('source', 'app', 'actor', actor, 'action', act,
                            'subject_type', 'staff_profile', 'subject_id', sid, 'details', det)
$$;
-- The expected phone and hours events.
create function pg_temp.ph(actor text, target text, by_self boolean, cleared boolean)
returns jsonb language sql stable as $$
  select pg_temp.e(pg_temp.mid(actor), 'staff_profile.phone_updated', pg_temp.mid(target),
                   jsonb_build_object('by_self', by_self, 'cleared', cleared))
$$;
create function pg_temp.hr(actor text, target text, fields text[])
returns jsonb language sql stable as $$
  select pg_temp.e(pg_temp.mid(actor), 'staff_profile.hours_updated', pg_temp.mid(target),
                   jsonb_build_object('fields', to_jsonb(fields)))
$$;

-- What each call returned and which events it wrote.
create temp table runs (label text primary key, result text, events jsonb);

-- Note the newest event, run the call, store its result and the new events.
create function pg_temp.act(label text, r text, uid uuid, q text) returns void
language plpgsql as $$
declare v_mark bigint; v_res text;
begin
  select coalesce(max(e.id), 0) into v_mark from public.audit_events e;
  v_res := pg_temp.run_as(r, uid, q);
  insert into pg_temp.runs values (label, v_res, pg_temp.ev(v_mark));
end $$;

-- The same, as a signed-in actor.
create function pg_temp.act_as(label text, actor text, q text) returns void
language sql as $$
  select pg_temp.act(label, 'authenticated', pg_temp.u(actor), q)
$$;

-- Store a fact about the data at this moment (as postgres), for a later check.
create function pg_temp.snap(label text, q text) returns void
language plpgsql as $$
declare v text;
begin
  execute q into v;
  insert into pg_temp.runs values (label, v, null);
end $$;

-- A stored run, and the expected one, as {result, events}.
create function pg_temp.got(label text) returns jsonb language sql stable as $$
  select jsonb_build_object('result', r.result, 'events', r.events)
    from pg_temp.runs r where r.label = got.label
$$;
create function pg_temp.want(events jsonb) returns jsonb language sql immutable as $$
  select jsonb_build_object('result', 'ok:done', 'events', events)
$$;
-- A refused call: this message, and no event.
create function pg_temp.refused(msg text) returns jsonb language sql immutable as $$
  select jsonb_build_object('result', 'error:' || msg, 'events', '[]'::jsonb)
$$;
-- A stored snapshot value.
create function pg_temp.val(label text) returns text language sql stable as $$
  select r.result from pg_temp.runs r where r.label = val.label
$$;

-- ===== Fake data =====
-- Agency A: owner a manages admin p and managers b, c and ad (deactivated).
--   b manages coordinators b1, b2 and bd (deactivated, with a profile).
--   b1 manages carers b1k and b1j; b2 manages carer b2k.
--   c manages coordinator c1; c1 manages carer c1k.
-- Agency X: owner x manages coordinator x1.
-- nomember has a login but no membership.
insert into auth.users (id, email)
select pg_temp.u(n), n || '@test.local'
  from unnest(array['a', 'p', 'b', 'c', 'ad', 'b1', 'b2', 'bd', 'b1k', 'b1j', 'b2k',
                    'c1', 'c1k', 'x', 'x1', 'nomember']) n;

insert into public.agencies (id, name, country_code, time_zone) values
  (pg_temp.u('agencyA'), 'Agency A', 'GB', 'Europe/London'),
  (pg_temp.u('agencyX'), 'Agency X', 'GB', 'Europe/London');

do $$
begin
  perform private.create_owner(pg_temp.u('agencyA'), pg_temp.u('a'), 'A');
  perform pg_temp.add_as('a', 'p', 'admin', 'P');
  perform pg_temp.add_as('a', 'b', 'registered_manager', 'B');
  perform pg_temp.add_as('a', 'c', 'registered_manager', 'C');
  perform pg_temp.add_as('a', 'ad', 'registered_manager', 'AD');
  perform pg_temp.add_as('b', 'b1', 'coordinator', 'B1');
  perform pg_temp.add_as('b', 'b2', 'coordinator', 'B2');
  perform pg_temp.add_as('b', 'bd', 'coordinator', 'BD');
  perform pg_temp.add_as('b1', 'b1k', 'carer', 'B1K');
  perform pg_temp.add_as('b1', 'b1j', 'carer', 'B1J');
  perform pg_temp.add_as('b2', 'b2k', 'carer', 'B2K');
  perform pg_temp.add_as('c', 'c1', 'coordinator', 'C1');
  perform pg_temp.add_as('c1', 'c1k', 'carer', 'C1K');
  perform private.create_owner(pg_temp.u('agencyX'), pg_temp.u('x'), 'X');
  perform pg_temp.add_as('x', 'x1', 'coordinator', 'X1');
end $$;

-- Operator path: bd has a profile; bd and ad are deactivated (no reports, no clients).
insert into public.staff_profiles
  (membership_id, agency_id, phone, contracted_hours_per_week, weekly_hour_limit)
values (pg_temp.mid('bd'), pg_temp.u('agencyA'), '+44 7700 900555', 30, 40);
update public.memberships set status = 'deactivated', deactivated_at = now()
 where user_id in (pg_temp.u('bd'), pg_temp.u('ad'));

-- Run every pending deferred check once now, so the calls below start clean.
set constraints all immediate;
set constraints all deferred;

-- ===== The calls, in order (each stores its result and its events) =====
do $$
begin
  -- update_staff_phone
  perform pg_temp.act_as('N01', 'b1k', pg_temp.phq(pg_temp.mid('b1k'), '  +44 7700 900123  '));
  perform pg_temp.snap('N02', format(
    'select s.phone from public.staff_profiles s where s.membership_id = %L', pg_temp.mid('b1k')));
  perform pg_temp.act_as('N03', 'b1k', pg_temp.phq(pg_temp.mid('b1k'), '+44 7700 900123'));
  perform pg_temp.act_as('N04', 'b1k', pg_temp.phq(pg_temp.mid('b1k'), '   '));
  perform pg_temp.snap('N05', format(
    'select (s.phone is null)::text from public.staff_profiles s where s.membership_id = %L',
    pg_temp.mid('b1k')));
  perform pg_temp.act_as('N06', 'b1k', pg_temp.phq(pg_temp.mid('b1j'), '+44 7700 900124'));
  perform pg_temp.act_as('N07', 'b1', pg_temp.phq(pg_temp.mid('b1'), '+44 7700 900125'));
  perform pg_temp.act_as('N08', 'b1', pg_temp.phq(pg_temp.mid('b1j'), '+44 7700 900126'));
  perform pg_temp.act_as('N09', 'b1', pg_temp.phq(pg_temp.mid('b2k'), '+44 7700 900127'));
  perform pg_temp.act_as('N10', 'b', pg_temp.phq(pg_temp.mid('b2k'), '+44 7700 900128'));
  perform pg_temp.act_as('N11', 'b', pg_temp.phq(pg_temp.mid('c1k'), '+44 7700 900129'));
  perform pg_temp.act_as('N12', 'b1', pg_temp.phq(pg_temp.mid('b'), '+44 7700 900130'));
  perform pg_temp.act_as('N13', 'b', pg_temp.phq(pg_temp.mid('bd'), '+44 7700 900131'));
  perform pg_temp.act_as('N14', 'b', pg_temp.phq(pg_temp.mid('x1'), '+44 7700 900132'));
  perform pg_temp.act_as('N15', 'b', pg_temp.phq(pg_temp.mid('b1j'), 'call me'));
  perform pg_temp.act_as('N16', 'b', pg_temp.phq(pg_temp.mid('b1j'), '770 090'));
  perform pg_temp.act_as('N17', 'bd', pg_temp.phq(pg_temp.mid('bd'), '+44 7700 900133'));
  perform pg_temp.act_as('N18', 'nomember', pg_temp.phq(pg_temp.mid('b1k'), '+44 7700 900134'));
  perform pg_temp.act_as('N19', 'c', pg_temp.phq(pg_temp.mid('c1'), null));
  perform pg_temp.snap('N20', format(
    'select count(*)::text from public.staff_profiles s where s.membership_id = %L', pg_temp.mid('c1')));
  perform pg_temp.act('N21', 'anon', null, pg_temp.phq(pg_temp.mid('b1k'), '+44 7700 900135'));

  -- update_staff_hours
  perform pg_temp.act_as('H01', 'c', pg_temp.hrq(pg_temp.mid('c1k'), 20, 30));
  perform pg_temp.snap('H02', format(
    $q$select s.contracted_hours_per_week::text || '|' || s.weekly_hour_limit::text
         from public.staff_profiles s where s.membership_id = %L$q$, pg_temp.mid('c1k')));
  perform pg_temp.act_as('H03', 'c', pg_temp.hrq(pg_temp.mid('c1k'), 20, 40));
  perform pg_temp.act_as('H04', 'c', pg_temp.hrq(pg_temp.mid('c1k'), 20.04, 40));
  perform pg_temp.act_as('H05', 'c', pg_temp.hrq(pg_temp.mid('c1k'), null, null));
  perform pg_temp.snap('H06', format(
    $q$select (s.contracted_hours_per_week is null and s.weekly_hour_limit is null)::text
         from public.staff_profiles s where s.membership_id = %L$q$, pg_temp.mid('c1k')));
  perform pg_temp.act_as('H07', 'b', pg_temp.hrq(pg_temp.mid('b2'), null, null));
  perform pg_temp.snap('H08', format(
    'select count(*)::text from public.staff_profiles s where s.membership_id = %L', pg_temp.mid('b2')));
  perform pg_temp.act_as('H09', 'b', pg_temp.hrq(pg_temp.mid('b1k'), 25, 35));
  perform pg_temp.act_as('H10', 'a', pg_temp.hrq(pg_temp.mid('b1'), 37.5, 48));
  perform pg_temp.act_as('H11', 'p', pg_temp.hrq(pg_temp.mid('b1'), 30, 40));
  perform pg_temp.act_as('H12', 'b', pg_temp.hrq(pg_temp.mid('c1'), 30, 40));
  perform pg_temp.act_as('H13', 'b', pg_temp.hrq(pg_temp.mid('a'), 30, 40));
  perform pg_temp.act_as('H14', 'b1', pg_temp.hrq(pg_temp.mid('b1k'), 30, 40));
  perform pg_temp.act_as('H15', 'b1k', pg_temp.hrq(pg_temp.mid('b1k'), 30, 40));
  perform pg_temp.act_as('H16', 'b', pg_temp.hrq(pg_temp.mid('b'), 30, 40));
  perform pg_temp.act_as('H17', 'p', pg_temp.hrq(pg_temp.mid('p'), 30, 40));
  perform pg_temp.act_as('H18', 'a', pg_temp.hrq(pg_temp.mid('a'), 40, 50));
  perform pg_temp.act_as('H19', 'a', pg_temp.hrq(pg_temp.mid('a'), null, null));
  perform pg_temp.act_as('H20', 'b', pg_temp.hrq(pg_temp.mid('bd'), 30, 40));
  perform pg_temp.act_as('H21', 'b', pg_temp.hrq(pg_temp.mid('x1'), 30, 40));
  perform pg_temp.act_as('H22', 'b', pg_temp.hrq(pg_temp.mid('b1k'), -1, 40));
  perform pg_temp.act_as('H23', 'b', pg_temp.hrq(pg_temp.mid('b1k'), 168.5, 40));
  perform pg_temp.act_as('H24', 'b', pg_temp.hrq(pg_temp.mid('b1k'), 30, 0));
  perform pg_temp.act_as('H25', 'b', pg_temp.hrq(pg_temp.mid('b1k'), 30, 169));
  perform pg_temp.act_as('H26', 'ad', pg_temp.hrq(pg_temp.mid('b1k'), 30, 40));
  perform pg_temp.act_as('H27', 'nomember', pg_temp.hrq(pg_temp.mid('b1k'), 30, 40));
  perform pg_temp.act('H28', 'anon', null, pg_temp.hrq(pg_temp.mid('b1k'), 30, 40));

  -- The deactivated member's profile after the refused calls.
  perform pg_temp.snap('D02', format(
    $q$select s.phone || '|' || s.contracted_hours_per_week::text || '|' || s.weekly_hour_limit::text
         from public.staff_profiles s where s.membership_id = %L$q$, pg_temp.mid('bd')));
end $$;

-- ===== N01-N21: update_staff_phone =====
select is(pg_temp.got('N01'), pg_temp.want(jsonb_build_array(pg_temp.ph('b1k', 'b1k', true, false))),
  'N01 a carer sets their own phone; the row is created; by_self true, cleared false');
select is(pg_temp.val('N02'), '+44 7700 900123',
  'N02 the phone is saved with the spaces at either end trimmed');
select is(pg_temp.got('N03'), pg_temp.want('[]'),
  'N03 the same number again changes nothing and writes no event');
select is(pg_temp.got('N04'), pg_temp.want(jsonb_build_array(pg_temp.ph('b1k', 'b1k', true, true))),
  'N04 a carer clears their own phone with a blank; cleared true');
select is(pg_temp.val('N05'), 'true',
  'N05 the cleared profile stays, with an empty phone');
select is(pg_temp.got('N06'), pg_temp.refused('You cannot change this member'),
  'N06 a carer cannot set a colleague''s phone');
select is(pg_temp.got('N07'), pg_temp.want(jsonb_build_array(pg_temp.ph('b1', 'b1', true, false))),
  'N07 a coordinator sets their own phone (the locked self path)');
select is(pg_temp.got('N08'), pg_temp.want(jsonb_build_array(pg_temp.ph('b1', 'b1j', false, false))),
  'N08 a coordinator sets the phone of a carer below them; by_self false');
select is(pg_temp.got('N09'), pg_temp.refused('You cannot change this member'),
  'N09 a coordinator cannot set the phone of a sibling coordinator''s carer');
select is(pg_temp.got('N10'), pg_temp.want(jsonb_build_array(pg_temp.ph('b', 'b2k', false, false))),
  'N10 a manager sets the phone of anyone below them, two levels down');
select is(pg_temp.got('N11'), pg_temp.refused('You cannot change this member'),
  'N11 a manager cannot set the phone of someone in a sibling branch');
select is(pg_temp.got('N12'), pg_temp.refused('You cannot change this member'),
  'N12 a coordinator cannot set the phone of their manager (above them)');
select is(pg_temp.got('N13'), pg_temp.refused('This member is not active'),
  'N13 a deactivated member''s phone cannot be changed');
select is(pg_temp.got('N14'), pg_temp.refused('You cannot change this member'),
  'N14 a member of another agency is refused');
select is(pg_temp.got('N15'),
  pg_temp.refused('A phone number must be 7 to 20 characters of digits, spaces, +, ( ) and -, with at least 7 digits'),
  'N15 a phone with letters is refused');
select is(pg_temp.got('N16'),
  pg_temp.refused('A phone number must be 7 to 20 characters of digits, spaces, +, ( ) and -, with at least 7 digits'),
  'N16 a phone with fewer than 7 digits is refused');
select is(pg_temp.got('N17'), pg_temp.refused('Your access changed while this request was running'),
  'N17 a deactivated (stale) caller gets the stale-access message');
select is(pg_temp.got('N18'), pg_temp.refused('You are not a member of an agency'),
  'N18 a login with no membership is refused');
select is(pg_temp.got('N19'), pg_temp.want('[]'),
  'N19 clearing a phone that was never recorded writes no event');
select is(pg_temp.val('N20'), '0',
  'N20 ... and creates no profile row');
select ok(pg_temp.got('N21')->>'result' like 'error:permission denied%'
          and pg_temp.got('N21')->'events' = '[]'::jsonb,
  'N21 anon cannot call update_staff_phone');

-- ===== H01-H28: update_staff_hours =====
select is(pg_temp.got('H01'), pg_temp.want(jsonb_build_array(
    pg_temp.hr('c', 'c1k', array['contracted_hours_per_week', 'weekly_hour_limit']))),
  'H01 a manager sets hours for a carer two levels below; the row is created; both fields listed');
select is(pg_temp.val('H02'), '20.0|30.0',
  'H02 the hours are stored');
select is(pg_temp.got('H03'), pg_temp.want(jsonb_build_array(
    pg_temp.hr('c', 'c1k', array['weekly_hour_limit']))),
  'H03 only the changed column is listed');
select is(pg_temp.got('H04'), pg_temp.want('[]'),
  'H04 a value equal once stored (20.04 is 20.0) changes nothing and writes no event');
select is(pg_temp.got('H05'), pg_temp.want(jsonb_build_array(
    pg_temp.hr('c', 'c1k', array['contracted_hours_per_week', 'weekly_hour_limit']))),
  'H05 null and null clear both values together');
select is(pg_temp.val('H06'), 'true',
  'H06 ... and the profile stays, with both values empty');
select is(pg_temp.got('H07'), pg_temp.want('[]'),
  'H07 clearing hours that were never recorded writes no event');
select is(pg_temp.val('H08'), '0',
  'H08 ... and creates no profile row');
select is(pg_temp.got('H09'), pg_temp.want(jsonb_build_array(
    pg_temp.hr('b', 'b1k', array['contracted_hours_per_week', 'weekly_hour_limit']))),
  'H09 a manager sets hours for a carer in their branch (the row already held a phone)');
select is(pg_temp.got('H10'), pg_temp.want(jsonb_build_array(
    pg_temp.hr('a', 'b1', array['contracted_hours_per_week', 'weekly_hour_limit']))),
  'H10 the owner sets hours for a coordinator');
select is(pg_temp.got('H11'), pg_temp.refused('You cannot change this member'),
  'H11 an admin cannot set hours for someone outside their own chain');
select is(pg_temp.got('H12'), pg_temp.refused('You cannot change this member'),
  'H12 a manager cannot set hours in a sibling manager''s branch');
select is(pg_temp.got('H13'), pg_temp.refused('You cannot change this member'),
  'H13 a manager cannot set hours for someone above them');
select is(pg_temp.got('H14'), pg_temp.refused('Your role cannot set hours'),
  'H14 a coordinator cannot set hours, even for their own carer');
select is(pg_temp.got('H15'), pg_temp.refused('Your role cannot set hours'),
  'H15 a carer cannot set hours');
select is(pg_temp.got('H16'), pg_temp.refused('You cannot set your own hours'),
  'H16 a manager cannot set their own hours');
select is(pg_temp.got('H17'), pg_temp.refused('You cannot set your own hours'),
  'H17 an admin under the owner cannot set their own hours');
select is(pg_temp.got('H18'), pg_temp.want(jsonb_build_array(
    pg_temp.hr('a', 'a', array['contracted_hours_per_week', 'weekly_hour_limit']))),
  'H18 the owner alone can set their own hours (actor and subject are the same)');
select is(pg_temp.got('H19'), pg_temp.want(jsonb_build_array(
    pg_temp.hr('a', 'a', array['contracted_hours_per_week', 'weekly_hour_limit']))),
  'H19 the owner can clear their own hours');
select is(pg_temp.got('H20'), pg_temp.refused('This member is not active'),
  'H20 a deactivated member''s hours cannot be changed');
select is(pg_temp.got('H21'), pg_temp.refused('You cannot change this member'),
  'H21 a member of another agency is refused');
select is(pg_temp.got('H22'), pg_temp.refused('Contracted hours must be between 0 and 168'),
  'H22 contracted hours below 0 are refused');
select is(pg_temp.got('H23'), pg_temp.refused('Contracted hours must be between 0 and 168'),
  'H23 contracted hours above 168 are refused');
select is(pg_temp.got('H24'), pg_temp.refused('The weekly hour limit must be more than 0 and at most 168'),
  'H24 a weekly hour limit of 0 is refused');
select is(pg_temp.got('H25'), pg_temp.refused('The weekly hour limit must be more than 0 and at most 168'),
  'H25 a weekly hour limit above 168 is refused');
select is(pg_temp.got('H26'), pg_temp.refused('Your access changed while this request was running'),
  'H26 a deactivated (stale) manager gets the stale-access message');
select is(pg_temp.got('H27'), pg_temp.refused('You are not a member of an agency'),
  'H27 a login with no membership is refused');
select ok(pg_temp.got('H28')->>'result' like 'error:permission denied%'
          and pg_temp.got('H28')->'events' = '[]'::jsonb,
  'H28 anon cannot call update_staff_hours');

-- ===== D01-D02: a deactivated member's profile =====
select is(pg_temp.run_as('authenticated', pg_temp.u('b'),
    format('select count(*)::text from public.staff_profiles where membership_id = %L', pg_temp.mid('bd'))),
  'ok:1',
  'D01 a deactivated member''s profile stays and is still readable by their manager');
select is(pg_temp.val('D02'), '+44 7700 900555|30.0|40.0',
  'D02 ... and the refused calls left it unchanged');

-- ===== K01-K04: the catalogue (every staff_profile event of this file's agencies) =====
select is((
  select coalesce(string_agg(x.action || ':' || x.keys, '; '), '')
    from (select e.action,
                 coalesce((select string_agg(k, ',' order by k collate "C")
                             from jsonb_object_keys(e.details) k), '') as keys
            from public.audit_events e
           where e.agency_id in (pg_temp.u('agencyA'), pg_temp.u('agencyX'))
             and e.subject_type = 'staff_profile') x
   where (x.action, x.keys) not in (values
     ('staff_profile.phone_updated', 'by_self,cleared'),
     ('staff_profile.hours_updated', 'fields'))),
  '', 'K01 every staff_profile event has exactly the details keys its catalogue row lists');
select is((
  select string_agg(distinct e.action collate "C", ',' order by e.action collate "C")
    from public.audit_events e
   where e.agency_id in (pg_temp.u('agencyA'), pg_temp.u('agencyX'))
     and e.subject_type = 'staff_profile'),
  'staff_profile.hours_updated,staff_profile.phone_updated',
  'K02 both staff_profile actions were written');
select is((
  select count(*)::int from public.audit_events e
   where e.agency_id in (pg_temp.u('agencyA'), pg_temp.u('agencyX'))
     and e.subject_type = 'staff_profile'
     and e.details::text ~ '[0-9]'), 0,
  'K03 no staff_profile event holds a digit, so never a phone number or an hours value');
select is((
  select count(*)::int
    from public.audit_events e
   cross join lateral jsonb_array_elements_text(e.details->'fields') f
   where e.agency_id = pg_temp.u('agencyA') and e.action = 'staff_profile.hours_updated'
     and f not in ('contracted_hours_per_week', 'weekly_hour_limit')), 0,
  'K04 staff_profile.hours_updated lists only column codes');

-- ===== G01-G02: grants =====
select ok(not has_function_privilege('anon', 'public.update_staff_phone(uuid, text)', 'execute')
      and not has_function_privilege('anon', 'public.update_staff_hours(uuid, numeric, numeric)', 'execute'),
  'G01 anon cannot execute either staff profile function');
select ok(has_function_privilege('authenticated', 'public.update_staff_phone(uuid, text)', 'execute')
      and has_function_privilege('authenticated', 'public.update_staff_hours(uuid, numeric, numeric)', 'execute'),
  'G02 signed-in users can execute both staff profile functions');

select * from finish();
rollback;
