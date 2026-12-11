-- Client changes refuse to run outside READ COMMITTED, with the generic
-- message from migration 16. The isolation level is fixed when the
-- transaction starts, so this needs its own file.
begin transaction isolation level repeatable read;
create extension if not exists pgtap with schema extensions;
select plan(1);

-- A signed-in caller (fake id; no data needed: the check runs before any read).
do $$
begin
  perform set_config('request.jwt.claims',
    json_build_object('sub', 'f0f0f0f0-0000-4000-8000-000000000003', 'role', 'authenticated')::text, true);
end $$;

select throws_ok(
  $$select public.set_client_status('00000000-0000-4000-8000-000000000000'::uuid, 'active')$$,
  'P0001', 'This request must run under READ COMMITTED, not repeatable read',
  '01 set_client_status refuses to run under REPEATABLE READ');

select * from finish();
rollback;
