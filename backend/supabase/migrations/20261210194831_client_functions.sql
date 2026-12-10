-- Kharis Care migration 12: the client functions.
-- Rules: backend/docs/clients.md. Audit catalogue: backend/docs/audit-events.md.
--
-- Signed-in staff change clients only through four functions: add_client,
-- update_client_details, set_client_status and change_client_responsible.
-- Each follows the member-function pattern: READ COMMITTED, the caller checked
-- before the agency lock (a carer or deactivated member never takes it), the
-- lock, a fresh re-read of the caller FOR SHARE, the client locked FOR UPDATE
-- within the caller's agency, authority taken from the locked chain, the
-- change, then one audit event in the same transaction.
--
-- Authority: the caller may act on a client when the client's responsible
-- person is the caller or anyone below them in the staff tree (the caller is
-- on the responsible person's locked chain). A responsible person chosen by
-- the caller must likewise be the caller or below them, active, and not a
-- carer. Unknown clients, other agencies' clients and clients outside the
-- caller's branch get the same error, so nobody can tell whether one exists.
--
-- No function here deletes a client for the app. private.erase_client is the
-- one way to delete one: operators only, discharged clients only, with a
-- written request reference.
--
-- The Supabase CLI does not wrap a migration in a transaction, so this file
-- opens and commits its own: it applies all-or-nothing.
begin;

-- 1. assert_client_fields: the field checks shared by add_client and
--    update_client_details, with plain messages. Blank optional fields have
--    already been turned into empty (null) by the caller. The table's checks
--    stay as the safety net.
create function private.assert_client_fields(
  p_display_name   text,
  p_preferred_name text,
  p_date_of_birth  date,
  p_address_line1  text,
  p_address_line2  text,
  p_town           text,
  p_postcode       text,
  p_latitude       numeric,
  p_longitude      numeric
)
returns void language plpgsql stable set search_path = ''
as $$
begin
  if p_display_name is null or p_display_name !~ '\S' then
    raise exception 'A name is required';
  end if;
  if char_length(p_display_name) > 200 then
    raise exception 'A name can be at most 200 characters';
  end if;
  if char_length(p_preferred_name) > 200 then
    raise exception 'A preferred name can be at most 200 characters';
  end if;
  if p_date_of_birth is null then
    raise exception 'A date of birth is required';
  end if;
  if p_date_of_birth > current_date then
    raise exception 'A date of birth cannot be in the future';
  end if;
  if p_address_line1 is null or p_address_line1 !~ '\S' then
    raise exception 'An address is required';
  end if;
  if char_length(p_address_line1) > 200 or char_length(p_address_line2) > 200 then
    raise exception 'An address line can be at most 200 characters';
  end if;
  if p_town is null or p_town !~ '\S' then
    raise exception 'A town is required';
  end if;
  if char_length(p_town) > 200 then
    raise exception 'A town can be at most 200 characters';
  end if;
  if p_postcode is null or p_postcode !~ '\S' then
    raise exception 'A postcode is required';
  end if;
  if char_length(p_postcode) > 12 then
    raise exception 'A postcode can be at most 12 characters';
  end if;
  if (p_latitude is null) <> (p_longitude is null) then
    raise exception 'Give both latitude and longitude, or neither';
  end if;
  if p_latitude not between -90 and 90 then
    raise exception 'Latitude must be between -90 and 90';
  end if;
  if p_longitude not between -180 and 180 then
    raise exception 'Longitude must be between -180 and 180';
  end if;
end $$;
revoke all on function private.assert_client_fields(text, text, date, text, text, text, text, numeric, numeric)
  from public, anon, authenticated;

-- 2. add_client: an active coordinator or above adds a client. The
--    responsible person is the caller or someone below them, active, not a
--    carer. Status starts as active. Records client.added.
create function public.add_client(
  p_display_name          text,
  p_preferred_name        text,
  p_date_of_birth         date,
  p_address_line1         text,
  p_address_line2         text,
  p_town                  text,
  p_postcode              text,
  p_latitude              numeric,
  p_longitude             numeric,
  p_responsible_member_id uuid
)
returns uuid language plpgsql security definer set search_path = ''
as $$
declare
  v_uid       uuid := (select auth.uid());
  v_actor     public.memberships;
  v_link      record;
  v_in_branch boolean := false;
  v_role      public.app_role;
  v_status    text;
  v_preferred text := case when p_preferred_name ~ '\S' then p_preferred_name end;
  v_line2     text := case when p_address_line2 ~ '\S' then p_address_line2 end;
  v_id        uuid;
begin
  if v_uid is null then
    raise exception 'You must be signed in to add a client';
  end if;
  perform private.assert_client_fields(p_display_name, v_preferred, p_date_of_birth,
    p_address_line1, v_line2, p_town, p_postcode, p_latitude, p_longitude);
  if p_responsible_member_id is null then
    raise exception 'A responsible person is required';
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
    raise exception 'Your role cannot add clients';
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

  -- 4. The responsible person: in the actor's agency (locked with the agency
  --    filter, so no row of another agency is ever locked), then their locked
  --    chain. Their role and status come from its first row (depth 0).
  perform 1 from public.memberships m
   where m.id = p_responsible_member_id and m.agency_id = v_actor.agency_id
   for share;
  if not found then
    raise exception 'That person is not in your branch';
  end if;
  for v_link in
    select * from private.lock_chain(p_responsible_member_id) c order by c.depth
  loop
    if v_link.depth = 0 then
      v_role   := v_link.role;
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
    raise exception 'That person is not active, so they cannot be responsible for a client';
  end if;
  if v_role = 'carer' then
    raise exception 'A carer cannot be responsible for a client';
  end if;

  insert into public.clients
    (agency_id, display_name, preferred_name, date_of_birth, address_line1,
     address_line2, town, postcode, latitude, longitude, status, responsible_member_id)
  values
    (v_actor.agency_id, p_display_name, v_preferred, p_date_of_birth, p_address_line1,
     v_line2, p_town, p_postcode, p_latitude, p_longitude, 'active', p_responsible_member_id)
  returning id into v_id;
  perform private.record_audit(v_actor.agency_id, 'app', v_actor.id, 'client.added', 'client', v_id,
    jsonb_build_object('responsible', p_responsible_member_id, 'status', 'active'));
  return v_id;
