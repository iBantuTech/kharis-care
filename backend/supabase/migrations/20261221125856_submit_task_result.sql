-- Kharis Care migration 32: the upload door for task results, and the held
-- shelf extended to them (Task 18, Phase 1).
-- Rules: backend/docs/care-tasks.md and backend/docs/held-records.md.
--
-- What a carer did with a task is never dropped: submit_task_result files it
-- in public.visit_task_results, or HOLDS it in public.held_records with a
-- reason, for someone above the author to decide. Same locks in the same order
-- as submit_visit_event (migration 27): the author lock, the agency lock (an
-- active non-carer only), the author's row, the visit's client, the visit. So
-- a result either arrives before an erasure or a cancellation, or sees it.
--
-- Replaced by exact copies of migration 27 plus a small change:
--   public.submit_visit_event   the held limit is 500 per author, not 100 (the
--     owner, 2026-12-21: a day is about 80 records, and a deactivated carer
--     may have been offline for days). The throwaway submit_probe_note stays
--     at 100. All kinds of held record count together. And with no known
--     client, a kind that is not one of our codes is not kept (see part 3).
--   public.accept_held_record   one more branch, for task results.
-- dismiss_held_record needs no change: it never looks at the kind of record.
--
-- Nobody may call the new door yet: migration 33 opens it, after cancel_visit
-- and erase_client respect task results.
--
-- The Supabase CLI does not wrap a migration in a transaction, so this file
-- opens and commits its own: it applies all-or-nothing.
begin;

-- 1. The shelf takes task results. The reason codes stay as they are.
alter table public.held_records
  drop constraint held_records_target_table_check,
  add constraint held_records_target_table_check
    check (target_table in ('sync_probe', 'visit_events', 'visit_task_results'));

-- 2. The content rules of a task result, in one place for the door and for
--    accept. The same rules as the table's checks. A missing value that is
--    needed gives false.
create function private.task_result_is_valid(
  p_outcome     text,
  p_reason      text,
  p_occurred_at timestamptz
)
returns boolean language sql immutable set search_path = ''
as $$
  select coalesce(
    isfinite(p_occurred_at)
    and case p_outcome
          when 'done' then p_reason is null
          when 'not_done' then p_reason in ('client_declined', 'client_unwell', 'client_unavailable',
                                            'not_needed_today', 'could_not_complete', 'other')
          else false
        end,
    false)
$$;
revoke all on function private.task_result_is_valid(text, text, timestamptz)
  from public, anon, authenticated;

