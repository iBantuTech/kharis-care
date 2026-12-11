-- The platform-staff guard (migration 16, rule S9) refuses to run outside
-- READ COMMITTED on the writes it must check itself: a change of a
-- membership's login, and any platform-staff write. (Membership inserts are
-- refused at commit by the structure check, tested in isolation_level_test.)
-- The isolation level is fixed when the transaction starts, so these need
-- their own file. Fake data only. Everything rolls back.
begin transaction isolation level repeatable read;
create extension if not exists pgtap with schema extensions;
select plan(2);

-- One agency with an owner, and one plain login. The deferred structure
-- check is queued by create_owner but never forced here.
insert into auth.users (id, email) values
  ('e1e1e1e1-0000-4000-8000-000000000001', 'psiso.owner@test.local'),
  ('e1e1e1e1-0000-4000-8000-000000000002', 'psiso.plain@test.local');
insert into public.agencies (id, name, country_code, time_zone) values
  ('e1e1e1e1-0000-4000-8000-00000000000a', 'Agency PS Iso', 'GB', 'Europe/London');
do $$
begin
  perform private.create_owner('e1e1e1e1-0000-4000-8000-00000000000a',
                               'e1e1e1e1-0000-4000-8000-000000000001', 'PS Iso Owner');
end $$;

select throws_ok(
  $$update public.memberships set user_id = 'e1e1e1e1-0000-4000-8000-000000000002'
     where user_id = 'e1e1e1e1-0000-4000-8000-000000000001'$$,
  'P0001', 'This request must run under READ COMMITTED, not repeatable read',
  '01 changing a membership''s login refuses to run under REPEATABLE READ');

select throws_ok(
  $$insert into private.platform_staff (user_id) values ('e1e1e1e1-0000-4000-8000-000000000002')$$,
  'P0001', 'This request must run under READ COMMITTED, not repeatable read',
  '02 a platform-staff write refuses to run under REPEATABLE READ');

select * from finish();
rollback;
