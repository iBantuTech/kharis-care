-- Kharis Care migration 37: erasing a client also erases their visit notes
-- and the extras of their visit events; the event door gains three extra
-- facts; then both upload doors open (Task 18b, Phase 1). Rules: backend/docs/visit-notes.md, visits.md, clients.md.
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
-- Replaced too:
--   public.submit_visit_event   the 10-argument version is dropped and made
--     again with three optional arguments at the end (device id, reason for no
--     location, mock location), each empty by default, so the calls of older
--     phone builds work unchanged. Two versions side by side would make those
--     calls ambiguous. The extras are cleaned, never a reason to hold: an
--     unknown reason becomes 'other', a reason sent with a location is dropped
--     (the owner, 2026-12-21). It is swapped here, after erase_client deletes
--     extras and in the same transaction as its grant, so there is never a
--     moment when a phone finds no door to call (review fix).
-- Last, with erasure in place, signed-in users may call submit_visit_note
-- (migration 36) and the new submit_visit_event.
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

-- 2. submit_visit_event (latest: migration 32), with three optional facts at
--    the end. The old 10-argument version goes first. Other connections keep
--    seeing the old version, with its grant, until this file commits.
drop function public.submit_visit_event(uuid, uuid, uuid, uuid, text, timestamptz,
                                        numeric, numeric, numeric, boolean);

create function public.submit_visit_event(
  p_id                   uuid,
  p_agency_id            uuid,
  p_membership_id        uuid,
  p_visit_id             uuid,
  p_kind                 text,
  p_occurred_at          timestamptz,
  p_latitude             numeric,
  p_longitude            numeric,
  p_accuracy_m           numeric,
  p_location_unavailable boolean,
  -- New in migration 36. Empty when an older phone build does not send them.
  p_device_id            uuid    default null,
  p_location_reason      text    default null,
  p_is_mock              boolean default null
)
returns jsonb language plpgsql security definer set search_path = ''
as $$
declare
  v_uid        uuid := (select auth.uid());
  v_actor      public.memberships;
  v_visit      public.visits;
  v_client_id  uuid;
  v_payload    jsonb;
  v_held       public.held_records;
  v_reason     text;
  v_constraint text;
  -- The reason for no location, cleaned: a reason sent with a location (or
  -- with no clear answer) is dropped, an unknown one becomes 'other'. The
  -- extras never hold an event.
  v_loc_reason text := case
    when p_location_reason is null or p_location_unavailable is distinct from true then null
    when p_location_reason in ('permission_denied', 'location_off', 'timed_out', 'no_provider', 'other')
      then p_location_reason
    else 'other'
  end;