-- 3. submit_task_result: the one upload door for visit_task_results. It takes
--    exactly what the phone recorded. Result, as the other doors:
--      {"outcome": "stored" | "duplicate" | "held" | "already_held",
--       "reason_code": <the hold reason, or null>}
--    No check-in is needed first. A result for a cancelled visit or a
--    withdrawn task is stored.
create function public.submit_task_result(
  p_id            uuid,
  p_agency_id     uuid,
  p_membership_id uuid,
  p_visit_id      uuid,
  p_visit_task_id uuid,
  p_outcome       text,
  p_reason        text,
  p_corrects      uuid,
  p_occurred_at   timestamptz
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
    'visit_id', p_visit_id, 'visit_task_id', p_visit_task_id, 'outcome', p_outcome,
    'reason', p_reason, 'corrects', p_corrects, 'occurred_at', p_occurred_at);
  if octet_length(v_payload::text) > 4096 then
    raise exception 'This record is too large to send';
  end if;

  -- 3. The author lock: one author's uploads run one at a time.
  perform pg_advisory_xact_lock(hashtextextended('held_records:' || v_actor.id::text, 0));

  -- 4. Already stored for this author: counts as done.
  if exists (select 1 from public.visit_task_results r
              where r.id = p_id
                and r.agency_id = v_actor.agency_id
                and r.membership_id = v_actor.id) then
    return jsonb_build_object('outcome', 'duplicate', 'reason_code', null);
  end if;

  -- 5. Already held (whatever its decision).
  select * into v_held from public.held_records h
   where h.agency_id = v_actor.agency_id
     and h.target_table = 'visit_task_results'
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

  -- 8. Decide what is wrong, if anything. A cancelled visit and a withdrawn
  --    task are fine: the care was given.
  if v_reason is null then
    if p_visit_id is null
       or p_visit_task_id is null
       or p_corrects is not distinct from p_id
       or not private.task_result_is_valid(p_outcome, p_reason, p_occurred_at) then
      v_reason := 'invalid_record';
    elsif v_visit.id is null or v_visit.assigned_member_id <> v_actor.id then
      v_reason := 'visit_not_assigned';
    elsif exists (select 1 from public.visit_task_results r where r.id = p_id) then
      -- The id belongs to another member's result.
      v_reason := 'invalid_record';
    elsif not exists (select 1 from public.visit_tasks x
                       where x.agency_id = v_actor.agency_id
                         and x.visit_id = v_visit.id and x.id = p_visit_task_id) then
      -- The task is not on this visit.
      v_reason := 'invalid_record';
    elsif p_corrects is not null
          and not exists (select 1 from public.visit_task_results r
                           where r.id = p_corrects
                             and r.agency_id = v_actor.agency_id
                             and r.visit_task_id = p_visit_task_id
                             and r.membership_id = v_actor.id) then
      -- It corrects nothing, another task's result or someone else's.
      v_reason := 'invalid_record';
    else
      -- 9. Store it. If another member's result took the same id at the same
      --    moment, this one is held instead of lost.
      begin
        insert into public.visit_task_results
          (id, agency_id, visit_id, visit_task_id, membership_id, outcome, reason,
           corrects, occurred_at)
        values
          (p_id, v_actor.agency_id, v_visit.id, p_visit_task_id, v_actor.id, p_outcome, p_reason,
           p_corrects, p_occurred_at);
        return jsonb_build_object('outcome', 'stored', 'reason_code', null);
      exception when unique_violation then
        v_reason := 'invalid_record';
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
  -- never find words about them. The app sends only codes; anything else in
  -- these two fields is left out. Known codes, ids and the time stay.
  if v_client_id is null then
    if p_outcome not in ('done', 'not_done') then
      v_payload := (v_payload - 'outcome') || jsonb_build_object('text_removed', true);
    end if;
    if p_reason not in ('client_declined', 'client_unwell', 'client_unavailable',
                        'not_needed_today', 'could_not_complete', 'other') then
      v_payload := (v_payload - 'reason') || jsonb_build_object('text_removed', true);
    end if;
  end if;

  -- The author lock rules out a repeat by this author, so a conflict here is
  -- another member's record that took the same id at the same moment.
  insert into public.held_records
    (agency_id, membership_id, target_table, record_id, payload, client_id, reason_code)
  values
    (v_actor.agency_id, v_actor.id, 'visit_task_results', p_id, v_payload, v_client_id, v_reason)
  on conflict on constraint held_records_record_key do nothing
  returning * into v_held;
  if not found then
    raise exception 'This record id is already in use';
  end if;

  perform private.record_audit(v_actor.agency_id, 'app', v_actor.id,
    'held_record.created', 'held_record', v_held.id,
    jsonb_build_object('reason_code', v_reason, 'target_table', 'visit_task_results',
                       'record_id', p_id));

  return jsonb_build_object('outcome', 'held', 'reason_code', v_reason);
end $$;

revoke all on function public.submit_task_result(uuid, uuid, uuid, uuid, uuid, text, text, uuid, timestamptz)
  from public, anon, authenticated;

-- 4. submit_visit_event (latest: migration 27): only the limit changes. Grants
--    are kept.
create or replace function public.submit_visit_event(
  p_id                   uuid,
  p_agency_id            uuid,
  p_membership_id        uuid,
  p_visit_id             uuid,
  p_kind                 text,
  p_occurred_at          timestamptz,
  p_latitude             numeric,
  p_longitude            numeric,
  p_accuracy_m           numeric,
  p_location_unavailable boolean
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
    'location_unavailable', p_location_unavailable);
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
      -- 9. Store it. If another event took the same id or the same place at
      --    the same moment, this one is held instead of lost.
      begin
        insert into public.visit_events
          (id, agency_id, visit_id, membership_id, kind, occurred_at,
           latitude, longitude, accuracy_m, location_unavailable)
        values
          (p_id, v_actor.agency_id, v_visit.id, v_actor.id, p_kind, p_occurred_at,
           p_latitude, p_longitude, p_accuracy_m, p_location_unavailable);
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
  -- For the same reason a kind that is not one of our codes is left out.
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

-- 5. accept_held_record (latest: migration 27): the same checks and the same
--    two branches, plus a branch for task results. Grants are kept.
create or replace function public.accept_held_record(p_held_id uuid)
returns void language plpgsql security definer set search_path = ''
as $$
declare
  v_uid         uuid := (select auth.uid());
  v_actor       public.memberships;
  v_held        public.held_records;
  -- A probe note.
  v_note        text;
  v_corrects    uuid;
  v_device_at   timestamptz;
  -- A visit event.
  v_visit_id    uuid;
  v_kind        text;
  v_occurred_at timestamptz;
  v_latitude    numeric;
  v_longitude   numeric;
  v_accuracy_m  numeric;
  v_unavailable boolean;
  v_visit       public.visits;
  v_client      public.clients;
  -- A task result (v_visit_id, v_occurred_at and v_corrects as above).
  v_task_id     uuid;
  v_outcome     text;
  v_result_why  text;
