-- change_member_role refuses to run outside READ COMMITTED. The isolation
-- level is fixed when the transaction starts, so this needs its own file.
begin transaction isolation level repeatable read;
create extension if not exists pgtap with schema extensions;
select plan(1);

-- A signed-in caller (fake id; no data needed: the check runs first).
do $$
begin
  perform set_config('request.jwt.claims',
    json_build_object('sub', 'f0f0f0f0-0000-4000-8000-000000000002', 'role', 'authenticated')::text, true);
end $$;

select throws_ok(
  $$select public.change_member_role('00000000-0000-4000-8000-000000000000'::uuid, 'coordinator')$$,
  'P0001', 'Changes to the staff tree must run under READ COMMITTED, not repeatable read',
  '01 change_member_role refuses to run under REPEATABLE READ');

select * from finish();
rollback;
