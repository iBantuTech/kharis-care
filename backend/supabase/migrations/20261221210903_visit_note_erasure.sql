-- Kharis Care migration 37: erasing a client also erases their visit notes
-- and the extras of their visit events; then both upload doors open (Task 18b,
-- Phase 1). Rules: backend/docs/visit-notes.md, visits.md, clients.md.
--
-- One function is replaced by an exact copy of its latest version (migration
-- 33) plus two deletes. It keeps its grants. No table, column or policy
-- changes.
--   private.erase_client: deletes the extras of the client's events (before
--     the events) and the client's notes (before the visits). Held notes are
--     already emptied by the step from migration 21, because the note door
--     fills their client_id; a note held without a client has no words.
-- cancel_visit does NOT change: a note does not prove care happened, so a
-- visit with notes can still be cancelled (the owner, 2026-12-21). The notes
-- stay and show against the cancelled visit.
-- Last, with erasure in place, signed-in users may call submit_visit_note and
-- the new submit_visit_event (migration 36).
--
-- The Supabase CLI does not wrap a migration in a transaction, so this file
-- opens and commits its own: it applies all-or-nothing.
begin;

-- 1. erase_client, with the new steps around the events and the visits.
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
  -- The guards on the six tables below allow a delete only while this setting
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
  -- The extras of the visit events (migration 37), before their events.
  delete from public.visit_event_extras x
   using public.visit_events e, public.visits v
   where v.agency_id = v_agency and v.client_id = v_client.id
     and e.agency_id = v.agency_id and e.visit_id = v.id
     and x.agency_id = e.agency_id and x.event_id = e.id;
  -- Visit events (migration 28), before their visits.
  delete from public.visit_events e
   using public.visits v
   where v.agency_id = v_agency and v.client_id = v_client.id
     and e.agency_id = v.agency_id and e.visit_id = v.id;
  -- Visit notes (migration 37), before their visits. A correction and the
  -- note it corrects go in the same statement.
  delete from public.visit_notes n
   using public.visits v
   where v.agency_id = v_agency and v.client_id = v_client.id
     and n.agency_id = v.agency_id and n.visit_id = v.id;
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

-- 2. Open both upload doors (migration 36), now that erasure covers them.
grant execute on function public.submit_visit_note(uuid, uuid, uuid, uuid, text, uuid, timestamptz)
  to authenticated;
grant execute on function public.submit_visit_event(uuid, uuid, uuid, uuid, text, timestamptz,
                                                    numeric, numeric, numeric, boolean,
                                                    uuid, text, boolean)
  to authenticated;

commit;
