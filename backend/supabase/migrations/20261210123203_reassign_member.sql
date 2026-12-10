-- Kharis Care migration 7: reassign a member to a new manager.
-- Rules: backend/docs/staff-hierarchy.md (the tree, S1 to S8, ancestors).
--
-- public.reassign_member lets someone above two branches move a member
-- between them: for example, owner A moves coordinator D from manager C to
-- manager B, or to A. The member's own reports move with them. Every
-- authority decision comes from locked chains (private.lock_chain, migration
-- 6): the member's chain first, then the new manager's, always in that order.
-- The move itself is private.place_under (migration 4); the deferred
-- structure check validates the result at commit.
--
-- The Supabase CLI does not wrap a migration in a transaction, so this file
-- opens and commits its own: it applies all-or-nothing.
begin;

-- 1. reassign_member: an active staff member strictly above the member moves
-- them under a new manager who is the actor or below the actor, is active,
-- may manage the member's role (S4; for admin under admin, the new manager's
-- priority number must also be lower than the member's), and is not inside
-- the member's own subtree. Unknown ids and other agencies (for the member or
-- the new manager) all get the same generic error, so existence is not leaked.
create function public.reassign_member(p_member_id uuid, p_new_manager_id uuid)
returns void language plpgsql security definer set search_path = ''
as $$
declare
  v_uid        uuid := (select auth.uid());
  v_actor      public.memberships;
  v_member     public.memberships;
  v_link       record;
  v_new_role   public.app_role;
  v_new_status text;
  v_new_prio   integer;
  v_in_branch  boolean := false;
  v_cycle      boolean := false;
  v_depth      integer;
begin
  if v_uid is null then
    raise exception 'You must be signed in to change a member';
  end if;
  perform private.assert_read_committed();

  -- 1. Before the lock: only active staff go on, so a carer or a deactivated
  --    member never takes the agency lock.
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

  -- 2. The agency lock, before any row lock.
  perform pg_advisory_xact_lock(hashtextextended(v_actor.agency_id::text, 0));

  -- 3. Re-read the actor with a fresh snapshot (and hold it).
  select * into v_actor from public.memberships m
   where m.id = v_actor.id
     and m.user_id = v_uid
     and m.agency_id = v_actor.agency_id
     and m.status = 'active'
   for share;
  if not found or v_actor.role = 'carer' then
    raise exception 'Your access changed while this request was running';
  end if;

  -- 4. Lock the member, only within the actor's agency.
  select * into v_member from public.memberships m
   where m.id = p_member_id and m.agency_id = v_actor.agency_id
   for update;
  if not found then
    raise exception 'You cannot change this member';
  end if;

  -- 5. Nobody moves themselves; only someone strictly above the member (in
  --    the member's locked chain) may act. The owner has nobody above them.
  if v_member.id = v_actor.id then
    raise exception 'You cannot move yourself';
  end if;
  if not exists (select 1 from private.lock_chain(v_member.id) c
                  where c.membership_id = v_actor.id and c.depth > 0) then
    raise exception 'You cannot change this member';
  end if;
  if v_member.status = 'deactivated' then
    raise exception 'This member is deactivated; reactivate them first';
  end if;

  -- 6. The new manager must be in the actor's agency: a locking read with the
  --    agency filter. If the row is being edited, Postgres waits and re-checks
  --    the agency on the new version; once held, it cannot change agency, and
  --    its managers are in the same agency (S1). So lock_chain below never
  --    locks a row of another agency. Same generic error.
  perform 1 from public.memberships m
   where m.id = p_new_manager_id and m.agency_id = v_actor.agency_id
   for share;
  if not found then
    raise exception 'You cannot change this member';
  end if;
  if p_new_manager_id = v_member.id then
    raise exception 'A member cannot report to themselves';
  end if;

  -- 7. The new manager's locked chain, taken after the member's. Their role,
  --    status and priority come from its first row (depth 0).
  for v_link in
    select * from private.lock_chain(p_new_manager_id) c order by c.depth
  loop
    if v_link.depth = 0 then
      v_new_role   := v_link.role;
      v_new_status := v_link.status;
      v_new_prio   := v_link.priority;
    end if;
    if v_link.membership_id = v_actor.id then
      v_in_branch := true;
    end if;
    if v_link.membership_id = v_member.id then
      v_cycle := true;
    end if;
  end loop;
  if v_new_role is null then
    raise exception 'You cannot change this member';
  end if;

  -- 8. The new manager's checks, each with its own message.
  if not v_in_branch then
    raise exception 'That person is not in your branch';
  end if;
  if v_new_status <> 'active' then
    raise exception 'That person is not active, so they cannot manage anyone';
  end if;
  if v_cycle then
    raise exception 'That person reports to this member, so they cannot become their manager';
  end if;
  if not private.role_can_manage(v_new_role, v_member.role)
     or (v_new_role = 'admin' and v_member.role = 'admin'
         and private.priority_rank(v_new_prio) >= private.priority_rank(v_member.priority)) then
    raise exception 'That person cannot manage someone of this role';
  end if;
  if v_member.managed_by = p_new_manager_id then
    raise exception 'This member already reports to that person';
  end if;

  -- 9. S8: the member and everyone beneath them must stay within 50 levels.
  select coalesce(max(t.depth), 0) into v_depth from private.subtree(v_member.id) t;
  if v_new_prio + 1 + v_depth > 50 then
    raise exception 'The staff tree cannot be deeper than 50 levels, so this member cannot be moved there';
  end if;

  -- 10. Move the member (their reports come with them) and recompute the
  --     priorities of their whole subtree.
  perform private.place_under(v_member.id, p_new_manager_id);
  -- TODO(audit): record the reassignment once audit_events exists (Task 5).
end $$;

-- 2. Grants: signed-in users only.
revoke all on function public.reassign_member(uuid, uuid) from public, anon;
grant execute on function public.reassign_member(uuid, uuid) to authenticated;

commit;
