-- Kharis Care migration 9: audit events.
-- Rules and the action catalogue: backend/docs/audit-events.md.
--
-- public.audit_events is a permanent, append-only record of who did what to
-- whom and when. Rows are written only by private.record_audit, called from
-- inside the functions that make a change, in the same transaction, so a
-- rolled-back change leaves no event. Nobody can change or delete an event,
-- on any path, the privileged one included. details holds ids and codes only,
-- never names or free text: an append-only log cannot forget personal data.
-- Migration 10 wires record_audit into the member and agency functions.
--
-- The Supabase CLI does not wrap a migration in a transaction, so this file
-- opens and commits its own: it applies all-or-nothing.
begin;

-- 1. The table.
create table public.audit_events (
  id                  bigint generated always as identity primary key,
  agency_id           uuid not null references public.agencies (id) on delete restrict,
  occurred_at         timestamptz not null default now(),
  source              text not null,
  actor_membership_id uuid,
  action              text not null,
  subject_type        text not null,
  subject_id          uuid not null,
  details             jsonb not null default '{}'::jsonb,
  -- The actor belongs to the same agency as the event (a null actor is allowed).
  constraint audit_events_actor_same_agency_fkey
    foreign key (agency_id, actor_membership_id)
    references public.memberships (agency_id, id),
  constraint audit_events_source_check
    check (source in ('app', 'operator', 'system')),
  -- An app event names its actor; operator and system events never do.
  constraint audit_events_actor_matches_source_check
    check ((source = 'app') = (actor_membership_id is not null)),
  constraint audit_events_action_check
    check (action ~ '^[a-z_]+\.[a-z_]+$'),
  constraint audit_events_subject_type_check
    check (subject_type ~ '^[a-z_]+$'),
  -- details is a JSON object of at most 2048 bytes (ids and codes only).
  constraint audit_events_details_object_check
    check (jsonb_typeof(details) = 'object'),
  constraint audit_events_details_size_check
    check (octet_length(details::text) <= 2048)
);

-- 2. Indexes.
-- The agency's activity feed, newest first.
create index audit_events_feed_idx
  on public.audit_events (agency_id, occurred_at desc);
-- What one person did; also serves the actor foreign key.
create index audit_events_actor_idx
  on public.audit_events (agency_id, actor_membership_id, occurred_at desc);
-- The history of one member, agency (or, later, client).
create index audit_events_subject_idx
  on public.audit_events (agency_id, subject_type, subject_id);

-- 3. Immutable on every path: triggers fire for postgres and the service role
-- too, so even the privileged path cannot change or delete an event.
create function private.audit_events_immutable()
returns trigger language plpgsql set search_path = ''
as $$
begin
  raise exception 'Audit events cannot be changed or deleted';
end $$;
revoke all on function private.audit_events_immutable() from public, anon, authenticated;

create trigger audit_events_no_update_delete
  before update or delete on public.audit_events
  for each row execute function private.audit_events_immutable();
create trigger audit_events_no_truncate
  before truncate on public.audit_events
  for each statement execute function private.audit_events_immutable();

-- 4. my_team_ids: the caller's membership id and everyone beneath them
-- (built on private.subtree, counting through deactivated people). A caller
-- who is not active gets no rows. Used by the read policy below.
create function private.my_team_ids()
returns setof uuid language sql stable security definer set search_path = ''
as $$
  select t.membership_id
    from public.memberships me
    cross join lateral private.subtree(me.id) t
   where me.user_id = (select auth.uid())
     and me.status = 'active'
$$;
revoke all on function private.my_team_ids() from public, anon;
grant execute on function private.my_team_ids() to authenticated;

-- 5. record_audit: the only writer. Called from inside the functions that make
-- a change; the table's constraints do the validation. Not callable from the API.
create function private.record_audit(
  p_agency_id           uuid,
  p_source              text,
  p_actor_membership_id uuid,
  p_action              text,
  p_subject_type        text,
  p_subject_id          uuid,
  p_details             jsonb default '{}'::jsonb
)
returns void language sql security definer set search_path = ''
as $$
  insert into public.audit_events
    (agency_id, source, actor_membership_id, action, subject_type, subject_id, details)
  values
    (p_agency_id, p_source, p_actor_membership_id, p_action, p_subject_type, p_subject_id, p_details);
$$;
revoke all on function private.record_audit(uuid, text, uuid, text, text, uuid, jsonb)
  from public, anon, authenticated;

-- 6. Row-level security and grants: signed-in users may read, nobody writes
-- through the API.
alter table public.audit_events enable row level security;
revoke all on public.audit_events from anon, authenticated;
grant select on public.audit_events to authenticated;
-- The service role keeps read access but cannot write events directly
-- (decided by the user on 2026-12-10).
revoke insert, update, delete, truncate on public.audit_events from service_role;

-- Read: an active member of the agency sees events by themselves and anyone
-- beneath them; events with no actor (operator, system) only if an admin.
-- Platform staff, anon, other agencies and deactivated callers see nothing.
create policy audit_events_read on public.audit_events for select to authenticated
  using (agency_id = (select private.current_agency_id())
         and (actor_membership_id in (select private.my_team_ids())
              or (actor_membership_id is null
                  and (select private.current_app_role()) = 'admin')));

commit;
