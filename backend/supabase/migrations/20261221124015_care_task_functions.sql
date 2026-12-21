-- Kharis Care migration 31: the managers' side of care tasks (Task 18, Phase 1).
-- Rules: backend/docs/care-tasks.md. Audit catalogue: backend/docs/audit-events.md.
--
--   add_client_task, retire_client_task   a client's usual tasks. The change
--     also reaches the client's OPEN visits: not cancelled, not checked out,
--     and planned to end in the future.
--   add_visit_task, withdraw_visit_task   one visit only, until it is
--     cancelled or checked out.
--   add_visit (latest: migration 23)      an exact copy, plus one step: it puts
--     the client's active usual tasks on the new visit.
--
-- Authority (the existing branch rule): an active coordinator or above, when
-- the client's responsible person is the caller or anyone below them. Unknown
-- ids, other agencies' and other branches' get the same error, so nobody can
-- tell whether one exists.
--
-- Locks: the agency lock first, then the row of the task or visit, then the
-- client and the staff chain. Visits are locked FOR UPDATE before anything on
-- them changes: the upload door locks a visit FOR SHARE, so an answer or a
-- check-out is either seen here or arrives after the change (and is stored).
--
-- The audit log gets ids, the area code and a count. Never the label: it can
-- describe someone's health, and the log cannot forget.
--
-- The Supabase CLI does not wrap a migration in a transaction, so this file
-- opens and commits its own: it applies all-or-nothing.
begin;

-- 1. Helpers for the four new functions. Not callable from the API.

-- The write fencing, in one place: the caller is checked before the agency
-- lock (a carer or a deactivated member never takes it), then re-read with a
-- fresh snapshot and held. Returns the caller's membership.
create function private.lock_task_manager()
returns public.memberships language plpgsql volatile security definer set search_path = ''
as $$
declare
  v_uid   uuid := (select auth.uid());
  v_actor public.memberships;
begin
  if v_uid is null then
    raise exception 'You must be signed in to change care tasks';
  end if;
  perform private.assert_read_committed();

  select * into v_actor from public.memberships m where m.user_id = v_uid;
  if not found then
    raise exception 'You are not a member of an agency';
  end if;
  if v_actor.status <> 'active' then
    raise exception 'Your access changed while this request was running';
  end if;
  if v_actor.role = 'carer' then
    raise exception 'Your role cannot change care tasks';
  end if;

  perform pg_advisory_xact_lock(hashtextextended(v_actor.agency_id::text, 0));

  select * into v_actor from public.memberships m
   where m.id = v_actor.id
     and m.user_id = v_uid
     and m.agency_id = v_actor.agency_id
     and m.status = 'active'
   for share;
  if not found or v_actor.role = 'carer' then
    raise exception 'Your access changed while this request was running';
  end if;
  return v_actor;
end $$;

-- True when the client is in the caller's agency and its responsible person is
-- the caller or anyone below them. The client is held until the end.
create function private.lock_client_in_branch(p_client_id uuid, p_actor public.memberships)
returns boolean language plpgsql volatile security definer set search_path = ''
as $$
declare
  v_client public.clients;
begin
  select * into v_client from public.clients c
   where c.id = p_client_id and c.agency_id = p_actor.agency_id
   for share;
  if not found then
    return false;
  end if;
  return exists (select 1 from private.lock_chain(v_client.responsible_member_id) c
                  where c.membership_id = p_actor.id);
end $$;

-- Plain messages for the fields; the table's checks stay as the safety net.
create function private.assert_task_fields(p_label text, p_area text, p_sort_order integer)
returns void language plpgsql immutable set search_path = ''
as $$
begin
  if not coalesce(p_label ~ '\S', false) then
    raise exception 'A task needs a description';
  end if;
  if char_length(btrim(p_label)) > 200 then
    raise exception 'A task can be at most 200 characters long';
  end if;
  if p_area is null
     or p_area not in ('safe_environment', 'communication', 'breathing', 'eating_drinking',
                       'elimination', 'personal_cleansing_dressing', 'body_temperature',
                       'mobilising', 'sleeping', 'other') then
    raise exception 'Unknown care area';
  end if;
  if p_sort_order is null or p_sort_order < 0 then
    raise exception 'The order must be 0 or more';
  end if;
