-- Kharis Care migration 8: change a member's role (promote or demote).
-- Rules: backend/docs/staff-hierarchy.md (the tree, S1 to S8, who can add).
--
-- public.change_member_role is the last member-change function.
-- A promotion leaves the member where they are if their current manager can
-- still manage the new role; otherwise it moves them up to the nearest ACTIVE
-- person above them who can. Their own team moves with them.
-- A demotion keeps the member where they are and moves up only the direct
-- reports the new role can no longer manage (whatever their status), to the
-- nearest active person above the member.
-- Every authority decision and every receiver comes from the member's locked
-- chain (private.lock_chain, migration 6). Moves and priority recompute use
-- private.place_under (migration 4). The deferred structure check validates
-- the final tree at commit.
--
-- The Supabase CLI does not wrap a migration in a transaction, so this file
-- opens and commits its own: it applies all-or-nothing.
begin;

-- 1. change_member_role: an active admin or manager strictly above the member
-- changes the member's role. The new role must be one the actor may add, and
-- the actor must outrank the member's current role. Unknown ids, other
-- agencies and anyone the actor is not above (the owner included) get the
-- same generic error, so existence is not leaked. Returns how many members
-- had their manager changed: 1 or 0 for a promotion (the member), the number
-- of moved reports for a demotion.
create function public.change_member_role(p_member_id uuid, p_new_role public.app_role)
returns integer language plpgsql security definer set search_path = ''
as $$
declare
  v_uid       uuid := (select auth.uid());
  v_actor     public.memberships;
  v_member    public.memberships;
  v_link      record;
  v_above     boolean := false;
  v_mgr_role  public.app_role;  -- the member's current manager (chain depth 1)
  v_mgr_prio  integer;
  v_up_id     uuid;             -- nearest active person above who can manage the new role
  v_up_prio   integer;
  v_active_id uuid;             -- nearest active person above the member
  v_receiver  uuid;
  v_recv_prio integer;
  v_depth     integer;
  v_report    uuid;
  v_moved     integer := 0;