end $$;

-- 3. update_client_details: the client's responsible person, or anyone above
--    them, replaces the nine detail fields. Only changed fields are recorded,
--    by column name, never by value. A call that changes nothing changes no
--    row and writes no event. Records client.updated.
create function public.update_client_details(
  p_client_id      uuid,
  p_display_name   text,
  p_preferred_name text,
  p_date_of_birth  date,
  p_address_line1  text,
  p_address_line2  text,
  p_town           text,
  p_postcode       text,
  p_latitude       numeric,
  p_longitude      numeric
)
returns void language plpgsql security definer set search_path = ''
as $$
declare
  v_uid       uuid := (select auth.uid());
  v_actor     public.memberships;
  v_client    public.clients;
  v_preferred text := case when p_preferred_name ~ '\S' then p_preferred_name end;
  v_line2     text := case when p_address_line2 ~ '\S' then p_address_line2 end;
  v_lat       numeric;
  v_lng       numeric;
  v_fields    text[];
begin
  if v_uid is null then
    raise exception 'You must be signed in to change a client';
  end if;
  perform private.assert_client_fields(p_display_name, v_preferred, p_date_of_birth,
    p_address_line1, v_line2, p_town, p_postcode, p_latitude, p_longitude);
  -- Stored to 6 decimal places: compare as stored, so resending the same
  -- point is not a change.
  v_lat := round(p_latitude, 6);
  v_lng := round(p_longitude, 6);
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
    raise exception 'You cannot change this client';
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

  -- 4. Lock the client, only within the actor's agency.
  select * into v_client from public.clients c
   where c.id = p_client_id and c.agency_id = v_actor.agency_id
   for update;
  if not found then
    raise exception 'You cannot change this client';
  end if;

  -- 5. Allowed: the actor is the responsible person or above them, in the
  --    responsible person's locked chain.
  if not exists (select 1 from private.lock_chain(v_client.responsible_member_id) c
                  where c.membership_id = v_actor.id) then
    raise exception 'You cannot change this client';
  end if;

  -- 6. Which fields change (column names, in table order).
  v_fields := array_remove(array[
    case when v_client.display_name   is distinct from p_display_name   then 'display_name'   end,
    case when v_client.preferred_name is distinct from v_preferred      then 'preferred_name' end,
    case when v_client.date_of_birth  is distinct from p_date_of_birth  then 'date_of_birth'  end,
    case when v_client.address_line1  is distinct from p_address_line1  then 'address_line1'  end,
    case when v_client.address_line2  is distinct from v_line2          then 'address_line2'  end,
    case when v_client.town           is distinct from p_town           then 'town'           end,
    case when v_client.postcode       is distinct from p_postcode       then 'postcode'       end,
    case when v_client.latitude       is distinct from v_lat            then 'latitude'       end,
    case when v_client.longitude      is distinct from v_lng            then 'longitude'      end
  ], null);
  if cardinality(v_fields) = 0 then
    return;  -- nothing changed: no update, no event
  end if;

  update public.clients c
     set display_name   = p_display_name,
         preferred_name = v_preferred,
         date_of_birth  = p_date_of_birth,
         address_line1  = p_address_line1,
         address_line2  = v_line2,
         town           = p_town,
         postcode       = p_postcode,
         latitude       = v_lat,
         longitude      = v_lng
   where c.id = v_client.id;
  perform private.record_audit(v_actor.agency_id, 'app', v_actor.id, 'client.updated', 'client', v_client.id,
    jsonb_build_object('fields', to_jsonb(v_fields)));