end $$;

revoke all on function private.lock_task_manager() from public, anon, authenticated;
revoke all on function private.lock_client_in_branch(uuid, public.memberships) from public, anon, authenticated;
revoke all on function private.assert_task_fields(text, text, integer) from public, anon, authenticated;

-- 2. add_client_task: a new usual task, also put on the client's open visits.
--    Works whatever the client's status. Records client_task.added.
create function public.add_client_task(
  p_client_id  uuid,
  p_label      text,
  p_area       text,
  p_sort_order integer
)
returns uuid language plpgsql security definer set search_path = ''
as $$
declare
  v_actor  public.memberships;
  v_id     uuid;
  v_visits integer;
begin
  v_actor := private.lock_task_manager();
  perform private.assert_task_fields(p_label, p_area, p_sort_order);
  if not private.lock_client_in_branch(p_client_id, v_actor) then
    raise exception 'You cannot change this client''s tasks';
  end if;

  insert into public.client_tasks (agency_id, client_id, label, area, sort_order, created_by)
  values (v_actor.agency_id, p_client_id, btrim(p_label), p_area, p_sort_order, v_actor.id)
  returning id into v_id;

  -- Lock the client's open visits first; the insert then sees every check-out
  -- that was stored before the lock.
  perform 1 from public.visits v
   where v.agency_id = v_actor.agency_id and v.client_id = p_client_id
     and v.cancelled_at is null and v.planned_end > now()
   order by v.id
   for update;
  insert into public.visit_tasks
    (agency_id, visit_id, source_task_id, label, area, sort_order, created_by)
  select v.agency_id, v.id, v_id, btrim(p_label), p_area, p_sort_order, v_actor.id
    from public.visits v
   where v.agency_id = v_actor.agency_id and v.client_id = p_client_id
     and v.cancelled_at is null and v.planned_end > now()
     and not exists (select 1 from public.visit_events e
                      where e.agency_id = v.agency_id and e.visit_id = v.id
                        and e.kind = 'check_out');
  get diagnostics v_visits = row_count;

  perform private.record_audit(v_actor.agency_id, 'app', v_actor.id, 'client_task.added', 'client_task', v_id,
    jsonb_build_object('client', p_client_id, 'area', p_area, 'visits', v_visits));
  return v_id;
end $$;

-- 3. retire_client_task: stops a usual task, once, and withdraws it from the
--    client's open visits. A task that already has an answer there is left
--    alone. Records client_task.retired.
create function public.retire_client_task(p_task_id uuid)
returns void language plpgsql security definer set search_path = ''
as $$
declare
  v_actor  public.memberships;
  v_task   public.client_tasks;
  v_visits integer;
begin
  v_actor := private.lock_task_manager();
  select * into v_task from public.client_tasks t
   where t.id = p_task_id and t.agency_id = v_actor.agency_id
   for update;
  if not found or not private.lock_client_in_branch(v_task.client_id, v_actor) then
    raise exception 'You cannot change this task';
  end if;
  if v_task.retired_at is not null then
    raise exception 'This task is already retired';
  end if;

  update public.client_tasks t
     set retired_at = now(), retired_by = v_actor.id
   where t.id = v_task.id;

  -- As in add_client_task: the lock first, then a statement that sees every
  -- answer and check-out stored before it.
  perform 1 from public.visits v
   where v.agency_id = v_actor.agency_id and v.client_id = v_task.client_id
     and v.cancelled_at is null and v.planned_end > now()
   order by v.id
   for update;
  update public.visit_tasks x
     set withdrawn_at = now(), withdrawn_by = v_actor.id
    from public.visits v
   where x.agency_id = v_actor.agency_id
     and x.source_task_id = v_task.id
     and x.withdrawn_at is null
     and v.agency_id = x.agency_id and v.id = x.visit_id
     and v.cancelled_at is null and v.planned_end > now()
     and not exists (select 1 from public.visit_events e
                      where e.agency_id = x.agency_id and e.visit_id = x.visit_id
                        and e.kind = 'check_out')
     and not exists (select 1 from public.visit_task_results r
                      where r.agency_id = x.agency_id and r.visit_id = x.visit_id
                        and r.visit_task_id = x.id);
  get diagnostics v_visits = row_count;

  perform private.record_audit(v_actor.agency_id, 'app', v_actor.id, 'client_task.retired', 'client_task', v_task.id,
    jsonb_build_object('client', v_task.client_id, 'area', v_task.area, 'visits', v_visits));
