-- Kharis Care migration 5: deactivate and reactivate a member.
-- Rules: backend/docs/staff-hierarchy.md (the tree, S1 to S8, ancestors).
--
-- deactivate_member moves the member's whole team up to the member's own
-- manager, so no member is ever left under a deactivated manager (when the
-- change goes through these functions). reactivate_member puts the member
-- back under the nearest active person above them. Both use the helpers from
-- migration 4 (move_reports_up, place_under, assert_read_committed).
--
-- The Supabase CLI does not wrap a migration in a transaction, so this file
-- opens and commits its own: it applies all-or-nothing.
begin;

-- 1. deactivate_member: an active staff member strictly above the target
-- deactivates them. All the target's direct reports, whatever their status,
-- move to the target's manager, with priorities recomputed. The target keeps
-- its own managed_by and priority for history. Returns how many reports moved.
-- The deferred structure check validates the final tree at commit.
create function public.deactivate_member(p_member_id uuid)
returns integer language plpgsql security definer set search_path = ''
as $$
declare
  v_uid    uuid := (select auth.uid());
  v_actor  public.memberships;
  v_target public.memberships;
  v_moved  integer;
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

  -- 4. Lock the target, only within the actor's agency.
  select * into v_target from public.memberships m
   where m.id = p_member_id and m.agency_id = v_actor.agency_id
   for update;
  if not found then
    raise exception 'You cannot change this member';
  end if;

  -- 5. Nobody deactivates themselves; only someone strictly above the target
  --    may act. The owner has nobody above them, so cannot be deactivated here.
  if v_target.id = v_actor.id then
    raise exception 'You cannot deactivate yourself';
  end if;
  if not exists (select 1 from private.subtree(v_actor.id) t
                  where t.membership_id = v_target.id and t.depth > 0) then
    raise exception 'You cannot change this member';
  end if;
  if v_target.status = 'deactivated' then
    raise exception 'This member is already deactivated';
  end if;

  -- 6. Move the whole team up, then deactivate the target.
  v_moved := private.move_reports_up(v_target.id);
  update public.memberships m
     set status = 'deactivated', deactivated_at = now()
   where m.id = v_target.id;
  -- TODO(audit): record the deactivation once audit_events exists (Task 4).
  return v_moved;
end $$;

-- 2. reactivate_member: an active staff member strictly above a deactivated
-- target makes them active again, under the nearest ACTIVE person in the
-- target's recorded chain (normally the recorded manager; higher only after
-- a privileged change). The actor is active and above the target, so the walk
-- always stops at or before the actor. The target's old reports are not moved
-- back.
create function public.reactivate_member(p_member_id uuid)
returns void language plpgsql security definer set search_path = ''
as $$
declare
  v_uid    uuid := (select auth.uid());
  v_actor  public.memberships;
  v_target public.memberships;
  v_mgr    public.memberships;
  v_next   uuid;
  v_steps  integer := 0;
  v_depth  integer;
begin
  if v_uid is null then
    raise exception 'You must be signed in to change a member';
  end if;
  perform private.assert_read_committed();

  -- 1. Before the lock: only active staff go on.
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

  -- 4. Lock the target, only within the actor's agency.
  select * into v_target from public.memberships m
   where m.id = p_member_id and m.agency_id = v_actor.agency_id
   for update;
  if not found then
    raise exception 'You cannot change this member';
  end if;

  -- 5. Only someone strictly above the target may act, and only on a
  --    deactivated member.
  if not exists (select 1 from private.subtree(v_actor.id) t
                  where t.membership_id = v_target.id and t.depth > 0) then
    raise exception 'You cannot change this member';
  end if;
  if v_target.status <> 'deactivated' then
    raise exception 'This member is not deactivated';
  end if;

  -- 6. Walk up the recorded chain to the nearest active person, and hold them.
  --    At most 50 steps (S8); in practice it stops at the first.
  v_next := v_target.managed_by;
  loop
    v_steps := v_steps + 1;
    if v_next is null or v_steps > 50 then
      raise exception 'No active manager was found above this member';
    end if;
    select * into v_mgr from public.memberships m where m.id = v_next for share;
    exit when v_mgr.status = 'active';
    v_next := v_mgr.managed_by;
  end loop;

  -- 7. S8: the target and anyone still beneath them must stay within 50 levels.
  --    Reactivation only ever moves a member up, so this is a safety net.
  select coalesce(max(t.depth), 0) into v_depth from private.subtree(v_target.id) t;
  if v_mgr.priority + 1 + v_depth > 50 then
    raise exception 'The staff tree cannot be deeper than 50 levels, so this member cannot be reactivated here';
  end if;

  -- 8. Attach, recompute priorities, and make active again.
  perform private.place_under(v_target.id, v_mgr.id);
  update public.memberships m
     set status = 'active', deactivated_at = null
   where m.id = v_target.id;
  -- TODO(audit): record the reactivation once audit_events exists (Task 4).
end $$;

-- 3. Grants: signed-in users only.
revoke all on function public.deactivate_member(uuid) from public, anon;
revoke all on function public.reactivate_member(uuid) from public, anon;
grant execute on function public.deactivate_member(uuid) to authenticated;
grant execute on function public.reactivate_member(uuid) to authenticated;

commit;
