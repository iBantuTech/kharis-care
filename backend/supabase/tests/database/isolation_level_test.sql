-- Operator tools and staff-tree changes refuse to run outside READ COMMITTED.
-- The isolation level is fixed when the transaction starts, so these need
-- their own file.
begin transaction isolation level repeatable read;
create extension if not exists pgtap with schema extensions;
select plan(2);

select throws_ok(
  $$select private.contain_agency('00000000-0000-4000-8000-000000000000'::uuid)$$,
  'P0001', 'contain_agency must run under READ COMMITTED, not repeatable read',
  '01 containment refuses to run under REPEATABLE READ');

-- A privileged write to the tree queues the deferred structure check; forcing
-- it to run now must refuse REPEATABLE READ.
insert into auth.users (id, email) values
  ('e0e0e0e0-0000-4000-8000-000000000001', 'iso.owner@test.local');
insert into public.agencies (id, name, country_code, time_zone) values
  ('eeeeeeee-0000-4000-8000-00000000000e', 'Agency Iso', 'GB', 'Europe/London');
do $$
begin
  perform private.create_owner('eeeeeeee-0000-4000-8000-00000000000e',
                               'e0e0e0e0-0000-4000-8000-000000000001', 'Iso Owner');
end $$;

select throws_ok(
  'set constraints all immediate',
  'P0001', 'Changes to the staff tree must run under READ COMMITTED, not repeatable read',
  '02 staff tree changes refuse to run under REPEATABLE READ');

select * from finish();
rollback;
