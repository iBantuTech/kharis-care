-- Kharis Care migration 26: visit events (Task 16b, Phase 1).
-- Rules: backend/docs/visits.md.
--
-- public.visit_events is what HAPPENED on a visit: a check-in or a check-out,
-- made on the phone. public.visits stays the plan. Rows are append-only: they
-- are never edited, and only private.erase_client may delete them, together
-- with the client's visits (migration 28).
--
-- Nobody writes here through the API. The only ways in are the upload door
-- submit_visit_event and accept_held_record (migration 27). Both do their own
-- write fencing, so this table needs no fence trigger: there is no direct
-- insert to fence.
--
-- The order of events is not checked (a check-out without a check-in is
-- stored): an order rule would fail carers who are offline. Distance and
-- mismatch columns come in Phase 2.
--
-- The Supabase CLI does not wrap a migration in a transaction, so this file
-- opens and commits its own: it applies all-or-nothing.
begin;

-- 1. The table.
create table public.visit_events (
  -- Made on the phone, so a repeated upload can never create a second row.
  id                   uuid primary key,
  -- The tenant wall.
  agency_id            uuid not null references public.agencies (id) on delete restrict,
  -- Which visit.
  visit_id             uuid not null,
  -- The author: the member whose phone made the event.
  membership_id        uuid not null,
  -- check_in or check_out.
  kind                 text not null,
  -- When it happened, by the phone's clock.
  occurred_at          timestamptz not null,
  -- When the server first received it (for a late entry: when it was held).
  received_at          timestamptz not null default now(),
  -- Where the phone was. Both empty when the location was unavailable.
  latitude             numeric(9,6),
  longitude            numeric(9,6),
  -- How exact the location is, in metres. Some phones do not say.
  accuracy_m           numeric(10,2),
  -- True exactly when there is no location.
  location_unavailable boolean not null,
  -- True only when someone above the author filed it from the held shelf.
  late_entry           boolean not null default false,

  -- One check-in and one check-out per visit. Also serves the visit link.
  constraint visit_events_visit_kind_key unique (agency_id, visit_id, kind),
  -- The visit and the author belong to the same agency as the event.
  constraint visit_events_visit_same_agency_fkey
    foreign key (agency_id, visit_id)
    references public.visits (agency_id, id) on delete restrict,
  constraint visit_events_author_same_agency_fkey
    foreign key (agency_id, membership_id)
    references public.memberships (agency_id, id) on delete restrict,
  constraint visit_events_kind_check
    check (kind in ('check_in', 'check_out')),
  -- A real moment, not "infinity".
  constraint visit_events_occurred_at_check
    check (isfinite(occurred_at)),
  -- Latitude and longitude come together, the flag says whether they are
  -- there, and an accuracy needs a location.
  constraint visit_events_location_check
    check ((latitude is null) = location_unavailable
           and (longitude is null) = location_unavailable
           and (accuracy_m is null or not location_unavailable)),
  constraint visit_events_latitude_check
    check (latitude between -90 and 90),
  constraint visit_events_longitude_check
    check (longitude between -180 and 180),
  -- Not negative (the upper end also refuses "not a number").
  constraint visit_events_accuracy_check
    check (accuracy_m between 0 and 99999999.99)
);

-- 2. Index: "my events" (the read policy and the sync stream); also serves
--    the author foreign key.
create index visit_events_author_idx
  on public.visit_events (agency_id, membership_id);

-- 3. Append-only on every path (postgres and the service role included). The
--    one exception: private.erase_client names the client it is erasing in a
--    setting that lasts only for its own transaction, and only the events of
--    that client's visits can then be deleted. Does not block DROP TABLE.
create function private.visit_events_guard()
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
  raise exception 'Visit events cannot be changed or deleted';
end $$;
revoke all on function private.visit_events_guard() from public, anon, authenticated;

create trigger visit_events_no_update_delete
  before update or delete on public.visit_events
  for each row execute function private.visit_events_guard();

create trigger visit_events_no_truncate
  before truncate on public.visit_events
  for each statement execute function private.visit_events_guard();

-- 4. Row-level security and grants: signed-in users may only read; nobody
--    writes through the API, the service role included (it may read). anon
--    gets nothing.
alter table public.visit_events enable row level security;
revoke all on public.visit_events from anon, authenticated;
grant select (id, agency_id, visit_id, membership_id, kind, occurred_at, received_at,
              latitude, longitude, accuracy_m, location_unavailable, late_entry)
  on public.visit_events to authenticated;
revoke insert, update, delete, truncate on public.visit_events from service_role;

-- Read: an active coordinator, manager or admin sees all of the agency's
-- events; any other active member (a carer) sees only the events they wrote.
-- Deactivated members, other agencies, platform staff and anon see nothing.
create policy visit_events_read on public.visit_events for select to authenticated
  using (agency_id = (select private.current_agency_id())
         and ((select private.current_app_role())
                in ('coordinator', 'registered_manager', 'admin')
              or membership_id = (select private.current_membership_id())));

commit;
