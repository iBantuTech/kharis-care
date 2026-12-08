-- Kharis Care migration 2: staff hierarchy (structure, add_member, my_team).
-- Rules: backend/docs/staff-hierarchy.md (S1 to S7, "who can add", visibility).
--
-- Every membership gets a manager (managed_by) and a system-maintained
-- priority (its depth in the tree: owner 1, carers NULL). Signed-in users add
-- members only through public.add_member, and can no longer update
-- memberships directly: role, status and position change only through
-- functions (the change functions arrive in Task 2).

-- 0. No backfill: this migration assumes no memberships exist yet.
do $$
begin
  if exists (select 1 from public.memberships) then
    raise exception 'staff_hierarchy migration: public.memberships is not empty. '
      'This migration has no backfill for managed_by and priority; '
      'write one before applying it to a database that has members.';
  end if;
end $$;

-- 1. Columns and row-level rules.
alter table public.memberships
  add column managed_by uuid,
  add column priority   integer;

comment on column public.memberships.managed_by is
  'Parent in the staff tree (the person who manages this member). NULL only for the agency owner.';
comment on column public.memberships.priority is
  'System-maintained depth in the staff tree: owner 1, direct reports 2, and so on. NULL for carers. Lower is higher rank. Compare only through private.priority_rank().';

-- S1: the manager is in the same agency.
alter table public.memberships
  add constraint memberships_manager_same_agency_fkey
  foreign key (agency_id, managed_by)
  references public.memberships (agency_id, id);
create index memberships_managed_by_idx on public.memberships (agency_id, managed_by);

-- S2: managed_by is null if and only if the member is the owner (admin, priority 1).
alter table public.memberships
  add constraint memberships_owner_is_root_check
  check ((managed_by is null) = (role = 'admin' and priority is not distinct from 1));
-- S2: one owner per agency.
create unique index memberships_one_owner_per_agency
  on public.memberships (agency_id) where managed_by is null;
-- S5 (the part that needs only this row): carers have no priority, everyone else has one.
alter table public.memberships
  add constraint memberships_carer_priority_check
  check ((role = 'carer') = (priority is null));
alter table public.memberships
  add constraint memberships_priority_positive_check
  check (priority is null or priority >= 1);
alter table public.memberships
  add constraint memberships_not_own_manager_check
  check (managed_by is distinct from id);

-- 2. Helpers.
-- Role rank: higher number = higher role.
create function private.role_rank(p_role public.app_role)
returns integer language sql immutable set search_path = ''
as $$
  select case p_role
    when 'carer'              then 1
    when 'coordinator'        then 2
    when 'registered_manager' then 3
    when 'admin'              then 4
  end
$$;

-- Priority rank: lower number = higher rank; NULL (carers) is the lowest rank.
create function private.priority_rank(p_priority integer)
returns integer language sql immutable set search_path = ''
as $$ select coalesce(p_priority, 2147483647) $$;

-- S4: may a member with role p_manager manage a member with role p_member?
create function private.role_can_manage(p_manager public.app_role, p_member public.app_role)
returns boolean language sql immutable set search_path = ''
as $$
  select p_manager <> 'carer'
     and (private.role_rank(p_manager) > private.role_rank(p_member)
          or (p_manager = 'admin' and p_member = 'admin'))
$$;

-- "Who can add" table: an admin may add any role (an admin always lands below
-- them); everyone else only roles strictly below their own. Carers add nobody.
create function private.role_can_add(p_actor public.app_role, p_new public.app_role)
returns boolean language sql immutable set search_path = ''
as $$ select private.role_can_manage(p_actor, p_new) $$;

-- The subtree rooted at a membership (the root at depth 0), following
-- managed_by downwards. Counts through deactivated members. Guarded against
-- cycles (S6 makes them impossible, this is belt and braces) and capped at
-- depth 50. path joins names from the root down with ' > ', using the
-- membership id when a name is missing.
create function private.subtree(p_root uuid)
returns table (membership_id uuid, depth integer, path text)
language sql stable security definer set search_path = ''
as $$
  with recursive t (membership_id, depth, path, seen) as (
    select m.id, 0, coalesce(m.full_name, m.id::text), array[m.id]
      from public.memberships m
     where m.id = p_root
    union all
    select c.id, t.depth + 1,
           t.path || ' > ' || coalesce(c.full_name, c.id::text),
           t.seen || c.id
      from t
      join public.memberships r on r.id = t.membership_id
      join public.memberships c on c.agency_id = r.agency_id and c.managed_by = r.id
     where t.depth < 50
       and c.id <> all (t.seen)
  )
  select t.membership_id, t.depth, t.path from t
$$;

revoke all on function private.role_rank(public.app_role) from public;
revoke all on function private.priority_rank(integer) from public;
revoke all on function private.role_can_manage(public.app_role, public.app_role) from public;
revoke all on function private.role_can_add(public.app_role, public.app_role) from public;
revoke all on function private.subtree(uuid) from public;

