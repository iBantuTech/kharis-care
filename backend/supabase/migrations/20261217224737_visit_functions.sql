-- Kharis Care migration 23: the visit functions (Task 16, Phase 1).
-- Rules: backend/docs/visits.md. Audit catalogue: backend/docs/audit-events.md.
--
-- Signed-in staff schedule and cancel visits only through add_visit and
-- cancel_visit. Both follow the client-function pattern: READ COMMITTED, the
-- caller checked before the agency lock (a carer or deactivated member never
-- takes it), the lock, a fresh re-read of the caller FOR SHARE, rows locked
-- only within the caller's agency, authority taken from the locked chain,
-- the change, then one audit event in the same transaction.
--
-- Authority (the existing branch rule): the caller may act on a visit when
-- the client's responsible person is the caller or anyone below them. The
-- person assigned must be the caller or below them, and active. Unknown
-- clients and visits, other agencies' and other branches' all get the same
-- error, so nobody can tell whether one exists.
--
-- private.erase_client (latest: migration 21) is replaced by an exact copy
-- plus one step: it deletes the client's visits before the client.
--
-- The Supabase CLI does not wrap a migration in a transaction, so this file
-- opens and commits its own: it applies all-or-nothing.
begin;

-- 1. add_visit: an active coordinator or above schedules a visit for an
--    active client in their branch, for an active member in their branch
--    (themselves included). Past times are allowed (cover entered after the
--    fact, decided by the user on 2026-12-18). Records visit.added.
create function public.add_visit(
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
  perform private.record_audit(v_actor.agency_id, 'app', v_actor.id, 'visit.added', 'visit', v_id,
    jsonb_build_object('client', v_client.id, 'assigned', p_assigned_member_id));
  return v_id;
end $$;

-- 2. cancel_visit: the client's responsible person, or anyone above them,
--    cancels a visit once, with a reason code. Works whatever the assignee's
--    status. Records visit.cancelled.
create function public.cancel_visit(p_visit_id uuid, p_reason text)
returns void language plpgsql security definer set search_path = ''
as $$
declare
  v_uid    uuid := (select auth.uid());
  v_actor  public.memberships;
  v_visit  public.visits;
  v_client public.clients;
begin
  if v_uid is null then
    raise exception 'You must be signed in to cancel a visit';
  end if;
  if p_reason is null
     or p_reason not in ('client_cancelled', 'client_unavailable', 'staff_unavailable',
                         'created_in_error', 'other') then
    raise exception 'Unknown cancel reason';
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
    raise exception 'You cannot change this visit';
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

  -- 4. Lock the visit, only within the actor's agency, then its client.
  select * into v_visit from public.visits v
   where v.id = p_visit_id and v.agency_id = v_actor.agency_id
   for update;
  if not found then
    raise exception 'You cannot change this visit';
  end if;
  select * into v_client from public.clients c
   where c.id = v_visit.client_id and c.agency_id = v_actor.agency_id
   for share;

  -- 5. Allowed: the actor is the client's responsible person or above them.
  if not exists (select 1 from private.lock_chain(v_client.responsible_member_id) c
                  where c.membership_id = v_actor.id) then
    raise exception 'You cannot change this visit';
  end if;
  if v_visit.cancelled_at is not null then
    raise exception 'This visit is already cancelled';
  end if;

  update public.visits v
     set cancelled_at = now(), cancelled_by = v_actor.id, cancel_reason = p_reason
   where v.id = v_visit.id;
  perform private.record_audit(v_actor.agency_id, 'app', v_actor.id, 'visit.cancelled', 'visit', v_visit.id,
    jsonb_build_object('reason', p_reason));
end $$;

-- 3. erase_client (latest: migration 21): the same function, plus one step
--    that deletes the client's visits (cancelled ones included) before the
--    client. Visits hold only ids, times and codes, so nothing is kept. The
--    visit.* audit events stay: they hold ids and codes only.
create or replace function private.erase_client(p_client_id uuid, p_request_ref text)
returns void language plpgsql security definer set search_path = ''
as $$
declare
  v_agency uuid;
  v_client public.clients;
begin
  if current_setting('transaction_isolation') <> 'read committed' then
    raise exception 'erase_client must run under READ COMMITTED, not %',
      current_setting('transaction_isolation');
  end if;
  if p_request_ref is null or p_request_ref !~ '^[A-Z0-9-]{3,40}$' then
    raise exception 'A request reference such as ERASE-2027-001 is required';
  end if;

  -- 1. Find the client's agency (unlocked), take the agency lock, then read
  --    and lock the client again with a fresh snapshot.
  select c.agency_id into v_agency from public.clients c where c.id = p_client_id;
  if not found then
    raise exception 'No client exists with that id';
  end if;
  perform pg_advisory_xact_lock(hashtextextended(v_agency::text, 0));
  select * into v_client from public.clients c
   where c.id = p_client_id and c.agency_id = v_agency
   for update;
  if not found then
    raise exception 'No client exists with that id';
  end if;
  -- An id that was erased before is never erased again: a client inserted by
  -- hand with a reused id cannot be erased by a delayed retry (added after
  -- review, approved by the user on 2026-12-10). Searches every agency, so it
  -- cannot use an index; acceptable for a rare operator tool.
  if exists (select 1 from public.audit_events e
              where e.subject_type = 'client'
                and e.subject_id = v_client.id
                and e.action = 'client.erased') then
    raise exception 'This client id was already erased; it cannot be erased again';
  end if;
  if v_client.status <> 'discharged' then
    raise exception 'Only a discharged client can be erased';
  end if;

  -- 2. Delete everything that points at the client, then the client.
  -- ERASE: add every table with a client_id here (children before parents),
  -- each as: delete from public.<table> t where t.agency_id = v_agency and t.client_id = v_client.id;
  -- Visits (migration 23).
  delete from public.visits v where v.agency_id = v_agency and v.client_id = v_client.id;
  -- Held records are emptied, not deleted (migration 21).
  update public.held_records h
     set payload = null, client_id = null, dismiss_note = null
   where h.agency_id = v_agency and h.client_id = v_client.id;

  delete from public.clients c where c.id = v_client.id;
  perform private.record_audit(v_agency, 'operator', null, 'client.erased', 'client', v_client.id,
    jsonb_build_object('request_ref', p_request_ref));
end $$;

-- 4. Grants. The two new functions: signed-in users only. erase_client keeps
--    its own (CREATE OR REPLACE keeps them: the service role only).
revoke all on function public.add_visit(uuid, uuid, timestamptz, timestamptz) from public, anon;
grant execute on function public.add_visit(uuid, uuid, timestamptz, timestamptz) to authenticated;
revoke all on function public.cancel_visit(uuid, text) from public, anon;
grant execute on function public.cancel_visit(uuid, text) to authenticated;

commit;
