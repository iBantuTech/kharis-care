-- contain_agency must refuse to run outside READ COMMITTED. The isolation
-- level is fixed when the transaction starts, so this needs its own file.
begin transaction isolation level repeatable read;
create extension if not exists pgtap with schema extensions;
select plan(1);

select throws_ok(
  $$select private.contain_agency('00000000-0000-4000-8000-000000000000'::uuid)$$,
  'P0001', 'contain_agency must run under READ COMMITTED, not repeatable read',
  '01 containment refuses to run under REPEATABLE READ');

select * from finish();
rollback;
