-- Kharis Care migration 4: member changes, core.
-- Rules: backend/docs/staff-hierarchy.md (the tree, S1 to S8, ancestors).
--
-- Adds the shared tree-move helpers (used by deactivate and reactivate in
-- migration 5, and later by promote, demote and reassign) and the first
-- member change, public.rename_member.
--
-- The Supabase CLI does not wrap a migration in a transaction, so this file
-- opens and commits its own: it applies all-or-nothing.
begin;

-- 1. READ COMMITTED guard. Member changes re-read the actor after taking the
-- agency lock; only READ COMMITTED gives that re-read a fresh snapshot.
-- Same message as the structure check (private.check_membership_structure).
create function private.assert_read_committed()
returns void language plpgsql stable set search_path = ''
as $$
begin
  if current_setting('transaction_isolation') <> 'read committed' then
    raise exception 'Changes to the staff tree must run under READ COMMITTED, not %',
      current_setting('transaction_isolation');
  end if;
end $$;

-- 2. place_under: put a member under a new manager, then recompute the
-- priorities of the member and everyone beneath them, top-down, in one
-- statement. Only staff have reports (S3), so a staff member at depth d below
-- the moved member has priority = manager + 1 + d; carers stay NULL (S5).
-- No permission checks here: the calling function does them. The deferred
-- structure check validates the result at commit.
create function private.place_under(p_member uuid, p_manager uuid)
returns void language plpgsql security definer set search_path = ''
as $$
declare v_base integer;
begin
  select m.priority into v_base from public.memberships m where m.id = p_manager;
  if not found then
    raise exception 'place_under: no manager with id %', p_manager;
  end if;

  update public.memberships m set managed_by = p_manager where m.id = p_member;
  if not found then
    raise exception 'place_under: no member with id %', p_member;
  end if;

  update public.memberships m
     set priority = case when m.role = 'carer' then null else v_base + 1 + t.depth end
    from private.subtree(p_member) t
   where m.id = t.membership_id
     and m.priority is distinct from
         (case when m.role = 'carer' then null else v_base + 1 + t.depth end);
end $$;

-- 3. nearest_active_ancestor: walk up from a member's manager to the first
-- active person and hold that row FOR SHARE. At most 50 steps (S8). Raises if
-- there is none, so nobody is ever handed to a deactivated manager. The one
-- upward walker: move_reports_up and reactivate_member both use it.
create function private.nearest_active_ancestor(p_member uuid)
returns uuid language plpgsql security definer set search_path = ''
as $$
declare
  v_next  uuid;
  v_row   public.memberships;
  v_steps integer := 0;
begin
  select m.managed_by into v_next from public.memberships m where m.id = p_member;
  loop
    v_steps := v_steps + 1;
    if v_next is null or v_steps > 50 then
      raise exception 'No active manager was found above this member';
    end if;
    select * into v_row from public.memberships m where m.id = v_next for share;
    exit when v_row.status = 'active';
    v_next := v_row.managed_by;
  end loop;
  return v_row.id;
end $$;

-- 4. move_reports_up: move ALL direct reports of a member, whatever their
-- status, to the nearest active person above that member (normally their own
-- manager; higher only after a privileged change), recomputing each moved
-- subtree. Returns how many reports moved. The owner has no manager, so
-- refuses it. Reports are locked in id order so concurrent callers cannot
-- deadlock.
create function private.move_reports_up(p_member uuid)
returns integer language plpgsql security definer set search_path = ''
as $$
declare
  v_parent uuid;
  v_agency uuid;
  v_report uuid;
  n        integer := 0;
begin
  select m.managed_by, m.agency_id into v_parent, v_agency
    from public.memberships m where m.id = p_member;
  if not found then
    raise exception 'move_reports_up: no member with id %', p_member;
  end if;
  if v_parent is null then
    raise exception 'move_reports_up: the owner has no manager to move reports up to';
  end if;
  v_parent := private.nearest_active_ancestor(p_member);

  for v_report in
    select c.id from public.memberships c
     where c.agency_id = v_agency and c.managed_by = p_member
     order by c.id
     for update
  loop
    perform private.place_under(v_report, v_parent);
    n := n + 1;
  end loop;
  return n;
end $$;

-- 5. rename_member: a member's ancestor, or the member themselves, changes
-- their name. Unknown ids, other agencies and anyone the actor is not above
-- all get the same generic error, so existence is not leaked. The owner has
-- no ancestor, so only the owner can rename the owner.
create function public.rename_member(p_member_id uuid, p_full_name text)
returns void language plpgsql security definer set search_path = ''
as $$
declare
  v_uid    uuid := (select auth.uid());
  v_actor  public.memberships;
  v_target public.memberships;
begin
  if v_uid is null then
    raise exception 'You must be signed in to change a member';
  end if;
  if p_full_name is null or p_full_name !~ '\S' then
    raise exception 'A name is required';
  end if;
  perform private.assert_read_committed();

  -- 1. Before the lock: only an active member goes on.
  select * into v_actor from public.memberships m where m.user_id = v_uid;
  if not found then
    raise exception 'You are not a member of an agency';
  end if;
  if v_actor.status <> 'active' then
    raise exception 'Your access changed while this request was running';
  end if;

  -- 2. A carer can rename only themselves, and never takes the agency lock.
  --    One guarded update: if an ancestor deactivates them at the same moment,
  --    it matches nothing.
  if v_actor.role = 'carer' then
    if p_member_id is distinct from v_actor.id then
      raise exception 'You cannot change this member';
    end if;
    update public.memberships m set full_name = p_full_name
     where m.id = v_actor.id and m.user_id = v_uid and m.status = 'active';
    if not found then
      raise exception 'Your access changed while this request was running';
    end if;
    -- TODO(audit): record the rename once audit_events exists (Task 4).
    return;
  end if;

  -- 3. The agency lock, before any row lock.
  perform pg_advisory_xact_lock(hashtextextended(v_actor.agency_id::text, 0));

  -- 4. Re-read the actor with a fresh snapshot (and hold it).
  select * into v_actor from public.memberships m
   where m.id = v_actor.id
     and m.user_id = v_uid
     and m.agency_id = v_actor.agency_id
     and m.status = 'active'
   for share;
  if not found then
    raise exception 'Your access changed while this request was running';
  end if;

  -- 5. Lock the target, only within the actor's agency.
  select * into v_target from public.memberships m
   where m.id = p_member_id and m.agency_id = v_actor.agency_id
   for update;
  if not found then
    raise exception 'You cannot change this member';
  end if;

  -- 6. Allowed: the actor themselves, or anyone strictly above the target.
  if v_target.id <> v_actor.id
     and not exists (select 1 from private.subtree(v_actor.id) t
                      where t.membership_id = v_target.id and t.depth > 0) then
    raise exception 'You cannot change this member';
  end if;

  update public.memberships m set full_name = p_full_name where m.id = v_target.id;
  -- TODO(audit): record the rename once audit_events exists (Task 4).
end $$;

-- 6. Grants: helpers are private to the database; rename_member is for
-- signed-in users only.
revoke all on function private.assert_read_committed() from public, anon, authenticated;
revoke all on function private.nearest_active_ancestor(uuid) from public, anon, authenticated;
revoke all on function private.place_under(uuid, uuid) from public, anon, authenticated;
revoke all on function private.move_reports_up(uuid) from public, anon, authenticated;
revoke all on function public.rename_member(uuid, text) from public, anon;
grant execute on function public.rename_member(uuid, text) to authenticated;

commit;
