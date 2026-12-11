-- Kharis Care migration 18: sync probe (Task 9, Phase 0).
-- Docs: backend/docs/sync-probe.md.
--
-- public.sync_probe is a THROWAWAY table. It exists only to prove that
-- PowerSync can carry rows from the phone to Postgres and back, offline
-- included. A later migration drops it after G1. Each row is one short note a
-- member typed on their phone. Rows are append-only: a correction is a new row
-- pointing at the old one, and nobody can change or delete a row on any path.
--
-- PowerSync uploads as the signed-in user through the Supabase API, so, unlike
-- the other tables, signed-in users may INSERT here directly (checked by RLS).
--
-- The publication "powersync" lists ONLY sync_probe and memberships. The
-- PowerSync service reads every change in the publication, so later tables
-- (audit events, staff profiles, ...) must never be added to it. memberships is
-- in it because the sync stream looks up the user's active membership.
--
-- The Supabase CLI does not wrap a migration in a transaction, so this file
-- opens and commits its own: it applies all-or-nothing.

begin;

-- 1. Helper: the caller's membership id, only while that membership is active.
-- Same pattern as private.current_agency_id(). Used by the policies below.
create function private.current_membership_id()
returns uuid language sql stable security definer set search_path = ''
as $$
  select m.id from public.memberships m
  where m.user_id = (select auth.uid()) and m.status = 'active'
$$;

revoke all on function private.current_membership_id() from public, anon;
grant execute on function private.current_membership_id() to authenticated;

-- 2. The table.
create table public.sync_probe (
  -- Made on the phone, so a repeated upload can never create a second row.
  id                uuid primary key,
  -- The tenant wall.
  agency_id         uuid not null references public.agencies (id) on delete restrict,
  -- Who wrote it.
  membership_id     uuid not null,
  -- The note itself.
  note              text not null,
  -- A correction points at the row it corrects (append-only).
  corrects          uuid,
  -- When the phone made it (may be long before upload).
  device_created_at timestamptz not null,
  -- When the server stored it. Not settable through the API.
  created_at        timestamptz not null default now(),

  -- Lets a correction point only inside the same agency.
  constraint sync_probe_agency_id_id_key unique (agency_id, id),
  -- The writer is a member of the same agency.
  constraint sync_probe_membership_same_agency_fkey
    foreign key (agency_id, membership_id)
    references public.memberships (agency_id, id) on delete restrict,
  -- A correction points at a row of the same agency.
  constraint sync_probe_corrects_same_agency_fkey
    foreign key (agency_id, corrects)
    references public.sync_probe (agency_id, id) on delete restrict,
  -- 1 to 200 characters, at least one that is not a space.
  constraint sync_probe_note_check
    check (note ~ '\S' and char_length(note) <= 200),
  -- A row cannot correct itself.
  constraint sync_probe_not_own_correction_check
    check (corrects is distinct from id)
);

-- 3. Index: "my notes" (the sync stream's lookup) and the membership link.
create index sync_probe_membership_idx
  on public.sync_probe (agency_id, membership_id);

-- 4. Append-only on every path: triggers fire for postgres and the service role
-- too. They do not block DROP TABLE, so the later cleanup migration still works.
create function private.sync_probe_immutable()
returns trigger language plpgsql set search_path = ''
as $$
begin
  raise exception 'Sync probe rows cannot be changed or deleted';
end $$;

revoke all on function private.sync_probe_immutable() from public, anon, authenticated;

create trigger sync_probe_no_update_delete
  before update or delete on public.sync_probe
  for each row execute function private.sync_probe_immutable();

create trigger sync_probe_no_truncate
  before truncate on public.sync_probe
  for each statement execute function private.sync_probe_immutable();

-- 5. Row-level security and grants: signed-in users may read and add rows,
-- column by column; nobody updates or deletes. anon gets nothing.
alter table public.sync_probe enable row level security;

revoke all on public.sync_probe from anon, authenticated;
grant select (id, agency_id, membership_id, note, corrects, device_created_at, created_at)
  on public.sync_probe to authenticated;
grant insert (id, agency_id, membership_id, note, corrects, device_created_at)
  on public.sync_probe to authenticated;

-- The service role may read but not write.
revoke insert, update, delete, truncate on public.sync_probe from service_role;

-- Read: an active member sees their own rows; an active coordinator, manager or
-- admin sees all of their agency's rows. Deactivated members, other agencies,
-- platform staff and anon see nothing.
create policy sync_probe_read on public.sync_probe for select to authenticated
  using (agency_id = (select private.current_agency_id())
         and (membership_id = (select private.current_membership_id())
              or (select private.current_app_role())
                   in ('coordinator', 'registered_manager', 'admin')));

-- Add: an active member, only for their own agency and their own membership.
create policy sync_probe_insert on public.sync_probe for insert to authenticated
  with check (agency_id = (select private.current_agency_id())
              and membership_id = (select private.current_membership_id()));

-- 6. The publication PowerSync replicates from. ONLY these two tables.
create publication powersync for table public.sync_probe, public.memberships;

commit;