end $$;

-- 4. add_visit_task: a task for one visit only (no source). Allowed until the
--    visit is cancelled or checked out, also when it runs late. Records
--    visit_task.added.
create function public.add_visit_task(
  p_visit_id   uuid,
  p_label      text,
  p_area       text,
  p_sort_order integer
)
returns uuid language plpgsql security definer set search_path = ''
as $$
declare
  v_actor public.memberships;
  v_visit public.visits;
  v_id    uuid;
begin
  v_actor := private.lock_task_manager();
  perform private.assert_task_fields(p_label, p_area, p_sort_order);
  select * into v_visit from public.visits v
   where v.id = p_visit_id and v.agency_id = v_actor.agency_id
   for update;
  if not found or not private.lock_client_in_branch(v_visit.client_id, v_actor) then
    raise exception 'You cannot change this visit';
  end if;
  if v_visit.cancelled_at is not null then
    raise exception 'This visit is cancelled';
  end if;
  if exists (select 1 from public.visit_events e
              where e.agency_id = v_visit.agency_id and e.visit_id = v_visit.id
                and e.kind = 'check_out') then
    raise exception 'This visit has ended';
  end if;

  insert into public.visit_tasks (agency_id, visit_id, label, area, sort_order, created_by)
  values (v_visit.agency_id, v_visit.id, btrim(p_label), p_area, p_sort_order, v_actor.id)
  returning id into v_id;
  perform private.record_audit(v_actor.agency_id, 'app', v_actor.id, 'visit_task.added', 'visit_task', v_id,
    jsonb_build_object('visit', v_visit.id, 'area', p_area));
  return v_id;
end $$;

-- 5. withdraw_visit_task: takes one task off one visit, once, while nobody has
--    answered it. The row stays; the usual task is not touched. An answer that
--    arrives later from an offline phone is still stored. Records
--    visit_task.withdrawn.
create function public.withdraw_visit_task(p_visit_task_id uuid)
returns void language plpgsql security definer set search_path = ''
as $$
declare
  v_actor public.memberships;
  v_task  public.visit_tasks;
  v_visit public.visits;
begin
  v_actor := private.lock_task_manager();
  -- A task never changes visit, and withdrawals wait for the agency lock, so
  -- reading the task before locking its visit is safe.
  select * into v_task from public.visit_tasks x
   where x.id = p_visit_task_id and x.agency_id = v_actor.agency_id;
  if not found then
    raise exception 'You cannot change this task';
  end if;
  select * into v_visit from public.visits v
   where v.id = v_task.visit_id and v.agency_id = v_actor.agency_id
   for update;
  if not found or not private.lock_client_in_branch(v_visit.client_id, v_actor) then
    raise exception 'You cannot change this task';
  end if;
  if v_task.withdrawn_at is not null then
    raise exception 'This task is already withdrawn';
  end if;
  if v_visit.cancelled_at is not null then
    raise exception 'This visit is cancelled';
  end if;
  if exists (select 1 from public.visit_events e
              where e.agency_id = v_visit.agency_id and e.visit_id = v_visit.id
                and e.kind = 'check_out') then
    raise exception 'This visit has ended';
  end if;
  if exists (select 1 from public.visit_task_results r
              where r.agency_id = v_task.agency_id and r.visit_id = v_task.visit_id
                and r.visit_task_id = v_task.id) then
    raise exception 'This task already has an answer';
  end if;

  update public.visit_tasks x
     set withdrawn_at = now(), withdrawn_by = v_actor.id
   where x.id = v_task.id;
  perform private.record_audit(v_actor.agency_id, 'app', v_actor.id, 'visit_task.withdrawn', 'visit_task', v_task.id,
    jsonb_build_object('visit', v_visit.id, 'area', v_task.area));
end $$;

