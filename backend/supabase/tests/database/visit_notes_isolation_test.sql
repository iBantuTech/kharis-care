-- Task 18b: the upload door for visit notes, and the event door called with
-- its three new values, refuse to run outside READ COMMITTED, with the generic
-- message from migration 16. The isolation level is fixed when the transaction
-- starts, so this needs its own file. The event door called with 10 values:
-- visit_events_isolation_test.sql.
begin transaction isolation level repeatable read;
create extension if not exists pgtap with schema extensions;
select plan(2);

-- A signed-in caller (fake id; no data needed: the check runs before any read).
do $$
begin
  perform set_config('request.jwt.claims',
    json_build_object('sub', 'f0f0f0f0-0000-4000-8000-000000000035', 'role', 'authenticated')::text, true);
end $$;

select throws_ok(
  $$select public.submit_visit_note(
      '00000000-0000-4000-8000-000000000001', '00000000-0000-4000-8000-000000000002',
      '00000000-0000-4000-8000-000000000003', '00000000-0000-4000-8000-000000000004',
      'A fake note', null, '2027-01-10 09:00+00')$$,
  'P0001', 'This request must run under READ COMMITTED, not repeatable read',
  '01 submit_visit_note refuses to run under REPEATABLE READ');

select throws_ok(
  $$select public.submit_visit_event(
      '00000000-0000-4000-8000-000000000001', '00000000-0000-4000-8000-000000000002',
      '00000000-0000-4000-8000-000000000003', '00000000-0000-4000-8000-000000000004',
      'check_in', '2027-01-10 09:00+00', null, null, null, true,
      '00000000-0000-4000-8000-000000000005', 'timed_out', false)$$,
  'P0001', 'This request must run under READ COMMITTED, not repeatable read',
  '02 submit_visit_event called with all 13 values refuses to run under REPEATABLE READ');

select * from finish();
rollback;
