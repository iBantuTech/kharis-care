-- Kharis Care migration 22: visits (Task 16, Phase 1).
-- Rules: backend/docs/visits.md.
--
-- public.visits is the PLAN of a visit: which client, who goes, and when.
-- What actually happened (check-in, check-out) will be separate append-only
-- visit events (Task 16b). There is no status column and nothing the phone
-- updates. Rows hold ids, times and codes only: never a name or free text.
--
-- Nobody writes visits directly through the API: signed-in staff go through
-- add_visit and cancel_visit (migration 23). Until Phase 2 builds rota
-- changes, the only change any path may make to a visit is to cancel it
-- once (trigger visits_guard). A visit is deleted only by
-- private.erase_client, together with its client.
--
-- A deactivated member's visits stay assigned to them (decided by the user
-- on 2026-12-18): they are not cancelled or moved; a coordinator finds them
-- with the query in visits.md and deals with them (Phase 2 screens).
--
-- The Supabase CLI does not wrap a migration in a transaction, so this file
-- opens and commits its own: it applies all-or-nothing.
begin;

-- 1. The table.
create table public.visits (
  id                 uuid primary key default gen_random_uuid(),
  -- The tenant wall.
  agency_id          uuid not null references public.agencies (id) on delete restrict,
  -- Who the visit is for.
  client_id          uuid not null,
  -- Who does the visit: any active member in the scheduler's branch,
  -- themselves included (checked by add_visit).
  assigned_member_id uuid not null,
  -- When it is planned. At most 24 hours long.
  planned_start      timestamptz not null,
  planned_end        timestamptz not null,
  -- Who scheduled it, and when.
  created_by         uuid not null,
  created_at         timestamptz not null default now(),
  -- Cancellation: all three empty, or all three set.
  cancelled_at       timestamptz,
  cancelled_by       uuid,
  cancel_reason      text,

  -- Visit events (Task 16b) link with (agency_id, visit_id), so an event can
  -- never point at another agency's visit.
  constraint visits_agency_id_id_key unique (agency_id, id),
  -- The client, the assignee, the scheduler and the canceller all belong to
  -- the same agency as the visit.
  constraint visits_client_same_agency_fkey
    foreign key (agency_id, client_id)
    references public.clients (agency_id, id) on delete restrict,
  constraint visits_assigned_same_agency_fkey
    foreign key (agency_id, assigned_member_id)
    references public.memberships (agency_id, id) on delete restrict,
  constraint visits_created_by_same_agency_fkey
    foreign key (agency_id, created_by)
    references public.memberships (agency_id, id) on delete restrict,
  constraint visits_cancelled_by_same_agency_fkey
    foreign key (agency_id, cancelled_by)
    references public.memberships (agency_id, id) on delete restrict,
  -- The end is after the start, and a visit is at most 24 hours long
  -- (decided by the user on 2026-12-18; raise it later if live-in care needs it).
  constraint visits_planned_order_check
    check (planned_end > planned_start),
  constraint visits_planned_length_check
    check (planned_end - planned_start <= interval '24 hours'),
  -- Cancellation is all or nothing.
  constraint visits_cancel_complete_check
    check ((cancelled_at is null) = (cancelled_by is null)
           and (cancelled_at is null) = (cancel_reason is null)),
  constraint visits_cancel_reason_check
    check (cancel_reason in ('client_cancelled', 'client_unavailable',
                             'staff_unavailable', 'created_in_error', 'other'))
);

-- 2. Indexes.
-- "My visits": the carer's read policy and the sync stream; also serves the
-- assignee foreign key.
create index visits_assigned_idx
  on public.visits (agency_id, assigned_member_id);
-- "This client's visits", erasure, and the client foreign key.
create index visits_client_idx
  on public.visits (agency_id, client_id);
-- The agency's visits by time (dashboard lists, later).
create index visits_start_idx
  on public.visits (agency_id, planned_start);

-- 3. The guard, on every path (postgres and the service role included):
--    until Phase 2, the only change allowed is a first cancellation. The plan
--    (client, assignee, times, who created it and when) never changes, and a
--    cancelled visit never changes again. A delete is not blocked, so
--    private.erase_client can remove a client's visits.
create function private.visits_guard()
returns trigger language plpgsql set search_path = ''
as $$
begin
  if old.cancelled_at is not null and new is distinct from old then
    raise exception 'A cancelled visit cannot be changed';
  end if;
  if new.id                 is distinct from old.id
     or new.agency_id          is distinct from old.agency_id
     or new.client_id          is distinct from old.client_id
     or new.assigned_member_id is distinct from old.assigned_member_id
     or new.planned_start      is distinct from old.planned_start
     or new.planned_end        is distinct from old.planned_end
     or new.created_by         is distinct from old.created_by
     or new.created_at         is distinct from old.created_at then
    raise exception 'A visit''s plan cannot be changed';
  end if;
  -- What is left is a cancellation; visits_cancel_complete_check makes sure
  -- all three cancel fields are set together.
  return new;
end $$;
revoke all on function private.visits_guard() from public, anon, authenticated;

create trigger visits_guard before update on public.visits
  for each row execute function private.visits_guard();

-- 4. Row-level security and grants: signed-in users may only read; nobody
--    writes through the API. The service role may read but not write (like
--    the held shelf). anon gets nothing.
alter table public.visits enable row level security;
revoke all on public.visits from anon, authenticated;
grant select (id, agency_id, client_id, assigned_member_id, planned_start, planned_end,
              created_by, created_at, cancelled_at, cancelled_by, cancel_reason)
  on public.visits to authenticated;
revoke insert, update, delete, truncate on public.visits from service_role;

-- Read: an active coordinator, manager or admin sees all of the agency's
-- visits; any other active member (a carer) sees only the visits assigned to
-- them, cancelled ones included. Deactivated members, other agencies,
-- platform staff and anon see nothing.
create policy visits_read on public.visits for select to authenticated
  using (agency_id = (select private.current_agency_id())
         and ((select private.current_app_role())
                in ('coordinator', 'registered_manager', 'admin')
              or assigned_member_id = (select private.current_membership_id())));

commit;