begin
  if v_uid is null then
    raise exception 'You must be signed in to change a member';
  end if;
  if p_new_role is null then
    raise exception 'A new role is required';
  end if;
  perform private.assert_read_committed();

  -- 1. Before the lock: only active admins and managers go on, so a carer, a
  --    coordinator or a deactivated member never takes the agency lock.
  select * into v_actor from public.memberships m where m.user_id = v_uid;
  if not found then
    raise exception 'You are not a member of an agency';
  end if;
  if v_actor.status <> 'active' then
    raise exception 'Your access changed while this request was running';
  end if;
  if v_actor.role = 'carer' then
    raise exception 'You cannot change this member';
  end if;
  if v_actor.role = 'coordinator' then
    raise exception 'Coordinators cannot change roles';
  end if;

  -- 2. The agency lock, before any row lock.
  perform pg_advisory_xact_lock(hashtextextended(v_actor.agency_id::text, 0));

  -- 3. Re-read the actor with a fresh snapshot (and hold it).
  select * into v_actor from public.memberships m
   where m.id = v_actor.id
     and m.user_id = v_uid
     and m.agency_id = v_actor.agency_id
     and m.status = 'active'
   for share;
  if not found or v_actor.role in ('carer', 'coordinator') then
    raise exception 'Your access changed while this request was running';
  end if;

  -- 4. Lock the member, only within the actor's agency.
  select * into v_member from public.memberships m
   where m.id = p_member_id and m.agency_id = v_actor.agency_id
   for update;
  if not found then
    raise exception 'You cannot change this member';
  end if;

  -- 5. Nobody changes their own role.
  if v_member.id = v_actor.id then
    raise exception 'You cannot change your own role';
  end if;

  -- 6. One pass over the member's locked chain gives: is the actor above the
  --    member; the current manager; the nearest active person who can manage
  --    the new role (promotion receiver); and the nearest active person
  --    (demotion receiver). The actor is active and may manage the new role
  --    (checked below), so both receivers are found at or before the actor.
  for v_link in
    select * from private.lock_chain(v_member.id) c where c.depth > 0 order by c.depth
  loop
    if v_link.depth = 1 then
      v_mgr_role := v_link.role;
      v_mgr_prio := v_link.priority;
    end if;
    if v_active_id is null and v_link.status = 'active' then
      v_active_id := v_link.membership_id;
    end if;
    if v_up_id is null and v_link.status = 'active'
       and private.role_can_manage(v_link.role, p_new_role) then
      v_up_id   := v_link.membership_id;
      v_up_prio := v_link.priority;
    end if;
    if v_link.membership_id = v_actor.id then
      v_above := true;
      exit;
    end if;
  end loop;
  if not v_above then
    raise exception 'You cannot change this member';
  end if;

  -- 7. The member and role checks, each with its own message.
  if v_member.status = 'deactivated' then
    raise exception 'This member is deactivated; reactivate them first';
  end if;
  if v_member.role = p_new_role then
    raise exception 'This member already has that role';
  end if;
  if not private.role_can_add(v_actor.role, p_new_role) then
    raise exception 'You cannot give someone that role';
  end if;
  if not private.role_can_manage(v_actor.role, v_member.role) then
    raise exception 'You cannot change the role of someone at this level';
  end if;

  if private.role_rank(p_new_role) > private.role_rank(v_member.role) then
    -- 8. Promotion. Stay if the current manager can manage the new role (an
    --    existing link, even to a deactivated manager after a privileged
    --    edit, is kept, not repaired); otherwise move up to the nearest
    --    active person who can.
    if private.role_can_manage(v_mgr_role, p_new_role) then
      v_receiver  := v_member.managed_by;
      v_recv_prio := v_mgr_prio;
    else
      v_receiver  := v_up_id;
      v_recv_prio := v_up_prio;
      v_moved     := 1;
    end if;

    -- S8: the member and everyone beneath them must stay within 50 levels.
    -- A promotion only keeps or raises a level, so this is a safety net.
    select coalesce(max(t.depth), 0) into v_depth from private.subtree(v_member.id) t;
    if v_recv_prio + 1 + v_depth > 50 then
      raise exception 'The staff tree cannot be deeper than 50 levels, so this member cannot be moved there';
    end if;

    -- Role and priority in one statement: the row check needs a carer to have
    -- no priority and staff to have one. place_under then sets the manager
    -- (the same one if they stay) and recomputes the whole team's priorities.
    update public.memberships m
       set role = p_new_role, priority = v_recv_prio + 1
     where m.id = v_member.id;
    perform private.place_under(v_member.id, v_receiver);
  else
    -- 9. Demotion. The member stays. Direct reports the new role cannot
    --    manage (all of them for a carer), whatever their status, move up to
    --    the nearest active person above the member, with their own teams.
    --    Locked in id order so concurrent callers cannot deadlock. People
    --    only move up, so no depth check is needed.
    for v_report in
      select c.id from public.memberships c
       where c.agency_id = v_member.agency_id
         and c.managed_by = v_member.id
         and not private.role_can_manage(p_new_role, c.role)
       order by c.id
       for update
    loop
      perform private.place_under(v_report, v_active_id);
      v_moved := v_moved + 1;
    end loop;

    -- A carer has no priority; any other role keeps its place and priority.
    update public.memberships m
       set role = p_new_role,
           priority = case when p_new_role = 'carer' then null else m.priority end
     where m.id = v_member.id;
  end if;

  -- TODO(audit): record the role change once audit_events exists (Task 5).
  return v_moved;
end $$;

-- 2. Grants: signed-in users only.
revoke all on function public.change_member_role(uuid, public.app_role) from public, anon;
grant execute on function public.change_member_role(uuid, public.app_role) to authenticated;

commit;
