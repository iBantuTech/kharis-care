-- Kharis Care migration 6: the locked authority chain.
-- Rules: backend/docs/staff-hierarchy.md (the tree, S1 to S8, ancestors).
--
-- Member changes used to decide "is the actor above the target?" from an
-- unlocked read of the tree (private.subtree), so an operator's hand edit in
-- the middle of a call could change who may act or who receives a team. This
-- migration adds ONE locked upward walk (private.lock_chain) and makes
-- rename_member, deactivate_member and reactivate_member take every authority
-- decision from its rows. Their behaviour and messages do not change.
-- Migrations 4 and 5 are merged, so the three functions are replaced with
-- CREATE OR REPLACE (their grants are kept).
--
-- private.nearest_active_ancestor and private.move_reports_up (migration 4)
-- are left as they are; nothing calls them after this migration.
--
-- The Supabase CLI does not wrap a migration in a transaction, so this file
-- opens and commits its own: it applies all-or-nothing.
begin;

-- 1. lock_chain: walk UP from a member through managed_by to the owner,
-- taking FOR SHARE on each row before reading it. FOR SHARE waits for any
-- in-flight change to that row and then reads its latest committed version,
-- and holds it until this transaction ends, so the chain cannot change
-- between the check and the write. Returns the member at depth 0 and the
-- owner last. No rows if the member does not exist. At most 50 steps up (S8;
-- the same limit as nearest_active_ancestor). A cycle, a missing manager or
-- no owner within 50 steps raises: the tree is broken and needs an operator.
-- Volatile, because a function that locks rows cannot be stable.
create function private.lock_chain(p_member_id uuid)
returns table (
  depth         integer,
  membership_id uuid,
  role          public.app_role,
  status        text,
  priority      integer,
  managed_by    uuid
)
language plpgsql volatile security definer set search_path = ''
as $$
declare
  v_row   public.memberships;
  v_next  uuid := p_member_id;
  v_seen  uuid[] := '{}';
  v_depth integer := 0;
begin
  loop
    select * into v_row from public.memberships m where m.id = v_next for share;
    if not found then
      if v_depth = 0 then
        return;  -- no such member: no rows
      end if;
      raise exception 'The staff tree above this member is broken';
    end if;

    depth         := v_depth;
    membership_id := v_row.id;
    role          := v_row.role;
    status        := v_row.status;
    priority      := v_row.priority;
    managed_by    := v_row.managed_by;
    return next;

    exit when v_row.managed_by is null;  -- reached the owner
    v_seen := v_seen || v_row.id;
    if v_depth >= 50 or v_row.managed_by = any (v_seen) then
      raise exception 'The staff tree above this member is broken';
    end if;
    v_next  := v_row.managed_by;
    v_depth := v_depth + 1;
  end loop;
end $$;

-- 2. move_reports_to: move ALL direct reports of a member, whatever their
-- status, under the receiver the caller chose from its locked chain,
-- recomputing each moved subtree (place_under). Returns how many moved.
-- Reports are locked in id order so concurrent callers cannot deadlock.
-- No permission checks here: the calling function does them. The deferred
-- structure check validates the result at commit.
create function private.move_reports_to(p_member uuid, p_receiver uuid)
returns integer language plpgsql security definer set search_path = ''
as $$
declare
  v_agency uuid;
  v_report uuid;
  n        integer := 0;
begin
  select m.agency_id into v_agency from public.memberships m where m.id = p_member;
  if not found then
    raise exception 'move_reports_to: no member with id %', p_member;
  end if;

  for v_report in
    select c.id from public.memberships c
     where c.agency_id = v_agency and c.managed_by = p_member
     order by c.id
     for update
  loop
    perform private.place_under(v_report, p_receiver);
    n := n + 1;
  end loop;
  return n;
end $$;

-- 3. rename_member: as in migration 4, except that "is the actor above the
-- target?" now comes from the target's locked chain.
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
    -- TODO(audit): record the rename once audit_events exists (Task 5).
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
  -- TODO(audit): record the rename once audit_events exists (Task 5).
end $$;

-- 4. deactivate_member: as in migration 5, except that "is the actor above
-- the target?" and "who receives the team?" both come from one pass over the
-- target's locked chain. The receiver is the first active person above the
-- target (normally their manager); the actor is active and above the target,
-- so the walk always finds one at or before the actor.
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
  -- TODO(audit): record the deactivation once audit_events exists (Task 5).
  return v_moved;
end $$;

-- 5. reactivate_member: as in migration 5, except that "is the actor above
-- the target?" and "who is the nearest active person above?" (and their
-- priority, for the S8 check) both come from one pass over the target's
-- locked chain.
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
  -- TODO(audit): record the reactivation once audit_events exists (Task 5).
end $$;

-- 6. Grants: the new helpers are private to the database. CREATE OR REPLACE
-- keeps the existing grants on the three public functions.
revoke all on function private.lock_chain(uuid) from public, anon, authenticated;
revoke all on function private.move_reports_to(uuid, uuid) from public, anon, authenticated;

commit;
