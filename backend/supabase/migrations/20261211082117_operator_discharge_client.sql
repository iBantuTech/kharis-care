-- Kharis Care migration 17: the operator's discharge of a client.
-- Rules: backend/docs/clients.md (operator routes), backend/docs/audit-events.md.
--
-- private.discharge_client lets platform staff discharge a client when nobody
-- inside the agency can (for example after the agency was contained: every
-- member is deactivated). It works for a client of any agency (decided by the
-- user on 2026-12-11): there is no "contained" flag to test, and the
-- reference and the audit event leave the paper trail.
--
-- It sets status = 'discharged' and nothing else (updated_at follows by the
-- shared trigger). The commit-time responsible-person rule (clients_responsible)
-- fires only on a change of responsible_member_id or agency_id, so a status
-- change never trips it, even when the responsible person was deactivated by
-- containment.
--
-- Records client.operator_discharged (operator, no actor). A new action on
-- purpose: client.status_changed keeps its fixed keys.
--
-- The Supabase CLI does not wrap a migration in a transaction, so this file
-- opens and commits its own: it applies all-or-nothing.
begin;

create function private.discharge_client(p_client_id uuid, p_request_ref text)
returns void language plpgsql security definer set search_path = ''
as $$
declare
  v_agency uuid;
  v_client public.clients;
begin
  perform private.assert_read_committed();
  if p_request_ref is null or p_request_ref !~ '^[A-Z0-9-]{3,40}$' then
    raise exception 'A request reference such as DISCH-2027-001 is required';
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
  if v_client.status = 'discharged' then
    raise exception 'This client is already discharged';
  end if;

  -- 2. Discharge, and leave the record.
  update public.clients c set status = 'discharged' where c.id = v_client.id;
  perform private.record_audit(v_agency, 'operator', null, 'client.operator_discharged', 'client', v_client.id,
    jsonb_build_object('from_status', v_client.status, 'request_ref', p_request_ref));
end $$;

-- Grants: the service role only, like erase_client.
revoke all on function private.discharge_client(uuid, text) from public, anon, authenticated;
grant execute on function private.discharge_client(uuid, text) to service_role;

commit;
