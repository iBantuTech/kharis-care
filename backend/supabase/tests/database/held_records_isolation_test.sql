-- The held record functions (migrations 20 and 21) refuse to run outside READ
-- COMMITTED. The isolation level is fixed when the transaction starts, so
-- these need their own file.
begin transaction isolation level repeatable read;
create extension if not exists pgtap with schema extensions;
select plan(3);

-- A signed-in caller (fake id; no data needed: the check runs before any read).
do $$
begin
  perform set_config('request.jwt.claims',
    json_build_object('sub', 'f0f0f0f0-0000-4000-8000-000000000004', 'role', 'authenticated')::text, true);
end $$;

select throws_ok(
  $$select public.submit_probe_note('00000000-0000-4000-8000-000000000000'::uuid,
                                    '00000000-0000-4000-8000-000000000000'::uuid,
                                    '00000000-0000-4000-8000-000000000000'::uuid,
                                    'x', null, now())$$,
  'P0001', 'This request must run under READ COMMITTED, not repeatable read',
  '01 submit_probe_note refuses to run under REPEATABLE READ');
select throws_ok(
  $$select public.accept_held_record('00000000-0000-4000-8000-000000000000'::uuid)$$,
  'P0001', 'This request must run under READ COMMITTED, not repeatable read',
  '02 accept_held_record refuses to run under REPEATABLE READ');
select throws_ok(
  $$select public.dismiss_held_record('00000000-0000-4000-8000-000000000000'::uuid, 'other')$$,
  'P0001', 'This request must run under READ COMMITTED, not repeatable read',
  '03 dismiss_held_record refuses to run under REPEATABLE READ');

select * from finish();
rollback;