-- 3. Cross-row structure rules (S3 to S6), checked at commit (S7) so a later
-- task can rewrite a whole subtree in one transaction. They apply to every
-- path, the privileged one included.
--
-- Checking a changed row and its direct reports covers every edge that
-- touches it. Because each edge has the child's priority = parent's + 1 and
-- carers manage nobody, priority strictly increases down every chain, so no
-- cycle can exist (S6).
--
-- Concurrency (privileged writes have no agency lock of their own): each edge
-- check takes FOR SHARE on the manager row. A concurrent change to that
-- manager therefore either waits for this transaction to commit (and its own
-- check then sees the new report) or commits first (and this check, under
-- READ COMMITTED, reads the manager's latest version). REPEATABLE READ would
-- check against an old snapshot, so structural writes refuse it.
create function private.assert_member_fits(p_member public.memberships)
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
  if p_member.priority is distinct from
     (case when p_member.role = 'carer' then null else v_mgr.priority + 1 end) then
    raise exception 'Priority must be the manager''s priority plus one, or NULL for a carer (member %)',
      p_member.id
      using errcode = '23514';
  end if;
end $$;

create function private.check_membership_structure()
returns trigger language plpgsql security definer set search_path = ''
as $$
declare v_row public.memberships;
begin
  if current_setting('transaction_isolation') <> 'read committed' then
    raise exception 'Changes to the staff tree must run under READ COMMITTED, not %',
      current_setting('transaction_isolation');
  end if;
  -- Deferred: read the row as it is now, not as it was when queued.
  select * into v_row from public.memberships m where m.id = new.id;
  if not found then
    return null;
  end if;
  perform private.assert_member_fits(v_row);
  for v_row in
    select c.* from public.memberships c
     where c.agency_id = v_row.agency_id and c.managed_by = v_row.id
  loop
    perform private.assert_member_fits(v_row);
  end loop;
  return null;
end $$;
revoke all on function private.assert_member_fits(public.memberships) from public;
revoke all on function private.check_membership_structure() from public;

create constraint trigger memberships_structure
  after insert or update of managed_by, role, priority, agency_id on public.memberships
  deferrable initially deferred
  for each row execute function private.check_membership_structure();

-- 4. Remove the direct update path on memberships. Role, status and position
-- change only through functions from now on. The lock and recheck triggers on
-- agencies, agency_settings and role_surface_settings stay as they are.
revoke update (role, status, full_name) on public.memberships from authenticated;
revoke update on public.memberships from authenticated;
drop policy memberships_admin_update on public.memberships;
drop trigger memberships_00_lock_agency on public.memberships;
drop trigger memberships_check_actor_authority on public.memberships;
drop trigger memberships_keep_one_active_admin on public.memberships;
drop function private.keep_one_active_admin();

-- 5. Operator: create an agency's owner (the root of its tree).
-- For the service role, the SQL editor, tests and seeds only.
create function private.create_owner(p_agency_id uuid, p_user_id uuid, p_full_name text)
returns uuid language plpgsql security definer set search_path = ''
as $$
declare v_id uuid;
begin
  perform pg_advisory_xact_lock(hashtextextended(p_agency_id::text, 0));
  if not exists (select 1 from public.agencies a where a.id = p_agency_id) then
    raise exception 'No agency exists with id %', p_agency_id;
  end if;
  if not exists (select 1 from auth.users u where u.id = p_user_id) then
    raise exception 'No login exists for that user';
  end if;
  if exists (select 1 from public.memberships m where m.user_id = p_user_id) then
    raise exception 'That user already belongs to an agency';
  end if;
  if exists (select 1 from public.memberships m
              where m.agency_id = p_agency_id and m.managed_by is null) then
    raise exception 'This agency already has an owner';
  end if;
  insert into public.memberships
    (user_id, agency_id, role, status, full_name, managed_by, priority)
  values
    (p_user_id, p_agency_id, 'admin', 'active', p_full_name, null, 1)
  returning id into v_id;
  return v_id;
end $$;
revoke all on function private.create_owner(uuid, uuid, text) from public, anon, authenticated;
grant execute on function private.create_owner(uuid, uuid, text) to service_role;

-- 6. add_member: the only way a signed-in user adds someone. The new member
-- joins the actor's agency, managed by the actor, with priority actor + 1
-- (NULL for a carer), and starts active.
create function public.add_member(p_user_id uuid, p_role public.app_role, p_full_name text)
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
revoke all on function public.add_member(uuid, public.app_role, text) from public, anon;
grant execute on function public.add_member(uuid, public.app_role, text) to authenticated;

-- 7. my_team: the caller (depth 0) and everyone beneath them. Siblings and
-- other branches are invisible. A caller who is not active gets no rows.
create function public.my_team()
returns table (
  membership_id uuid,
  user_id       uuid,
  full_name     text,
  role          public.app_role,
  status        text,
  priority      integer,
  managed_by    uuid,
  depth         integer,
  path          text
)
language sql stable security definer set search_path = ''
as $$
  select m.id, m.user_id, m.full_name, m.role, m.status, m.priority, m.managed_by,
         t.depth, t.path
    from public.memberships me
    cross join lateral private.subtree(me.id) t
    join public.memberships m on m.id = t.membership_id
   where me.user_id = (select auth.uid())
     and me.status = 'active'
   order by t.depth, private.priority_rank(m.priority), m.full_name nulls last, m.id
$$;
revoke all on function public.my_team() from public, anon;
grant execute on function public.my_team() to authenticated;
