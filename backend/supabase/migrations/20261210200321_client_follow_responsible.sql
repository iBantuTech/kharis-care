-- Kharis Care migration 13: clients follow their responsible person.
-- Rules: backend/docs/clients.md. Audit catalogue: backend/docs/audit-events.md.
--
-- deactivate_member and change_member_role are exact copies of their latest
-- versions (migration 10), with only this added to each: one variable
-- (v_client) and one block that moves the member's clients to the person who
-- receives their reports, writing one client.responsible_changed event per
-- client (the actor is the caller).
--   deactivate_member: always, to v_receiver, before the member is deactivated.
--   change_member_role: only when demoting to carer, to v_active_id, before
--   the role changes. Promotions and other demotions move no clients.
-- Return values, messages and the member.* events are unchanged (moved and
-- reports_moved still count members only). CREATE OR REPLACE keeps the grants.
-- If a client were left behind, the commit-time rule from migration 11 would
-- refuse the whole change, so a client is never orphaned.
--
-- The Supabase CLI does not wrap a migration in a transaction, so this file
-- opens and commits its own: it applies all-or-nothing.
begin;

-- 1. deactivate_member (latest: migration 10): the member's clients move to
--    the receiver of their reports.
create or replace function public.deactivate_member(p_member_id uuid)
returns integer language plpgsql security definer set search_path = ''
as $$
declare
  v_uid      uuid := (select auth.uid());
  v_actor    public.memberships;
  v_target   public.memberships;
  v_link     record;
  v_above    boolean := false;
  v_receiver uuid;
  v_moved    integer;
  v_client   uuid;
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
  --    One pass over the locked chain gives both the answer and the receiver.
  if v_target.id = v_actor.id then
    raise exception 'You cannot deactivate yourself';
  end if;
  for v_link in
    select * from private.lock_chain(v_target.id) c where c.depth > 0 order by c.depth
  loop
    if v_receiver is null and v_link.status = 'active' then
      v_receiver := v_link.membership_id;
    end if;
    if v_link.membership_id = v_actor.id then
      v_above := true;
      exit;
    end if;
  end loop;
  if not v_above then
    raise exception 'You cannot change this member';
  end if;
  if v_target.status = 'deactivated' then
    raise exception 'This member is already deactivated';
  end if;

  -- 6. Move the whole team to the receiver, then deactivate the target.
  v_moved := private.move_reports_to(v_target.id, v_receiver);
  -- Added in migration 13: the member's clients move to the same receiver,
  -- locked in id order, one event each.
  for v_client in
    select c.id from public.clients c
     where c.agency_id = v_target.agency_id
       and c.responsible_member_id = v_target.id
     order by c.id
     for update
  loop
    update public.clients c set responsible_member_id = v_receiver where c.id = v_client;
    perform private.record_audit(v_actor.agency_id, 'app', v_actor.id, 'client.responsible_changed', 'client', v_client,
      jsonb_build_object('from_responsible', v_target.id, 'to_responsible', v_receiver));
  end loop;
  update public.memberships m
     set status = 'deactivated', deactivated_at = now()
   where m.id = v_target.id;
  perform private.record_audit(v_actor.agency_id, 'app', v_actor.id, 'member.deactivated', 'member', v_target.id,
    case when v_moved > 0
         then jsonb_build_object('reports_moved', v_moved, 'receiver', v_receiver)
         else jsonb_build_object('reports_moved', v_moved) end);
  return v_moved;
end $$;

-- 2. change_member_role (latest: migration 10): a member demoted to carer
--    hands their clients to the receiver of their reports.
create or replace function public.change_member_role(p_member_id uuid, p_new_role public.app_role)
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
  v_client    uuid;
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

    -- Added in migration 13: a carer cannot be responsible for clients, so
    -- they move to the same person as the reports, locked in id order, one
    -- event each. Not counted in v_moved (members only).
    if p_new_role = 'carer' then
      for v_client in
        select c.id from public.clients c
         where c.agency_id = v_member.agency_id
           and c.responsible_member_id = v_member.id
         order by c.id
         for update
      loop
        update public.clients c set responsible_member_id = v_active_id where c.id = v_client;
        perform private.record_audit(v_actor.agency_id, 'app', v_actor.id, 'client.responsible_changed', 'client', v_client,
          jsonb_build_object('from_responsible', v_member.id, 'to_responsible', v_active_id));
      end loop;
    end if;

    -- A carer has no priority; any other role keeps its place and priority.
    update public.memberships m
       set role = p_new_role,
           priority = case when p_new_role = 'carer' then null else m.priority end
     where m.id = v_member.id;
  end if;

  perform private.record_audit(v_actor.agency_id, 'app', v_actor.id, 'member.role_changed', 'member', v_member.id,
    jsonb_build_object('from_role', v_member.role, 'to_role', p_new_role, 'moved', v_moved));
  return v_moved;
end $$;

commit;