-- 6. add_visit: as in migration 23, plus the copy of the usual tasks. Its
--    messages, its audit event and its grants do not change.
create or replace function public.add_visit(
  p_client_id          uuid,
  p_assigned_member_id uuid,
  p_planned_start      timestamptz,
  p_planned_end        timestamptz
)
returns uuid language plpgsql security definer set search_path = ''
as $$
declare
  v_uid       uuid := (select auth.uid());
  v_actor     public.memberships;
  v_client    public.clients;
  v_link      record;
  v_in_branch boolean := false;
  v_status    text;
  v_id        uuid;
begin
  if v_uid is null then
    raise exception 'You must be signed in to schedule a visit';
  end if;
  if p_client_id is null then
    raise exception 'A client is required';
  end if;
  if p_assigned_member_id is null then
    raise exception 'Someone must be assigned to the visit';
  end if;
  if p_planned_start is null or p_planned_end is null then
    raise exception 'A start and end time are required';
  end if;
  if p_planned_end <= p_planned_start then
    raise exception 'A visit must end after it starts';
  end if;
  if p_planned_end - p_planned_start > interval '24 hours' then
    raise exception 'A visit can be at most 24 hours long';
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
    raise exception 'Your role cannot schedule visits';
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

  -- 4. The client: only within the actor's agency, held so its status cannot
  --    change while the visit is made; the actor must be its responsible
  --    person or above them.
  select * into v_client from public.clients c
   where c.id = p_client_id and c.agency_id = v_actor.agency_id
   for share;
  if not found then
    raise exception 'You cannot schedule visits for this client';
  end if;
  if not exists (select 1 from private.lock_chain(v_client.responsible_member_id) c
                  where c.membership_id = v_actor.id) then
    raise exception 'You cannot schedule visits for this client';
  end if;
  if v_client.status <> 'active' then
    raise exception 'Visits can only be scheduled for an active client';
  end if;

  -- 5. The assignee: in the actor's agency (locked with the agency filter, so
  --    no row of another agency is ever locked), then their locked chain.
  --    Their status comes from its first row (depth 0).
  perform 1 from public.memberships m
   where m.id = p_assigned_member_id and m.agency_id = v_actor.agency_id
   for share;
  if not found then
    raise exception 'That person is not in your branch';
  end if;
  for v_link in
    select * from private.lock_chain(p_assigned_member_id) c order by c.depth
  loop
    if v_link.depth = 0 then
      v_status := v_link.status;
    end if;
    if v_link.membership_id = v_actor.id then
      v_in_branch := true;
      exit;
    end if;
  end loop;
  if not v_in_branch then
    raise exception 'That person is not in your branch';
  end if;
  if v_status <> 'active' then
    raise exception 'That person is not active, so they cannot be given a visit';
  end if;

  insert into public.visits
    (agency_id, client_id, assigned_member_id, planned_start, planned_end, created_by)
  values
    (v_actor.agency_id, v_client.id, p_assigned_member_id, p_planned_start, p_planned_end, v_actor.id)
  returning id into v_id;
  -- The client's active usual tasks, copied as they are now (migration 31).
  insert into public.visit_tasks
    (agency_id, visit_id, source_task_id, label, area, sort_order, created_by)
  select t.agency_id, v_id, t.id, t.label, t.area, t.sort_order, v_actor.id
    from public.client_tasks t
   where t.agency_id = v_actor.agency_id
     and t.client_id = v_client.id
     and t.retired_at is null;
  perform private.record_audit(v_actor.agency_id, 'app', v_actor.id, 'visit.added', 'visit', v_id,
    jsonb_build_object('client', v_client.id, 'assigned', p_assigned_member_id));
  return v_id;
end $$;

-- 7. Grants: signed-in users only.
revoke all on function public.add_client_task(uuid, text, text, integer) from public, anon;
grant execute on function public.add_client_task(uuid, text, text, integer) to authenticated;
revoke all on function public.retire_client_task(uuid) from public, anon;
grant execute on function public.retire_client_task(uuid) to authenticated;
revoke all on function public.add_visit_task(uuid, text, text, integer) from public, anon;
grant execute on function public.add_visit_task(uuid, text, text, integer) to authenticated;
revoke all on function public.withdraw_visit_task(uuid) from public, anon;
grant execute on function public.withdraw_visit_task(uuid) to authenticated;

commit;
