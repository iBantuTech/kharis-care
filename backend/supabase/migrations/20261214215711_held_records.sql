-- Kharis Care migration 20: held records, the shelf and the upload door
-- (Task 13, Phase 0). Docs: backend/docs/held-records.md.
--
-- Golden rule (decided by the owner on 2026-12-14): a record a phone sends is
-- never dropped. The server either files it normally, or HOLDS it here, with a
-- reason code, for someone above the author in the staff tree to decide.
-- Care is never blocked: a refused record is held, not lost.
--
-- public.held_records is the shelf. Rows are never deleted, on any path. The
-- only changes allowed are a decision (held -> accepted or dismissed, made by
-- the decide functions of migration 21) and an erasure (payload, client_id
-- and dismiss_note emptied by private.erase_client, migration 21).
--
-- public.submit_probe_note is the one upload door for the throwaway
-- sync_probe table. It returns a small result the phone can read and raises
-- an error only for tampering, a caller with no membership, a missing id, an
-- oversized record, or a full shelf (100 held rows per author).
--
-- Locks, in this order, always:
--   1. the author lock: pg_advisory_xact_lock(hashtextextended('held_records:'
--      || <author membership id>, 0)). Always first. It makes one author's
--      uploads run one at a time, so a note retried after a lost answer can
--      never be both stored and held, and the per-author cap is exact. It can
--      only ever stall that author's own uploads. Taken here and, since
--      migration 21, by the sync_probe fence for an author's own direct insert.
--   2. the agency lock, only for an active non-carer author who is about to
--      write to sync_probe (the usual write fencing).
--   3. the author's membership row, FOR SHARE.
--
-- held_records is NOT in the powersync publication.
--
-- The Supabase CLI does not wrap a migration in a transaction, so this file
-- opens and commits its own: it applies all-or-nothing.

begin;

-- 1. The table.
create table public.held_records (
  -- The held record's own id. Managers decide by it.
  id             uuid primary key default gen_random_uuid(),
  -- The tenant wall.
  agency_id      uuid not null references public.agencies (id) on delete restrict,
  -- The author: the member whose phone sent the record.
  membership_id  uuid not null,
  -- Which kind of record this is. Real tables are added to the list later.
  target_table   text not null,
  -- The record's own id, made on the phone.
  record_id      uuid not null,
  -- The record exactly as the phone sent it. Emptied only by erasure.
  payload        jsonb,
  -- The client the record is about. Always empty for the probe.
  client_id      uuid,
  -- Why it was held.
  reason_code    text not null,
  -- Where the decision stands.
  status         text not null default 'held',
  -- When the server first received it.
  received_at    timestamptz not null default now(),
  -- Who decided, and when.
  decided_by     uuid,
  decided_at     timestamptz,
  -- Why it was dismissed, and optional words from the person who decided.
  dismiss_reason text,
  dismiss_note   text,

  -- A repeated upload is recognised.
  constraint held_records_record_key
    unique (agency_id, target_table, record_id),
  -- The author is a member of the same agency.
  constraint held_records_author_same_agency_fkey
    foreign key (agency_id, membership_id)
    references public.memberships (agency_id, id) on delete restrict,
  -- The client, if any, belongs to the same agency.
  constraint held_records_client_same_agency_fkey
    foreign key (agency_id, client_id)
    references public.clients (agency_id, id) on delete restrict,
  -- The person who decided is a member of the same agency.
  constraint held_records_decider_same_agency_fkey
    foreign key (agency_id, decided_by)
    references public.memberships (agency_id, id) on delete restrict,
  constraint held_records_target_table_check
    check (target_table in ('sync_probe')),
  constraint held_records_reason_code_check
    check (reason_code in ('author_not_active', 'access_changed',
                           'agency_contained', 'invalid_record')),
  constraint held_records_status_check
    check (status in ('held', 'accepted', 'dismissed')),
  -- A JSON object of at most 4096 bytes.
  constraint held_records_payload_check
    check (payload is null
           or (jsonb_typeof(payload) = 'object' and octet_length(payload::text) <= 4096)),
  constraint held_records_dismiss_reason_check
    check (dismiss_reason is null
           or dismiss_reason in ('entered_elsewhere', 'not_care_record',
                                 'cannot_use_as_sent', 'other')),
  -- 1 to 500 characters, at least one that is not a space.
  constraint held_records_dismiss_note_check
    check (dismiss_note is null
           or (dismiss_note ~ '\S' and char_length(dismiss_note) <= 500)),
  -- The decision columns match the status.
  constraint held_records_decision_check
    check ((status = 'held'
            and decided_by is null and decided_at is null
            and dismiss_reason is null and dismiss_note is null)
        or (status = 'accepted'
            and decided_by is not null and decided_at is not null
            and dismiss_reason is null and dismiss_note is null)
        or (status = 'dismissed'
            and decided_by is not null and decided_at is not null
            and dismiss_reason is not null))
);