begin
  if v_uid is null then
    raise exception 'You must be signed in to decide a held record';
  end if;
  perform private.assert_read_committed();

  -- 1. Before the lock: only an active member who is not a carer goes on.
  select * into v_actor from public.memberships m where m.user_id = v_uid;
  if not found then
    raise exception 'You are not a member of an agency';
  end if;
  if v_actor.status <> 'active' then
    raise exception 'Your access changed while this request was running';
  end if;
  if v_actor.role = 'carer' then
    raise exception 'You cannot decide this record';
  end if;

  -- 2. The agency lock, before any row lock; then the actor, read fresh.
  perform pg_advisory_xact_lock(hashtextextended(v_actor.agency_id::text, 0));
  select * into v_actor from public.memberships m
   where m.id = v_actor.id
     and m.user_id = v_uid
     and m.agency_id = v_actor.agency_id
     and m.status = 'active'
     and m.role <> 'carer'
   for share;
  if not found then
    raise exception 'Your access changed while this request was running';
  end if;

  -- 3. The held record, only within the actor's agency.
  select * into v_held from public.held_records h
   where h.id = p_held_id and h.agency_id = v_actor.agency_id
   for update;
  if not found then
    raise exception 'You cannot decide this record';
  end if;

  -- 4. Allowed: anyone strictly above the author in the author's locked chain.
  if not exists (select 1 from private.lock_chain(v_held.membership_id) c
                  where c.membership_id = v_actor.id and c.depth > 0) then
    raise exception 'You cannot decide this record';
  end if;
  if v_held.status <> 'held' then
    raise exception 'This record was already decided';
  end if;

  -- 5. The content must still make a real record.
  if v_held.payload is null then
    raise exception 'This record''s content was erased; it can only be dismissed';
  end if;

  if v_held.target_table = 'sync_probe' then
    v_note      := v_held.payload->>'note';
    v_corrects  := (v_held.payload->>'corrects')::uuid;
    v_device_at := (v_held.payload->>'device_created_at')::timestamptz;
    if not coalesce(v_note ~ '\S', false)
       or char_length(v_note) > 200
       or v_device_at is null
       or v_corrects is not distinct from v_held.record_id
       or exists (select 1 from public.sync_probe s where s.id = v_held.record_id) then
      raise exception 'This record cannot be accepted as it is; dismiss it';
    end if;
    if v_corrects is not null
       and not exists (select 1 from public.sync_probe s
                        where s.id = v_corrects and s.agency_id = v_held.agency_id) then
      raise exception 'Accept the note it corrects first';
    end if;

    -- 6. Mark it accepted first (the writer fence checks for exactly this),
    --    then file it: the original author, id and device time, and the time
    --    the server first received it.
    update public.held_records h
       set status = 'accepted', decided_by = v_actor.id, decided_at = now()
     where h.id = v_held.id;
    insert into public.sync_probe
      (id, agency_id, membership_id, note, corrects, device_created_at, created_at)
    values
      (v_held.record_id, v_held.agency_id, v_held.membership_id, v_note, v_corrects,
       v_device_at, v_held.received_at);

  elsif v_held.target_table = 'visit_events' then
    v_visit_id    := (v_held.payload->>'visit_id')::uuid;
    v_kind        := v_held.payload->>'kind';
    v_occurred_at := (v_held.payload->>'occurred_at')::timestamptz;
    v_latitude    := (v_held.payload->>'latitude')::numeric;
    v_longitude   := (v_held.payload->>'longitude')::numeric;
    v_accuracy_m  := (v_held.payload->>'accuracy_m')::numeric;
    v_unavailable := (v_held.payload->>'location_unavailable')::boolean;
    -- The visit must exist; it may be cancelled.
    select * into v_visit from public.visits v
     where v.id = v_visit_id and v.agency_id = v_held.agency_id;
    if not private.visit_event_is_valid(v_kind, v_occurred_at, v_latitude,
                                        v_longitude, v_accuracy_m, v_unavailable)
       or v_visit.id is null
       or exists (select 1 from public.visit_events e where e.id = v_held.record_id) then
      raise exception 'This record cannot be accepted as it is; dismiss it';
    end if;
    -- Someone else's visit (cover): the client's branch must agree too.
    if v_visit.assigned_member_id <> v_held.membership_id then
      select * into v_client from public.clients c
       where c.id = v_visit.client_id and c.agency_id = v_held.agency_id
       for share;
      if not exists (select 1 from private.lock_chain(v_client.responsible_member_id) c
                      where c.membership_id = v_actor.id) then
        raise exception 'This visit belongs to another branch; someone above both must accept it';
      end if;
    end if;

    -- 6. Mark it accepted, then file it as a late entry: the original author,
    --    id and times, and the time the server first received it. The agency
    --    lock keeps the visit from being cancelled or erased meanwhile; only
    --    a carer's own upload can still take the same place, and then nothing
    --    here is kept.
    update public.held_records h
       set status = 'accepted', decided_by = v_actor.id, decided_at = now()
     where h.id = v_held.id;
    begin
      insert into public.visit_events
        (id, agency_id, visit_id, membership_id, kind, occurred_at, received_at,
         latitude, longitude, accuracy_m, location_unavailable, late_entry)
      values
        (v_held.record_id, v_held.agency_id, v_visit_id, v_held.membership_id, v_kind,
         v_occurred_at, v_held.received_at,
         v_latitude, v_longitude, v_accuracy_m, v_unavailable, true);
    exception when unique_violation then
      raise exception 'This visit already has a record of this kind; dismiss this one';
    end;

  elsif v_held.target_table = 'visit_task_results' then
    v_visit_id    := (v_held.payload->>'visit_id')::uuid;
    v_task_id     := (v_held.payload->>'visit_task_id')::uuid;
    v_outcome     := v_held.payload->>'outcome';
    v_result_why  := v_held.payload->>'reason';
    v_corrects    := (v_held.payload->>'corrects')::uuid;
    v_occurred_at := (v_held.payload->>'occurred_at')::timestamptz;
    -- The visit must exist and the task must be on it. The visit may be
    -- cancelled and the task withdrawn.
    select * into v_visit from public.visits v
     where v.id = v_visit_id and v.agency_id = v_held.agency_id;
    if v_visit.id is null
       or not private.task_result_is_valid(v_outcome, v_result_why, v_occurred_at)
       or v_corrects is not distinct from v_held.record_id
       or not exists (select 1 from public.visit_tasks x
                       where x.agency_id = v_held.agency_id
                         and x.visit_id = v_visit_id and x.id = v_task_id)
       or exists (select 1 from public.visit_task_results r where r.id = v_held.record_id) then
      raise exception 'This record cannot be accepted as it is; dismiss it';
    end if;
    -- Someone else's visit (cover): the client's branch must agree too.
    if v_visit.assigned_member_id <> v_held.membership_id then
      select * into v_client from public.clients c
       where c.id = v_visit.client_id and c.agency_id = v_held.agency_id
       for share;
      if not exists (select 1 from private.lock_chain(v_client.responsible_member_id) c
                      where c.membership_id = v_actor.id) then
        raise exception 'This visit belongs to another branch; someone above both must accept it';
      end if;
    end if;
    -- A correction needs the author's own earlier result of the same task.
    if v_corrects is not null then
      if not exists (select 1 from public.visit_task_results r
                      where r.id = v_corrects and r.agency_id = v_held.agency_id) then
        raise exception 'Accept the result it corrects first';
      end if;
      if not exists (select 1 from public.visit_task_results r
                      where r.id = v_corrects and r.agency_id = v_held.agency_id
                        and r.visit_task_id = v_task_id
                        and r.membership_id = v_held.membership_id) then
        raise exception 'This record cannot be accepted as it is; dismiss it';
      end if;
    end if;

    -- 6. Mark it accepted, then file it as a late entry: the original author,
    --    id and times, and the time the server first received it.
    update public.held_records h
       set status = 'accepted', decided_by = v_actor.id, decided_at = now()
     where h.id = v_held.id;
    begin
      insert into public.visit_task_results
        (id, agency_id, visit_id, visit_task_id, membership_id, outcome, reason,
         corrects, occurred_at, received_at, late_entry)
      values
        (v_held.record_id, v_held.agency_id, v_visit_id, v_task_id, v_held.membership_id,
         v_outcome, v_result_why, v_corrects, v_occurred_at, v_held.received_at, true);
    exception when unique_violation then
      raise exception 'This record cannot be accepted as it is; dismiss it';
    end;

  else
    -- A later record type needs its own branch here.
    raise exception 'This kind of record cannot be accepted yet';
  end if;

  perform private.record_audit(v_actor.agency_id, 'app', v_actor.id,
    'held_record.accepted', 'held_record', v_held.id,
    jsonb_build_object('reason_code', v_held.reason_code, 'record_id', v_held.record_id));
end $$;

commit;
