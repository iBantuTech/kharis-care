-- Kharis Care migration 10: record audit events from the member and agency functions.
-- Rules and the action catalogue: backend/docs/audit-events.md.
--
-- Each function below is an exact copy of its latest version, with one
-- private.record_audit call added (where its TODO(audit) comment was, or,
-- for add_member, create_owner and contain_agency, just before it returns)
-- and nothing else changed. The event is written in the same transaction as
-- the change, so a refused or failed call leaves no event. CREATE OR REPLACE
-- keeps every function's existing grants.
--
-- The Supabase CLI does not wrap a migration in a transaction, so this file
-- opens and commits its own: it applies all-or-nothing.
begin;

-- 1. add_member (latest: migration 3): records member.added.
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
  perform private.record_audit(v_actor.agency_id, 'app', v_actor.id, 'member.added', 'member', v_id,
    jsonb_build_object('role', p_role, 'managed_by', v_actor.id));
  return v_id;
end $$;

-- 2. rename_member (latest: migration 6): records member.renamed, on both paths.
create or replace function public.rename_member(p_member_id uuid, p_full_name text)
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
    perform private.record_audit(v_actor.agency_id, 'app', v_actor.id, 'member.renamed', 'member', v_actor.id,
      jsonb_build_object('by_self', true));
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

  -- 6. Allowed: the actor themselves, or anyone strictly above the target in
  --    the target's locked chain.
  if v_target.id <> v_actor.id
     and not exists (select 1 from private.lock_chain(v_target.id) c
                      where c.membership_id = v_actor.id and c.depth > 0) then
    raise exception 'You cannot change this member';
  end if;

  update public.memberships m set full_name = p_full_name where m.id = v_target.id;
  perform private.record_audit(v_actor.agency_id, 'app', v_actor.id, 'member.renamed', 'member', v_target.id,
    jsonb_build_object('by_self', v_target.id = v_actor.id));
end $$;

-- 3. deactivate_member (latest: migration 6): records member.deactivated.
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
  update public.memberships m
     set status = 'deactivated', deactivated_at = now()
   where m.id = v_target.id;
  perform private.record_audit(v_actor.agency_id, 'app', v_actor.id, 'member.deactivated', 'member', v_target.id,
    case when v_moved > 0
         then jsonb_build_object('reports_moved', v_moved, 'receiver', v_receiver)
         else jsonb_build_object('reports_moved', v_moved) end);
  return v_moved;
end $$;

-- 4. reactivate_member (latest: migration 6): records member.reactivated.
create or replace function public.reactivate_member(p_member_id uuid)
returns void language plpgsql security definer set search_path = ''
as $$
declare
  v_uid      uuid := (select auth.uid());
  v_actor    public.memberships;
  v_target   public.memberships;
  v_link     record;
  v_above    boolean := false;
  v_mgr_id   uuid;
  v_mgr_prio integer;
  v_depth    integer;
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
  --    deactivated member. One pass over the locked chain gives the answer
  --    and the nearest active person above the target (in practice the
  --    recorded manager; the actor is active, so one is always found).
  for v_link in
    select * from private.lock_chain(v_target.id) c where c.depth > 0 order by c.depth
  loop
    if v_mgr_id is null and v_link.status = 'active' then
      v_mgr_id   := v_link.membership_id;
      v_mgr_prio := v_link.priority;
    end if;
    if v_link.membership_id = v_actor.id then
      v_above := true;
      exit;
    end if;
  end loop;
  if not v_above then
    raise exception 'You cannot change this member';
  end if;
  if v_target.status <> 'deactivated' then
    raise exception 'This member is not deactivated';
  end if;

  -- 6. S8: the target and anyone still beneath them must stay within 50 levels.
  --    Reactivation only ever moves a member up, so this is a safety net.
  select coalesce(max(t.depth), 0) into v_depth from private.subtree(v_target.id) t;
  if v_mgr_prio + 1 + v_depth > 50 then
    raise exception 'The staff tree cannot be deeper than 50 levels, so this member cannot be reactivated here';
  end if;

  -- 7. Attach, recompute priorities, and make active again.
  perform private.place_under(v_target.id, v_mgr_id);
  update public.memberships m
     set status = 'active', deactivated_at = null
   where m.id = v_target.id;
  perform private.record_audit(v_actor.agency_id, 'app', v_actor.id, 'member.reactivated', 'member', v_target.id,
    jsonb_build_object('manager', v_mgr_id));
end $$;

-- 5. reassign_member (latest: migration 7): records member.reassigned.
create or replace function public.reassign_member(p_member_id uuid, p_new_manager_id uuid)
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
  perform private.record_audit(v_actor.agency_id, 'app', v_actor.id, 'member.reassigned', 'member', v_member.id,
    jsonb_build_object('from_manager', v_member.managed_by, 'to_manager', p_new_manager_id));
end $$;

-- 6. change_member_role (latest: migration 8): records member.role_changed.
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

  perform private.record_audit(v_actor.agency_id, 'app', v_actor.id, 'member.role_changed', 'member', v_member.id,
    jsonb_build_object('from_role', v_member.role, 'to_role', p_new_role, 'moved', v_moved));
  return v_moved;
end $$;

-- 7. create_owner (latest: migration 2): records member.owner_created (operator).
create or replace function private.create_owner(p_agency_id uuid, p_user_id uuid, p_full_name text)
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
  perform private.record_audit(p_agency_id, 'operator', null, 'member.owner_created', 'member', v_id);
  return v_id;
end $$;

-- 8. contain_agency (latest: migration 1): records agency.contained (operator),
-- only when the agency exists (decided by the user on 2026-12-10).
create or replace function private.contain_agency(p_agency_id uuid)
returns integer language plpgsql security definer set search_path = ''
as $$
declare n integer;
begin
  if current_setting('transaction_isolation') <> 'read committed' then
    raise exception 'contain_agency must run under READ COMMITTED, not %',
      current_setting('transaction_isolation');
  end if;
  perform pg_advisory_xact_lock(hashtextextended(p_agency_id::text, 0));
  update public.memberships
     set status = 'deactivated', deactivated_at = now()
   where agency_id = p_agency_id and status <> 'deactivated';
  get diagnostics n = row_count;
  -- Only a real agency gets an event: an unknown id still returns 0, as before.
  if exists (select 1 from public.agencies a where a.id = p_agency_id) then
    perform private.record_audit(p_agency_id, 'operator', null, 'agency.contained', 'agency', p_agency_id,
      jsonb_build_object('members_deactivated', n));
  end if;
  return n;
end $$;

commit;