begin
  if v_uid is null then
    raise exception 'You must be signed in to send a record';
  end if;

  -- 1. READ COMMITTED, so every read below sees the latest committed rows.
  perform private.assert_read_committed();

  -- 2. Refusals. The caller's membership, whatever its status.
  select * into v_actor from public.memberships m where m.user_id = v_uid;
  if not found then
    raise exception 'You are not a member of an agency';
  end if;
  -- Tampering: a record that claims another member or another agency.
  if p_membership_id is distinct from v_actor.id
     or p_agency_id is distinct from v_actor.agency_id then
    raise exception 'You can only send records as yourself, in your own agency';
  end if;
  if p_id is null then
    raise exception 'A record id is required';
  end if;
  v_payload := jsonb_build_object(
    'id', p_id, 'agency_id', p_agency_id, 'membership_id', p_membership_id,
    'visit_id', p_visit_id, 'kind', p_kind, 'occurred_at', p_occurred_at,
    'latitude', p_latitude, 'longitude', p_longitude, 'accuracy_m', p_accuracy_m,
    'location_unavailable', p_location_unavailable)
    -- The extras only when the phone sent them, so a held record from an older
    -- build looks exactly as before.
    || jsonb_strip_nulls(jsonb_build_object(
         'device_id', p_device_id, 'location_reason', v_loc_reason, 'is_mock', p_is_mock));
  if octet_length(v_payload::text) > 4096 then
    raise exception 'This record is too large to send';
  end if;

  -- 3. The author lock: one author's uploads run one at a time.
  perform pg_advisory_xact_lock(hashtextextended('held_records:' || v_actor.id::text, 0));

  -- 4. Already stored for this author: counts as done.
  if exists (select 1 from public.visit_events e
              where e.id = p_id
                and e.agency_id = v_actor.agency_id
                and e.membership_id = v_actor.id) then
    return jsonb_build_object('outcome', 'duplicate', 'reason_code', null);
  end if;

  -- 5. Already held (whatever its decision).
  select * into v_held from public.held_records h
   where h.agency_id = v_actor.agency_id
     and h.target_table = 'visit_events'
     and h.record_id = p_id;
  if found then
    if v_held.membership_id <> v_actor.id then
      raise exception 'This record id is already in use';
    end if;
    return jsonb_build_object('outcome', 'already_held', 'reason_code', v_held.reason_code);
  end if;

  -- 6. Re-read the author after the author lock. An active author goes
  --    through the write fence before any other row is locked: a non-carer
  --    takes the agency lock, then the author is re-read with a fresh
  --    snapshot and held until commit. A carer promoted in between has
  --    skipped the agency lock, so their record is held.
  select * into v_actor from public.memberships m where m.id = v_actor.id;
  if not found then
    raise exception 'You are not a member of an agency';
  end if;
  if v_actor.status <> 'active' then
    v_reason := 'author_not_active';
  else
    if v_actor.role <> 'carer' then
      perform pg_advisory_xact_lock(hashtextextended(v_actor.agency_id::text, 0));
    end if;
    perform 1 from public.memberships m
     where m.id = v_actor.id
       and m.user_id = v_uid
       and m.agency_id = v_actor.agency_id
       and m.status = 'active'
       and (v_actor.role <> 'carer' or m.role = 'carer')
     for share;
    if not found then
      v_reason := 'access_changed';
    end if;
  end if;
  -- A contained agency has no active member left.
  if v_reason is not null
     and not exists (select 1 from public.memberships m
                      where m.agency_id = v_actor.agency_id and m.status = 'active') then
    v_reason := 'agency_contained';
  end if;

  -- 7. The visit, only within the author's agency: its client first, then the
  --    visit itself (see the header). A visit never changes client. After an
  --    erasure neither is found.
  select v.client_id into v_client_id from public.visits v
   where v.id = p_visit_id and v.agency_id = v_actor.agency_id;
  if found then
    perform 1 from public.clients c
     where c.id = v_client_id and c.agency_id = v_actor.agency_id
     for key share;
    select * into v_visit from public.visits v
     where v.id = p_visit_id and v.agency_id = v_actor.agency_id
     for share;
    if not found then
      v_client_id := null;
    end if;
  end if;

  -- 8. Decide what is wrong, if anything.
  if v_reason is null then
    if p_visit_id is null
       or not private.visit_event_is_valid(p_kind, p_occurred_at, p_latitude,
                                           p_longitude, p_accuracy_m, p_location_unavailable) then
      v_reason := 'invalid_record';
    elsif v_visit.id is null or v_visit.assigned_member_id <> v_actor.id then
      v_reason := 'visit_not_assigned';
    elsif exists (select 1 from public.visit_events e where e.id = p_id) then
      -- The id belongs to another member's event.
      v_reason := 'invalid_record';
    elsif exists (select 1 from public.visit_events e
                   where e.agency_id = v_actor.agency_id
                     and e.visit_id = v_visit.id and e.kind = p_kind) then
      v_reason := 'already_recorded';
    else
      -- 9. Store it, with its extras if the phone sent any. If another event
      --    took the same id or the same place at the same moment, this one is
      --    held instead of lost.
      begin
        insert into public.visit_events
          (id, agency_id, visit_id, membership_id, kind, occurred_at,
           latitude, longitude, accuracy_m, location_unavailable)
        values
          (p_id, v_actor.agency_id, v_visit.id, v_actor.id, p_kind, p_occurred_at,
           p_latitude, p_longitude, p_accuracy_m, p_location_unavailable);
        if p_device_id is not null or v_loc_reason is not null or p_is_mock is not null then
          insert into public.visit_event_extras
            (event_id, agency_id, device_id, location_reason, is_mock)
          values
            (p_id, v_actor.agency_id, p_device_id, v_loc_reason, p_is_mock);
        end if;
        return jsonb_build_object('outcome', 'stored', 'reason_code', null);
      exception when unique_violation then
        get stacked diagnostics v_constraint = constraint_name;
        v_reason := case when v_constraint = 'visit_events_visit_kind_key'
                         then 'already_recorded' else 'invalid_record' end;
      end;
    end if;
  end if;

  -- 10. Hold it. At most 500 held rows per author, all kinds together; over
  --     that the phone keeps the record waiting and sends it again later.
  if (select count(*) from public.held_records h
       where h.agency_id = v_actor.agency_id
         and h.membership_id = v_actor.id
         and h.status = 'held') >= 500 then
    raise exception 'Too many records are waiting for a decision; this one will be sent again later';
  end if;

  -- With no known visit there is no client to link to, so an erasure could
  -- never find the location (it may be an erased client's home). It is held
  -- without it; who, when and which visit stay (the owner, 2026-12-18).
  if v_client_id is null
     and (p_latitude is not null or p_longitude is not null or p_accuracy_m is not null) then
    v_payload := (v_payload - 'latitude' - 'longitude' - 'accuracy_m')
                 || jsonb_build_object('location_removed', true);
  end if;
  -- For the same reason a kind that is not one of our codes is left out. The
  -- extras need nothing here: they are an id, one of our codes and a yes/no.
  if v_client_id is null and p_kind not in ('check_in', 'check_out') then
    v_payload := (v_payload - 'kind') || jsonb_build_object('text_removed', true);
  end if;

  -- The author lock rules out a repeat by this author, so a conflict here is
  -- another member's record that took the same id at the same moment.
  insert into public.held_records
    (agency_id, membership_id, target_table, record_id, payload, client_id, reason_code)
  values
    (v_actor.agency_id, v_actor.id, 'visit_events', p_id, v_payload, v_client_id, v_reason)
  on conflict on constraint held_records_record_key do nothing
  returning * into v_held;
  if not found then
    raise exception 'This record id is already in use';
  end if;

  perform private.record_audit(v_actor.agency_id, 'app', v_actor.id,
    'held_record.created', 'held_record', v_held.id,
    jsonb_build_object('reason_code', v_reason, 'target_table', 'visit_events',
                       'record_id', p_id));

  return jsonb_build_object('outcome', 'held', 'reason_code', v_reason);
end $$;

-- Opened by the grant at the end of this file.
revoke all on function public.submit_visit_event(uuid, uuid, uuid, uuid, text, timestamptz,
                                                 numeric, numeric, numeric, boolean,
                                                 uuid, text, boolean)
  from public, anon, authenticated;

-- 3. Open both upload doors, now that erasure covers them.
grant execute on function public.submit_visit_note(uuid, uuid, uuid, uuid, text, uuid, timestamptz)
  to authenticated;
grant execute on function public.submit_visit_event(uuid, uuid, uuid, uuid, text, timestamptz,
                                                    numeric, numeric, numeric, boolean,
                                                    uuid, text, boolean)
  to authenticated;

commit;
