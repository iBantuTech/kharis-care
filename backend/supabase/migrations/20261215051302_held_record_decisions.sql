-- Kharis Care migration 21: deciding held records (Task 13, Phase 0).
-- Docs: backend/docs/held-records.md. Audit actions: backend/docs/audit-events.md.
--
-- Migration 20 built the shelf (public.held_records) and the upload door. This
-- file lets an active person strictly above the author in the staff tree
-- (coordinators included) decide a held record:
--   accept_held_record:  files it as a real record, as the original author,
--     with the original id and times, and marks the held row accepted.
--   dismiss_held_record: keeps the held row, with who, when and why.
-- Nothing is ever deleted, and a record is decided once.
--
-- The "late entry" marker of an accepted probe note is its held row and its
-- audit event: sync_probe gets no new column, because PowerSync sees every
-- column of a published table.
--
-- Two existing functions are replaced by exact copies with small additions:
--   private.sync_probe_fence_writer (latest: migration 19): one extra allowed
--     case, so that accept can insert a row for the original author (approved
--     by the user on 2026-12-14); and an author's own insert is refused while
--     that record is held or after it was dismissed (added after review,
--     approved by the user on 2026-12-16).
--   private.erase_client (latest: migration 12): empties the client's held rows.
-- Both keep their grants. No table, column or policy changes.
--
-- The Supabase CLI does not wrap a migration in a transaction, so this file
-- opens and commits its own: it applies all-or-nothing.

begin;

-- 1. The writer fence of sync_probe, with one extra allowed case: a row for
--    another member, when that exact record (same id, agency and author) has a
--    held row that the signed-in person accepted in this same transaction.
--    Only accept_held_record can create that state: nobody else can change
--    held_records. A direct insert through the API still cannot use it, because
--    the insert policy demands the caller's own membership.
--    And one extra refusal: an author cannot file their own record directly
--    while it is on the held shelf undecided, or after it was dismissed. An
--    accepted one is already in sync_probe, so it gets the normal duplicate
--    error (23505).
create or replace function private.sync_probe_fence_writer()
returns trigger language plpgsql security definer set search_path = ''
as $$
declare
  v_uid   uuid := (select auth.uid());
  v_actor public.memberships;
begin
  -- The privileged path (service role, SQL editor, migrations) is not fenced.
  if v_uid is null then
    return new;
  end if;

  -- 1. Before any lock: only an active member adding a row as themselves goes
  --    on. Anyone else is refused HERE, not left to the policy: the policy
  --    reads with the statement's older snapshot, so in a race it could still
  --    see a just-deactivated writer as active.
  select * into v_actor from public.memberships m where m.user_id = v_uid;
  if not found then
    raise exception 'You are not a member of an agency';
  end if;
  if v_actor.status <> 'active' then
    raise exception 'Your access changed while this request was running';
  end if;
  if (new.membership_id is distinct from v_actor.id
      or new.agency_id is distinct from v_actor.agency_id)
     -- The one exception (migration 21): a held record this person accepted
     -- in this transaction (now() is the transaction's start time).
     and not exists (select 1 from public.held_records h
                      where h.agency_id = v_actor.agency_id
                        and h.agency_id = new.agency_id
                        and h.target_table = 'sync_probe'
                        and h.record_id = new.id
                        and h.membership_id = new.membership_id
                        and h.status = 'accepted'
                        and h.decided_by = v_actor.id
                        and h.decided_at = now()) then
    raise exception 'You can only add notes as yourself, in your own agency';
  end if;

  -- The author's own record (migration 21): take the author lock first, as
  -- submit_probe_note does, so the two ways in never run at the same moment;
  -- then respect the held shelf. Not taken when someone accepts another
  -- member's record: they already hold the agency lock.
  if new.membership_id = v_actor.id then
    perform pg_advisory_xact_lock(hashtextextended('held_records:' || v_actor.id::text, 0));
    if exists (select 1 from public.held_records h
                where h.agency_id = v_actor.agency_id
                  and h.target_table = 'sync_probe'
                  and h.record_id = new.id
                  and h.membership_id = v_actor.id
                  and h.status <> 'accepted') then
      raise exception 'This record is on the held shelf; it cannot be filed directly';
    end if;
  end if;

  -- 2. Active non-carers take the agency lock, before any row lock.
  if v_actor.role <> 'carer' then
    perform pg_advisory_xact_lock(hashtextextended(v_actor.agency_id::text, 0));
  end if;

  -- 3. Re-read the writer with a fresh snapshot and hold the row until commit.
  perform 1 from public.memberships m
   where m.id = v_actor.id
     and m.user_id = v_uid
     and m.agency_id = v_actor.agency_id
     and m.status = 'active'
   for share;
  if not found then
    raise exception 'Your access changed while this request was running';
  end if;

  return new;
end $$;

-- 2. accept_held_record: turns a held record into a real one, as the original
--    author, with the original id and times. An unknown record, another
--    agency's, and one whose author is not below the caller (the caller's own
--    included) all get the same error, so nobody can tell whether it exists.
create function public.accept_held_record(p_held_id uuid)
returns void language plpgsql security definer set search_path = ''
as $$
declare
  v_uid       uuid := (select auth.uid());
  v_actor     public.memberships;
  v_held      public.held_records;
  v_note      text;
  v_corrects  uuid;
  v_device_at timestamptz;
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
  -- A later record type needs its own code here; never file it as a note.
  if v_held.target_table <> 'sync_probe' then
    raise exception 'This kind of record cannot be accepted yet';
  end if;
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

  -- 6. Mark it accepted first (the writer fence checks for exactly this), then
  --    file it: the original author, id and device time, and the time the
  --    server first received it.
  update public.held_records h
     set status = 'accepted', decided_by = v_actor.id, decided_at = now()
   where h.id = v_held.id;
  insert into public.sync_probe
    (id, agency_id, membership_id, note, corrects, device_created_at, created_at)
  values
    (v_held.record_id, v_held.agency_id, v_held.membership_id, v_note, v_corrects,
     v_device_at, v_held.received_at);

  perform private.record_audit(v_actor.agency_id, 'app', v_actor.id,
    'held_record.accepted', 'held_record', v_held.id,
    jsonb_build_object('reason_code', v_held.reason_code, 'record_id', v_held.record_id));
