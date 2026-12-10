-- Member changes refuse to run outside READ COMMITTED. The isolation level is
-- fixed when the transaction starts, so these need their own file.
begin transaction isolation level repeatable read;
create extension if not exists pgtap with schema extensions;
select plan(4);

-- A signed-in caller (fake id; no data needed: the check runs first).
do $$
begin
  perform set_config('request.jwt.claims',
    json_build_object('sub', 'f0f0f0f0-0000-4000-8000-000000000001', 'role', 'authenticated')::text, true);
end $$;

select throws_ok(
  $$select public.rename_member('00000000-0000-4000-8000-000000000000'::uuid, 'x')$$,
  'P0001', 'Changes to the staff tree must run under READ COMMITTED, not repeatable read',
  '01 rename_member refuses to run under REPEATABLE READ');
select throws_ok(
  $$select public.deactivate_member('00000000-0000-4000-8000-000000000000'::uuid)$$,
  'P0001', 'Changes to the staff tree must run under READ COMMITTED, not repeatable read',
  '02 deactivate_member refuses to run under REPEATABLE READ');
select throws_ok(
  $$select public.reactivate_member('00000000-0000-4000-8000-000000000000'::uuid)$$,
  'P0001', 'Changes to the staff tree must run under READ COMMITTED, not repeatable read',
  '03 reactivate_member refuses to run under REPEATABLE READ');
select throws_ok(
  $$select public.reassign_member('00000000-0000-4000-8000-000000000000'::uuid,
                                  '00000000-0000-4000-8000-000000000000'::uuid)$$,
  'P0001', 'Changes to the staff tree must run under READ COMMITTED, not repeatable read',
  '04 reassign_member refuses to run under REPEATABLE READ');

select * from finish();
rollback;