end $$;

-- 4. set_client_status: same authority as update_client_details. Any move
--    between the three statuses is allowed, including discharged back to
--    active or on_hold (people come back). Records client.status_changed.
create function public.set_client_status(p_client_id uuid, p_status text)
returns void language plpgsql security definer set search_path = ''
as $$
declare
  v_uid    uuid := (select auth.uid());
  v_actor  public.memberships;
  v_client public.clients;
begin
  if v_uid is null then
    raise exception 'You must be signed in to change a client';
  end if;
  if p_status is null or p_status not in ('active', 'on_hold', 'discharged') then
    raise exception 'Unknown status';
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
    raise exception 'You cannot change this client';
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

  -- 4. Lock the client, only within the actor's agency.
  select * into v_client from public.clients c
   where c.id = p_client_id and c.agency_id = v_actor.agency_id
   for update;
  if not found then
    raise exception 'You cannot change this client';
  end if;

  -- 5. Allowed: the actor is the responsible person or above them.
  if not exists (select 1 from private.lock_chain(v_client.responsible_member_id) c
                  where c.membership_id = v_actor.id) then
    raise exception 'You cannot change this client';
  end if;
  if v_client.status = p_status then
    raise exception 'This client already has that status';
  end if;

  update public.clients c set status = p_status where c.id = v_client.id;
  perform private.record_audit(v_actor.agency_id, 'app', v_actor.id, 'client.status_changed', 'client', v_client.id,
    jsonb_build_object('from_status', v_client.status, 'to_status', p_status));
end $$;

-- 5. change_client_responsible: the caller must have the client's current
--    responsible person in their branch (themselves included), and the new
--    one too; the new one must be active and not a carer. The current
--    person's chain is locked first, then the new person's.
--    Records client.responsible_changed.
create function public.change_client_responsible(p_client_id uuid, p_new_responsible_id uuid)
returns void language plpgsql security definer set search_path = ''
as $$
declare
  v_uid       uuid := (select auth.uid());
  v_actor     public.memberships;
  v_client    public.clients;
  v_link      record;
  v_in_branch boolean := false;
  v_role      public.app_role;
  v_status    text;