end $$;

-- 3. dismiss_held_record: keeps the held row and records who, when and why.
--    The same authority as accept. The content is not checked, so an invalid or
--    erased record can still be dismissed. The note is optional, and is never
--    copied into the audit log.
create function public.dismiss_held_record(
  p_held_id uuid,
  p_reason  text,
  p_note    text default null
)
returns void language plpgsql security definer set search_path = ''
as $$
declare
  v_uid   uuid := (select auth.uid());
  v_note  text := case when p_note ~ '\S' then p_note end;
  v_actor public.memberships;
  v_held  public.held_records;
begin
  if v_uid is null then
    raise exception 'You must be signed in to decide a held record';
  end if;
  -- The same rules as the table's checks, with plain messages.
  if p_reason is null
     or p_reason not in ('entered_elsewhere', 'not_care_record',
                         'cannot_use_as_sent', 'other') then
    raise exception 'Unknown dismiss reason';
  end if;
  if char_length(v_note) > 500 then
    raise exception 'A note must be at most 500 characters';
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

  -- An erased record takes no note: it no longer points at its client, so a
  -- later erasure could never find what was written about them.
  if v_held.payload is null and v_note is not null then
    raise exception 'This record''s content was erased; dismiss it without a note';
  end if;

  -- 5. Keep it, with the decision.
  update public.held_records h
     set status = 'dismissed', decided_by = v_actor.id, decided_at = now(),
         dismiss_reason = p_reason, dismiss_note = v_note
   where h.id = v_held.id;

  perform private.record_audit(v_actor.agency_id, 'app', v_actor.id,
    'held_record.dismissed', 'held_record', v_held.id,
    jsonb_build_object('reason_code', v_held.reason_code, 'dismiss_reason', p_reason));
end $$;

-- 4. erase_client (latest: migration 12): the same function, plus one step that
--    empties the client's held rows. Held rows are never deleted: the row stays
--    with its ids, codes and decision, but without its content, its client and
--    any note about the decision.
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
  -- Held records are emptied, not deleted (migration 21).
  update public.held_records h
     set payload = null, client_id = null, dismiss_note = null
   where h.agency_id = v_agency and h.client_id = v_client.id;

  delete from public.clients c where c.id = v_client.id;
  perform private.record_audit(v_agency, 'operator', null, 'client.erased', 'client', v_client.id,
    jsonb_build_object('request_ref', p_request_ref));
end $$;

-- 5. Grants. The two new functions: signed-in users only. The two replaced
--    functions keep theirs.
revoke all on function public.accept_held_record(uuid) from public, anon;
grant execute on function public.accept_held_record(uuid) to authenticated;
revoke all on function public.dismiss_held_record(uuid, text, text) from public, anon;
grant execute on function public.dismiss_held_record(uuid, text, text) to authenticated;

commit;