-- 2. Indexes.
-- "My held records" and the per-author cap; also serves the author foreign key.
create index held_records_author_idx
  on public.held_records (agency_id, membership_id, status);
-- Erasure finds a client's held rows; also serves the client foreign key.
create index held_records_client_idx
  on public.held_records (agency_id, client_id) where client_id is not null;

-- 3. Protection on every path (postgres and the service role included):
--    never deleted or truncated; updated only by a decision or an erasure.
--    It does not block DROP TABLE.
create function private.held_records_guard()
returns trigger language plpgsql set search_path = ''
as $$
begin
  if tg_op in ('DELETE', 'TRUNCATE') then
    raise exception 'Held records cannot be deleted';
  end if;

  -- These never change.
  if new.id is distinct from old.id
     or new.agency_id is distinct from old.agency_id
     or new.membership_id is distinct from old.membership_id
     or new.target_table is distinct from old.target_table
     or new.record_id is distinct from old.record_id
     or new.reason_code is distinct from old.reason_code
     or new.received_at is distinct from old.received_at then
    raise exception 'Held records can only be decided or erased';
  end if;

  -- A decision: held -> accepted or dismissed. The content stays as it was;
  -- held_records_decision_check checks the decision columns.
  if old.status = 'held'
     and new.status in ('accepted', 'dismissed')
     and new.payload is not distinct from old.payload
     and new.client_id is not distinct from old.client_id then
    return new;
  end if;

  -- An erasure: a client's row loses its payload, client and note; the
  -- decision stays as it was.
  if old.client_id is not null
     and new.client_id is null
     and new.payload is null
     and new.dismiss_note is null
     and new.status is not distinct from old.status
     and new.decided_by is not distinct from old.decided_by
     and new.decided_at is not distinct from old.decided_at
     and new.dismiss_reason is not distinct from old.dismiss_reason then
    return new;
  end if;

  raise exception 'Held records can only be decided or erased';
end $$;

revoke all on function private.held_records_guard() from public, anon, authenticated;

create trigger held_records_guard_update_delete
  before update or delete on public.held_records
  for each row execute function private.held_records_guard();

create trigger held_records_no_truncate
  before truncate on public.held_records
  for each statement execute function private.held_records_guard();

-- 4. Row-level security and grants: signed-in users may only read. Nobody
--    writes through the API, the service role included (it may read).
alter table public.held_records enable row level security;

revoke all on public.held_records from anon, authenticated;
grant select on public.held_records to authenticated;
revoke insert, update, delete, truncate on public.held_records from service_role;

-- Read: an active member sees the held rows of themselves and everyone
-- beneath them in the staff tree. Peers, people lower down, other agencies,
-- deactivated callers, platform staff and anon see nothing.
create policy held_records_read on public.held_records for select to authenticated
  using (agency_id = (select private.current_agency_id())
         and membership_id in (select private.my_team_ids()));