begin
  if v_uid is null then
    raise exception 'You must be signed in to change a client';
  end if;
  if p_new_responsible_id is null then
    raise exception 'A responsible person is required';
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
    raise exception 'You cannot change this client';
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

  -- 4. Lock the client, only within the actor's agency.
  select * into v_client from public.clients c
   where c.id = p_client_id and c.agency_id = v_actor.agency_id
   for update;
  if not found then
    raise exception 'You cannot change this client';
  end if;

  -- 5. Allowed: the actor is the current responsible person or above them.
  if not exists (select 1 from private.lock_chain(v_client.responsible_member_id) c
                  where c.membership_id = v_actor.id) then
    raise exception 'You cannot change this client';
  end if;
  if v_client.responsible_member_id = p_new_responsible_id then
    raise exception 'This client already has that responsible person';
  end if;

  -- 6. The new responsible person: in the actor's agency (locked with the
  --    agency filter), then their locked chain.
  perform 1 from public.memberships m
   where m.id = p_new_responsible_id and m.agency_id = v_actor.agency_id
   for share;
  if not found then
    raise exception 'That person is not in your branch';
  end if;
  for v_link in
    select * from private.lock_chain(p_new_responsible_id) c order by c.depth
  loop
    if v_link.depth = 0 then
      v_role   := v_link.role;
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
    raise exception 'That person is not active, so they cannot be responsible for a client';
  end if;
  if v_role = 'carer' then
    raise exception 'A carer cannot be responsible for a client';
  end if;

  update public.clients c set responsible_member_id = p_new_responsible_id where c.id = v_client.id;
  perform private.record_audit(v_actor.agency_id, 'app', v_actor.id, 'client.responsible_changed', 'client', v_client.id,
    jsonb_build_object('from_responsible', v_client.responsible_member_id,
                       'to_responsible', p_new_responsible_id));
end $$;

-- 6. erase_client: the operator's one way to delete a client, after a written
--    erasure request. Whether a record may legally be erased is for the
--    data-protection adviser, not this function. Service role and SQL editor
--    only. Discharged clients only. The request reference (for example
--    ERASE-2027-001) is kept in the audit log; the letter itself is kept
--    outside the database. Never put a name in the reference.
--    Records client.erased (operator, no actor).
create function private.erase_client(p_client_id uuid, p_request_ref text)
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
  -- (No table points at clients yet.)

  delete from public.clients c where c.id = v_client.id;
  perform private.record_audit(v_agency, 'operator', null, 'client.erased', 'client', v_client.id,
    jsonb_build_object('request_ref', p_request_ref));
end $$;

-- 7. Grants. The four app functions: signed-in users only. erase_client:
--    the service role only. The field helper: nobody through the API.
revoke all on function public.add_client(text, text, date, text, text, text, text, numeric, numeric, uuid)
  from public, anon;
grant execute on function public.add_client(text, text, date, text, text, text, text, numeric, numeric, uuid)
  to authenticated;
revoke all on function public.update_client_details(uuid, text, text, date, text, text, text, text, numeric, numeric)
  from public, anon;
grant execute on function public.update_client_details(uuid, text, text, date, text, text, text, text, numeric, numeric)
  to authenticated;
revoke all on function public.set_client_status(uuid, text) from public, anon;
grant execute on function public.set_client_status(uuid, text) to authenticated;
revoke all on function public.change_client_responsible(uuid, uuid) from public, anon;
grant execute on function public.change_client_responsible(uuid, uuid) to authenticated;
revoke all on function private.erase_client(uuid, text) from public, anon, authenticated;
grant execute on function private.erase_client(uuid, text) to service_role;

commit;
