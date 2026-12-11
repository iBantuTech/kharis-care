-- Kharis Care migration 16: cleanup of helpers, one message, one guard.
-- Rules: backend/docs/staff-hierarchy.md (platform staff and memberships).
--
-- 1. Drops two helpers from migration 4 that nothing has called since
--    migration 6: private.nearest_active_ancestor and private.move_reports_up.
--    (Checked before writing: no migration, test or live function body calls
--    them. private.move_reports_to stays.)
-- 2. Makes the private.assert_read_committed message generic: client and
--    profile functions raise it too, not only staff-tree changes. The
--    structure trigger (private.check_membership_structure) keeps its own
--    staff-tree message, because it is about the staff tree.
-- 3. A platform-staff login can never also be a member of an agency, in
--    either direction, on every path (the service role, the SQL editor and
--    migrations included), like the staff-tree structure rules.
--
-- The Supabase CLI does not wrap a migration in a transaction, so this file
-- opens and commits its own: it applies all-or-nothing.
begin;

-- 1. Drop the unused helpers. No "if exists": if either is missing, the
--    database is not what we think it is, and the migration should fail.
drop function private.move_reports_up(uuid);
drop function private.nearest_active_ancestor(uuid);

-- 2. The READ COMMITTED guard, same signature, grants and behaviour; only
--    the message is new. It still names the level actually in use.
create or replace function private.assert_read_committed()
returns void language plpgsql stable set search_path = ''
as $$
begin
  if current_setting('transaction_isolation') <> 'read committed' then
    raise exception 'This request must run under READ COMMITTED, not %',
      current_setting('transaction_isolation');
  end if;
end $$;

-- 3. Platform staff are never agency members.
--    Both triggers first take a lock on the login (a key of its own, so it
--    never matches an agency lock), then check the other table. A membership
--    and a platform-staff row for the same login, added at the same time,
--    cannot both pass: the second waits, then sees the first and is refused.
--    On memberships the agency lock (trigger memberships_00_...) is taken
--    first, then this one: the same order every time.
--    That fresh look needs READ COMMITTED on both sides.
--    - Membership inserts: the deferred structure check
--      (memberships_structure) fires on every insert and refuses anything
--      else at commit, so an overlap cannot be committed. The guard does not
--      ask again, so the structure check's own message stays as it is.
--    - Membership updates of user_id: the structure check does not fire for
--      that column, so the guard asks for READ COMMITTED itself (added after
--      review).
--    - Platform-staff writes: no other check covers them, so the guard asks.

-- 3a. On memberships: a platform-staff login cannot be given a membership.
create function private.guard_membership_not_platform_staff()
returns trigger language plpgsql security definer set search_path = ''
as $$
begin
  if tg_op = 'UPDATE' then
    perform private.assert_read_committed();
  end if;
  perform pg_advisory_xact_lock(hashtextextended('platform-staff:' || new.user_id::text, 0));
  if exists (select 1 from private.platform_staff ps where ps.user_id = new.user_id) then
    raise exception 'A platform staff login cannot be a member of an agency';
  end if;
  return new;
end $$;
revoke all on function private.guard_membership_not_platform_staff() from public, anon, authenticated;

create trigger memberships_platform_staff_guard
  before insert or update of user_id on public.memberships
  for each row execute function private.guard_membership_not_platform_staff();

-- 3b. On platform_staff: a member of an agency cannot be made platform staff.
create function private.guard_platform_staff_not_member()
returns trigger language plpgsql security definer set search_path = ''
as $$
begin
  perform private.assert_read_committed();
  perform pg_advisory_xact_lock(hashtextextended('platform-staff:' || new.user_id::text, 0));
  if exists (select 1 from public.memberships m where m.user_id = new.user_id) then
    raise exception 'A member of an agency cannot be made platform staff';
  end if;
  return new;
end $$;
revoke all on function private.guard_platform_staff_not_member() from public, anon, authenticated;

create trigger platform_staff_member_guard
  before insert or update of user_id on private.platform_staff
  for each row execute function private.guard_platform_staff_not_member();

-- 3c. The triggers guard new writes only, so prove no login already breaks
--     the rule; otherwise the whole migration rolls back (added after review).
do $$
declare n integer;
begin
  select count(*) into n
    from public.memberships m
    join private.platform_staff ps on ps.user_id = m.user_id;
  if n > 0 then
    raise exception 'Migration 16: % login(s) are both platform staff and agency members. Remove one side for each before applying this migration.', n;
  end if;
end $$;

commit;