-- 5. submit_probe_note: the one upload door for sync_probe. It takes exactly
--    what the phone would have inserted. Result:
--      {"outcome": "stored" | "duplicate" | "held" | "already_held",
--       "reason_code": <the hold reason, or null>}
create function public.submit_probe_note(
  p_id                uuid,
  p_agency_id         uuid,
  p_membership_id     uuid,
  p_note              text,
  p_corrects          uuid,
  p_device_created_at timestamptz
)
returns jsonb language plpgsql security definer set search_path = ''
as $$
declare
  v_uid     uuid := (select auth.uid());
  v_actor   public.memberships;
  v_payload jsonb;
  v_held    public.held_records;
  v_reason  text;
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
    'note', p_note, 'corrects', p_corrects, 'device_created_at', p_device_created_at);
  if octet_length(v_payload::text) > 4096 then
    raise exception 'This record is too large to send';
  end if;

  -- 3. The author lock (see the header).
  perform pg_advisory_xact_lock(hashtextextended('held_records:' || v_actor.id::text, 0));

  -- 4. Already stored for this author: counts as done.
  if exists (select 1 from public.sync_probe s
              where s.id = p_id
                and s.agency_id = v_actor.agency_id
                and s.membership_id = v_actor.id) then
    return jsonb_build_object('outcome', 'duplicate', 'reason_code', null);
  end if;

  -- 5. Already held (whatever its decision).
  select * into v_held from public.held_records h
   where h.agency_id = v_actor.agency_id
     and h.target_table = 'sync_probe'
     and h.record_id = p_id;
  if found then
    if v_held.membership_id <> v_actor.id then
      raise exception 'This record id is already in use';
    end if;
    return jsonb_build_object('outcome', 'already_held', 'reason_code', v_held.reason_code);
  end if;

  -- 6. Re-read the author after the author lock.
  select * into v_actor from public.memberships m where m.id = v_actor.id;
  if not found then
    raise exception 'You are not a member of an agency';
  end if;

  if v_actor.status <> 'active' then
    -- Not active: held. A contained agency has no active member left.
    v_reason := case when exists (select 1 from public.memberships m
                                   where m.agency_id = v_actor.agency_id
                                     and m.status = 'active')
                     then 'author_not_active' else 'agency_contained' end;

  elsif p_note is null
        or not coalesce(p_note ~ '\S', false)
        or char_length(p_note) > 200
        or p_device_created_at is null
        or p_corrects is not distinct from p_id
        or (p_corrects is not null
            and not exists (select 1 from public.sync_probe s
                             where s.id = p_corrects and s.agency_id = v_actor.agency_id))
        or exists (select 1 from public.sync_probe s where s.id = p_id) then
    -- 7. The record breaks a rule: held, so the bug is seen and nothing is lost.
    v_reason := 'invalid_record';

  else
    -- 8. The write fence: an active non-carer takes the agency lock; then the
    --    author is re-read with a fresh snapshot and held until commit. A
    --    carer promoted in between has skipped the agency lock, and the fence
    --    trigger would ask for it after this row lock (the wrong order, a
    --    possible deadlock), so their record is held (added after review).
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
      v_reason := case when exists (select 1 from public.memberships m
                                     where m.agency_id = v_actor.agency_id
                                       and m.status = 'active')
                       then 'access_changed' else 'agency_contained' end;
    else
      -- 9. Store it. The fence trigger on sync_probe checks it again. If
      --    another member's record took the same id at the same moment, the
      --    record is held instead of lost.
      begin
        insert into public.sync_probe
          (id, agency_id, membership_id, note, corrects, device_created_at)
        values
          (p_id, v_actor.agency_id, v_actor.id, p_note, p_corrects, p_device_created_at);
        return jsonb_build_object('outcome', 'stored', 'reason_code', null);
      exception when unique_violation then
        v_reason := 'invalid_record';
      end;
    end if;
  end if;

  -- Hold it. At most 100 held rows per author; over that the phone keeps the
  -- record waiting and sends it again later.
  if (select count(*) from public.held_records h
       where h.agency_id = v_actor.agency_id
         and h.membership_id = v_actor.id
         and h.status = 'held') >= 100 then
    raise exception 'Too many records are waiting for a decision; this one will be sent again later';
  end if;

  insert into public.held_records
    (agency_id, membership_id, target_table, record_id, payload, reason_code)
  values
    (v_actor.agency_id, v_actor.id, 'sync_probe', p_id, v_payload, v_reason)
  returning * into v_held;

  perform private.record_audit(v_actor.agency_id, 'app', v_actor.id,
    'held_record.created', 'held_record', v_held.id,
    jsonb_build_object('reason_code', v_reason, 'target_table', 'sync_probe',
                       'record_id', p_id));

  return jsonb_build_object('outcome', 'held', 'reason_code', v_reason);
end $$;

revoke all on function public.submit_probe_note(uuid, uuid, uuid, text, uuid, timestamptz)
  from public, anon;
grant execute on function public.submit_probe_note(uuid, uuid, uuid, text, uuid, timestamptz)
  to authenticated;

commit;
