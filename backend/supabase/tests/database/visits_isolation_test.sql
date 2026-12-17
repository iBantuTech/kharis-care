-- The visit functions refuse to run outside READ COMMITTED, with the generic
-- message from migration 16. The isolation level is fixed when the
-- transaction starts, so this needs its own file.
begin transaction isolation level repeatable read;
create extension if not exists pgtap with schema extensions;
select plan(2);

-- A signed-in caller (fake id; no data needed: the check runs before any read).
do $$
begin
  perform set_config('request.jwt.claims',
    json_build_object('sub', 'f0f0f0f0-0000-4000-8000-000000000016', 'role', 'authenticated')::text, true);
end $$;

-- Valid details, so the call reaches the isolation check.
select throws_ok(
  $$select public.add_visit('00000000-0000-4000-8000-000000000001'::uuid,
                            '00000000-0000-4000-8000-000000000002'::uuid,
                            '2027-02-01 09:00+00', '2027-02-01 10:00+00')$$,
  'P0001', 'This request must run under READ COMMITTED, not repeatable read',
  '01 add_visit refuses to run under REPEATABLE READ');

select throws_ok(
  $$select public.cancel_visit('00000000-0000-4000-8000-000000000003'::uuid, 'other')$$,
  'P0001', 'This request must run under READ COMMITTED, not repeatable read',
  '02 cancel_visit refuses to run under REPEATABLE READ');

select * from finish();
rollback;
