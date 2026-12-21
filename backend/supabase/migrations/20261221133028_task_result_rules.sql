-- Kharis Care migration 33: cancelling and erasing respect care tasks
-- (Task 18, Phase 1). Rules: backend/docs/care-tasks.md, visits.md, clients.md.
--
-- Two functions are replaced by exact copies of their latest version
-- (migration 28) plus a small addition. Both keep their grants. No table,
-- column or policy changes.
--   public.cancel_visit: a visit that has any task result, done or not done,
--     can no longer be cancelled. A result still on the held shelf does not
--     block it (as for visit events).
--   private.erase_client: also deletes the client's task results, visit tasks
--     and usual tasks. Held results are already emptied by the step from
--     migration 21, because the door fills their client_id.
-- Last, with both rules in place, signed-in users may call submit_task_result.
--
-- The Supabase CLI does not wrap a migration in a transaction, so this file
-- opens and commits its own: it applies all-or-nothing.
begin;

-- 1. cancel_visit, with the new check after the one for events.
create or replace function public.cancel_visit(p_visit_id uuid, p_reason text)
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
  -- Any event means someone was there (migration 28). The visit is locked, and
  -- the upload door waits for that lock, so an event stored first is seen here.
  if exists (select 1 from public.visit_events e
              where e.agency_id = v_visit.agency_id and e.visit_id = v_visit.id) then
    raise exception 'This visit has already started';
  end if;
  -- So does any task result, done or not done (migration 33): the door waits
  -- for the same lock.
  if exists (select 1 from public.visit_task_results r
              where r.agency_id = v_visit.agency_id and r.visit_id = v_visit.id) then
    raise exception 'This visit has already started';
  end if;

  update public.visits v
     set cancelled_at = now(), cancelled_by = v_actor.id, cancel_reason = p_reason
   where v.id = v_visit.id;
  perform private.record_audit(v_actor.agency_id, 'app', v_actor.id, 'visit.cancelled', 'visit', v_visit.id,
    jsonb_build_object('reason', p_reason));
end $$;

-- 2. erase_client, with the new steps around the visits.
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
  -- The guards on the four tables below allow a delete only while this setting
  -- names the client; it is cleared again straight after.
  perform 1 from public.visits v
   where v.agency_id = v_agency and v.client_id = v_client.id
   for update;
  perform set_config('kharis.erasing_client', v_client.id::text, true);
  -- Task results, then the visits' tasks (migration 33).
  delete from public.visit_task_results r
   using public.visits v
   where v.agency_id = v_agency and v.client_id = v_client.id
     and r.agency_id = v.agency_id and r.visit_id = v.id;
  delete from public.visit_tasks x
   using public.visits v
   where v.agency_id = v_agency and v.client_id = v_client.id
     and x.agency_id = v.agency_id and x.visit_id = v.id;
  -- Visit events (migration 28), before their visits.
  delete from public.visit_events e
   using public.visits v
   where v.agency_id = v_agency and v.client_id = v_client.id
     and e.agency_id = v.agency_id and e.visit_id = v.id;
  -- Visits (migration 23).
  delete from public.visits v where v.agency_id = v_agency and v.client_id = v_client.id;
  -- The client's usual tasks (migration 33), after the visit tasks copied from them.
  delete from public.client_tasks t where t.agency_id = v_agency and t.client_id = v_client.id;
  perform set_config('kharis.erasing_client', '', true);
  -- The carer's copy of the client's details (migration 25).
  delete from public.carer_client_details d where d.agency_id = v_agency and d.client_id = v_client.id;
  -- Held records are emptied, not deleted (migration 21).
  update public.held_records h
     set payload = null, client_id = null, dismiss_note = null
   where h.agency_id = v_agency and h.client_id = v_client.id;

  delete from public.clients c where c.id = v_client.id;
  perform private.record_audit(v_agency, 'operator', null, 'client.erased', 'client', v_client.id,
    jsonb_build_object('request_ref', p_request_ref));
end $$;

-- 3. Open the upload door (migration 32), now that both rules above exist.
grant execute on function public.submit_task_result(uuid, uuid, uuid, uuid, uuid, text, text, uuid, timestamptz)
  to authenticated;

commit;
