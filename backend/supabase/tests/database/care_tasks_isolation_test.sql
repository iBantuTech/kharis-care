-- Task 18: the care task functions and the upload door for task results refuse
-- to run outside READ COMMITTED, with the generic message from migration 16.
-- The isolation level is fixed when the transaction starts, so this needs its
-- own file. add_visit and cancel_visit: visits_isolation_test.sql.
begin transaction isolation level repeatable read;
create extension if not exists pgtap with schema extensions;
select plan(5);

-- A signed-in caller (fake id; no data needed: the check runs before any read).
do $$
begin
  perform set_config('request.jwt.claims',
    json_build_object('sub', 'f0f0f0f0-0000-4000-8000-000000000031', 'role', 'authenticated')::text, true);
end $$;

select throws_ok(
  $$select public.add_client_task('00000000-0000-4000-8000-000000000001', 'Make tea', 'eating_drinking', 0)$$,
  'P0001', 'This request must run under READ COMMITTED, not repeatable read',
  '01 add_client_task refuses to run under REPEATABLE READ');

select throws_ok(
  $$select public.retire_client_task('00000000-0000-4000-8000-000000000001')$$,
  'P0001', 'This request must run under READ COMMITTED, not repeatable read',
  '02 retire_client_task refuses to run under REPEATABLE READ');

select throws_ok(
  $$select public.add_visit_task('00000000-0000-4000-8000-000000000001', 'Make tea', 'eating_drinking', 0)$$,
  'P0001', 'This request must run under READ COMMITTED, not repeatable read',
  '03 add_visit_task refuses to run under REPEATABLE READ');

select throws_ok(
  $$select public.withdraw_visit_task('00000000-0000-4000-8000-000000000001')$$,
  'P0001', 'This request must run under READ COMMITTED, not repeatable read',
  '04 withdraw_visit_task refuses to run under REPEATABLE READ');

select throws_ok(
  $$select public.submit_task_result(
      '00000000-0000-4000-8000-000000000001', '00000000-0000-4000-8000-000000000002',
      '00000000-0000-4000-8000-000000000003', '00000000-0000-4000-8000-000000000004',
      '00000000-0000-4000-8000-000000000005', 'done', null, null, '2027-01-10 09:00+00')$$,
  'P0001', 'This request must run under READ COMMITTED, not repeatable read',
  '05 submit_task_result refuses to run under REPEATABLE READ');

select * from finish();
rollback;
