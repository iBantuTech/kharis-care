-- THROWAWAY (Task 11 acceptance): a deliberately failing test to prove the CI
-- check turns red. Never merge this branch.
begin;
create extension if not exists pgtap with schema extensions;
select plan(1);
select ok(false, 'RED01 deliberate failure: CI must turn red');
select * from finish();
rollback;
