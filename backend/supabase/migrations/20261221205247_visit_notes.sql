-- Kharis Care migration 35: visit notes and the extra facts of a visit event
-- (Task 18b, Phase 1). Rules: backend/docs/visit-notes.md and visits.md.
--
-- Two new tables, made on the phone and never changed:
--   public.visit_notes         what the carer wrote in words about a visit.
--   public.visit_event_extras  which phone sent a check-in or check-out, why it
--     had no location, and whether the phone said the location was faked.
--     A separate table, because visit_events is published whole to PowerSync:
--     a new column there would be published at once (the owner, 2026-12-21).
--     It is never published.
-- And one new unique key on visit_events (no new column), so an extra can
-- point at an event within the same agency.
--
-- Nobody writes here through the API. The upload doors (migration 36) are the
-- only way in; erase_client (migration 37) is the only way out.
--
-- The Supabase CLI does not wrap a migration in a transaction, so this file
-- opens and commits its own: it applies all-or-nothing.
begin;

-- 1. A key for the extras' foreign key. A constraint only: the published
--    columns of visit_events do not change.
alter table public.visit_events
  add constraint visit_events_agency_id_key unique (agency_id, id);

-- 2. What the carer wrote. A correction is a new note that points at the old
--    one. The current notes of a visit: leave out every note that another note
--    corrects; show the rest, newest first.
create table public.visit_notes (
  -- Made on the phone, so a repeated upload can never create a second row.
  id            uuid primary key,
  -- The tenant wall.
  agency_id     uuid not null references public.agencies (id) on delete restrict,
  -- Which visit.
  visit_id      uuid not null,
  -- The author: the member whose phone made the note.
  membership_id uuid not null,
  -- The words.
  body          text not null,
  -- The earlier note this one replaces.
  corrects      uuid,
  -- When it was written, by the phone's clock.
  occurred_at   timestamptz not null,
  -- When the server first received it (for a late entry: when it was held).
  received_at   timestamptz not null default now(),
  -- True only when someone above the author filed it from the held shelf.
  late_entry    boolean not null default false,

  -- A correction links with all four (below). Also serves "this visit's notes".
  constraint visit_notes_correction_key
    unique (agency_id, visit_id, membership_id, id),
  -- The visit and the author belong to the same agency as the note.
  constraint visit_notes_visit_same_agency_fkey
    foreign key (agency_id, visit_id)
    references public.visits (agency_id, id) on delete restrict,
  constraint visit_notes_author_same_agency_fkey
    foreign key (agency_id, membership_id)
    references public.memberships (agency_id, id) on delete restrict,
  -- A correction names a note of the same visit by the same author.
  constraint visit_notes_corrects_own_note_fkey
    foreign key (agency_id, visit_id, membership_id, corrects)
    references public.visit_notes (agency_id, visit_id, membership_id, id)
    on delete restrict,
  constraint visit_notes_corrects_not_self_check
    check (corrects <> id),
  -- Not blank; at most 1,500 characters and 3,000 bytes (the owner,
  -- 2026-12-21). The bytes are counted as the words are SENT: UTF-8, written
  -- as JSON, without the two quote marks around them. A line break, quote mark
  -- or backslash counts 2, a control character 6. So the whole upload always
  -- fits in the doors' 4,096 bytes (review fix).
  constraint visit_notes_body_check
    check (body ~ '\S' and char_length(body) <= 1500
           and octet_length(to_jsonb(body)::text) - 2 <= 3000),
  -- A real moment, not "infinity".
  constraint visit_notes_occurred_at_check
    check (isfinite(occurred_at))
);

-- "My notes" (the read policy and the sync stream), and the author foreign key.
create index visit_notes_author_idx
  on public.visit_notes (agency_id, membership_id);
-- "Was this note corrected?", and the correction foreign key.
create index visit_notes_corrects_idx
  on public.visit_notes (corrects) where corrects is not null;

-- 3. The extra facts of a visit event. A row only when the phone sent at
--    least one of them. Stored for managers to see (Phase 2 flags); the server
--    never decides anything from them.
create table public.visit_event_extras (
  -- Which event: one row at most per event.
  event_id        uuid primary key,
  -- The tenant wall.
  agency_id       uuid not null references public.agencies (id) on delete restrict,
  -- An install id the phone makes once (not a hardware or advertising id; a
  -- reinstall makes a new one). Empty: the phone did not say.
  device_id       uuid,
  -- Why the event has no location. Empty when it has one, or when the phone
  -- did not say (older builds).
  location_reason text,
  -- The phone said the location came from a mock provider. Empty: unknown.
  is_mock         boolean,

  constraint visit_event_extras_event_same_agency_fkey
    foreign key (agency_id, event_id)
    references public.visit_events (agency_id, id) on delete restrict,
  constraint visit_event_extras_location_reason_check
    check (location_reason in ('permission_denied', 'location_off', 'timed_out',
                               'no_provider', 'other')),
  constraint visit_event_extras_not_empty_check
    check (device_id is not null or location_reason is not null or is_mock is not null)
);

