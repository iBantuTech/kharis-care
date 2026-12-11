-- Kharis Care migration 19: write fencing for sync_probe inserts (Task 9,
-- after CodeRabbit review). Docs: backend/docs/sync-probe.md.
--
-- Migration 18 checks "is the writer an active member?" in the insert policy,
-- which only READS the writer's membership. A deactivation or contain_agency
-- running at the same moment could commit first (and write its audit event),
-- and the note would still commit afterwards. Rows are append-only, so it
-- could never be taken back.
--
-- This trigger applies the write-fencing rule from CLAUDE.md to these inserts,
-- the same way update_staff_phone does (migration 15):
--   - an active non-carer takes the agency lock first;
--   - a carer never takes the agency lock (a carer must not stall an agency);
--   - then the writer's own membership row is re-read with a fresh snapshot
--     and held FOR SHARE until the insert commits. A deactivation either
--     commits first (and the insert is refused) or waits for the insert.
-- It refuses every signed-in writer who does not qualify (no membership, not
-- active, or a row that is not their own) itself, with a plain message; the
-- insert policy stays as a second wall. (Review: returning NEW and leaving
-- these to the policy let the race through, because the policy reads with the
-- statement's older snapshot.) The privileged path (no signed-in user) is not
-- fenced, as with every other authority check.
--
-- Under REPEATABLE READ the FOR SHARE re-read fails with a serialization error
-- if the membership changed after the snapshot, so the insert is still refused.
--
-- No table, column, policy or grant changes.
--
-- The Supabase CLI does not wrap a migration in a transaction, so this file
-- opens and commits its own: it applies all-or-nothing.

begin;

create function private.sync_probe_fence_writer()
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
  if new.membership_id is distinct from v_actor.id
     or new.agency_id is distinct from v_actor.agency_id then
    raise exception 'You can only add notes as yourself, in your own agency';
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

revoke all on function private.sync_probe_fence_writer() from public, anon, authenticated;

create trigger sync_probe_fence_writer
  before insert on public.sync_probe
  for each row execute function private.sync_probe_fence_writer();

commit;
