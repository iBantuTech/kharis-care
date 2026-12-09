-- Kharis Care migration 3: staff hierarchy follow-ups.
-- Rules: backend/docs/staff-hierarchy.md (S8: at most 50 levels; add_member
-- needs a name). Migration 2 is merged, so this replaces two of its functions
-- with CREATE OR REPLACE (their grants are kept). Nothing else changes.
--
-- The Supabase CLI does not wrap a migration in a transaction, so this file
-- opens and commits its own: it applies all-or-nothing, and the lock below
-- holds until the new functions are in place.
begin;

-- 0. Preflight: S8 is new, and replacing functions does not re-check existing
-- rows. Lock memberships first (reads still allowed; inserts, updates and
-- deletes wait until this migration commits), so an old add_member call cannot
-- add an over-limit member after the check.
lock table public.memberships in share mode;

-- S5 already holds on every row (priority = manager's priority + 1), so a
-- member's level is their manager's priority + 1. Fail loudly if any member
-- already sits deeper than 50 levels; there is no automatic repair.
do $$
begin
  if exists (select 1
               from public.memberships m
               join public.memberships mgr on mgr.id = m.managed_by
              where mgr.priority + 1 > 50) then
    raise exception 'hierarchy_followups migration: some members sit deeper than 50 levels. '
      'Move them higher in the tree (privileged path) before applying this migration.';
  end if;
end $$;

-- 1. S8: the structure check also enforces the 50-level limit, on every path,
-- the privileged one included. A member's level is their manager's priority
-- + 1 (for staff that is their own priority), so the limit holds for carers too.
create or replace function private.assert_member_fits(p_member public.memberships)
returns void language plpgsql security definer set search_path = ''
as $$
declare v_mgr public.memberships;
begin
  if p_member.managed_by is null then
    return;  -- the owner: row checks and the unique index cover it
  end if;
  select * into v_mgr from public.memberships m where m.id = p_member.managed_by
     for share;
  if v_mgr.role = 'carer' then
    raise exception 'A carer cannot manage anyone (member %)', p_member.id
      using errcode = '23514';
  end if;
  if not private.role_can_manage(v_mgr.role, p_member.role) then
    raise exception 'A manager must outrank the people they manage (member %: % under %)',
      p_member.id, p_member.role, v_mgr.role
      using errcode = '23514';
  end if;
  if v_mgr.priority + 1 > 50 then
    raise exception 'The staff tree cannot be deeper than 50 levels (member %)', p_member.id
      using errcode = '23514';
  end if;
  if p_member.priority is distinct from
     (case when p_member.role = 'carer' then null else v_mgr.priority + 1 end) then
    raise exception 'Priority must be the manager''s priority plus one, or NULL for a carer (member %)',
      p_member.id
      using errcode = '23514';
  end if;
end $$;

-- 2. add_member: a name is required, and adding below level 50 fails with a
-- clear message. Everything else is as in migration 2.
create or replace function public.add_member(p_user_id uuid, p_role public.app_role, p_full_name text)
returns uuid language plpgsql security definer set search_path = ''
as $$
declare
  v_uid   uuid := (select auth.uid());
  v_actor public.memberships;
  v_id    uuid;
begin
  if v_uid is null then
    raise exception 'You must be signed in to add a member';
  end if;
  if p_user_id is null or p_role is null then
    raise exception 'A user and a role are required';
  end if;
  if p_full_name is null or p_full_name !~ '\S' then
    raise exception 'A name is required';
  end if;

  -- 1. Before the lock: only an active member who may add this role goes on,
  --    so a carer or a deactivated member never takes the agency lock.
  select * into v_actor from public.memberships m where m.user_id = v_uid;
  if not found then
    raise exception 'You are not a member of an agency';
  end if;
  if v_actor.status <> 'active' then
    raise exception 'Your access changed while this request was running';
  end if;
  if not private.role_can_add(v_actor.role, p_role) then
    raise exception 'Your role cannot add that role';
  end if;

  -- 2. The agency lock, before any row lock.
  perform pg_advisory_xact_lock(hashtextextended(v_actor.agency_id::text, 0));

  -- 3. Re-read the actor with a fresh snapshot (and hold it) now the lock is held.
  select * into v_actor from public.memberships m
   where m.id = v_actor.id
     and m.user_id = v_uid
     and m.agency_id = v_actor.agency_id
     and m.status = 'active'
   for share;
  if not found or not private.role_can_add(v_actor.role, p_role) then
    raise exception 'Your access changed while this request was running';
  end if;

  -- 4. S8: the new member would sit one level below the actor.
  if v_actor.priority + 1 > 50 then
    raise exception 'The staff tree cannot be deeper than 50 levels, so you cannot add anyone below you';
  end if;

  if not exists (select 1 from auth.users u where u.id = p_user_id) then
    raise exception 'No login exists for that user';
  end if;
  if exists (select 1 from public.memberships m where m.user_id = p_user_id) then
    raise exception 'That user already belongs to an agency';
  end if;

  insert into public.memberships
    (user_id, agency_id, role, status, full_name, managed_by, priority)
  values
    (p_user_id, v_actor.agency_id, p_role, 'active', p_full_name, v_actor.id,
     case when p_role = 'carer' then null else v_actor.priority + 1 end)
  returning id into v_id;
  return v_id;
end $$;

commit;