-- 4. The guards, on every path (postgres and the service role included).
--    A delete is allowed only while private.erase_client names the client in a
--    setting that lasts for its own transaction (as for visit_events), and only
--    for that client's rows. They do not block DROP TABLE.

-- A note never changes.
create function private.visit_notes_guard()
returns trigger language plpgsql set search_path = ''
as $$
begin
  if tg_op = 'DELETE' then
    if exists (select 1 from public.visits v
                where v.agency_id = old.agency_id
                  and v.id = old.visit_id
                  and v.client_id::text = current_setting('kharis.erasing_client', true)) then
      return old;
    end if;
  end if;
  raise exception 'Visit notes cannot be changed or deleted';
end $$;
revoke all on function private.visit_notes_guard() from public, anon, authenticated;

create trigger visit_notes_no_update_delete
  before update or delete on public.visit_notes
  for each row execute function private.visit_notes_guard();
create trigger visit_notes_no_truncate
  before truncate on public.visit_notes
  for each statement execute function private.visit_notes_guard();

-- Extras never change either.
create function private.visit_event_extras_guard()
returns trigger language plpgsql set search_path = ''
as $$
begin
  if tg_op = 'DELETE' then
    if exists (select 1 from public.visit_events e
                 join public.visits v on v.agency_id = e.agency_id and v.id = e.visit_id
                where e.agency_id = old.agency_id
                  and e.id = old.event_id
                  and v.client_id::text = current_setting('kharis.erasing_client', true)) then
      return old;
    end if;
  end if;
  raise exception 'Visit event extras cannot be changed or deleted';
end $$;
revoke all on function private.visit_event_extras_guard() from public, anon, authenticated;

create trigger visit_event_extras_no_update_delete
  before update or delete on public.visit_event_extras
  for each row execute function private.visit_event_extras_guard();
create trigger visit_event_extras_no_truncate
  before truncate on public.visit_event_extras
  for each statement execute function private.visit_event_extras_guard();

-- A reason for "no location" cannot sit beside a location. The doors drop such
-- a reason before they get here; this is the backstop on every path.
create function private.visit_event_extras_check_reason()
returns trigger language plpgsql set search_path = ''
as $$
begin
  if new.location_reason is not null
     and exists (select 1 from public.visit_events e
                  where e.agency_id = new.agency_id
                    and e.id = new.event_id
                    and not e.location_unavailable) then
    raise exception 'A reason for no location cannot be stored for an event that has a location';
  end if;
  return new;
end $$;
revoke all on function private.visit_event_extras_check_reason() from public, anon, authenticated;

create trigger visit_event_extras_reason_on_insert
  before insert on public.visit_event_extras
  for each row execute function private.visit_event_extras_check_reason();

-- 5. Row-level security and grants: signed-in users may only read; nobody
--    writes through the API, the service role included (it may read). anon
--    gets nothing.
alter table public.visit_notes enable row level security;
revoke all on public.visit_notes from anon, authenticated;
grant select (id, agency_id, visit_id, membership_id, body, corrects,
              occurred_at, received_at, late_entry)
  on public.visit_notes to authenticated;
revoke insert, update, delete, truncate on public.visit_notes from service_role;

alter table public.visit_event_extras enable row level security;
revoke all on public.visit_event_extras from anon, authenticated;
grant select (event_id, agency_id, device_id, location_reason, is_mock)
  on public.visit_event_extras to authenticated;
revoke insert, update, delete, truncate on public.visit_event_extras from service_role;

-- Read notes: coordinators and above, the whole agency; any other active
-- member, only the notes they wrote.
create policy visit_notes_read on public.visit_notes for select to authenticated
  using (agency_id = (select private.current_agency_id())
         and ((select private.current_app_role())
                in ('coordinator', 'registered_manager', 'admin')
              or membership_id = (select private.current_membership_id())));

-- Read extras: coordinators and above, the whole agency; any other active
-- member, only the extras of events they wrote.
create policy visit_event_extras_read on public.visit_event_extras for select to authenticated
  using (agency_id = (select private.current_agency_id())
         and ((select private.current_app_role())
                in ('coordinator', 'registered_manager', 'admin')
              or event_id in (select e.id from public.visit_events e
                               where e.agency_id = (select private.current_agency_id())
                                 and e.membership_id = (select private.current_membership_id()))));

commit;
