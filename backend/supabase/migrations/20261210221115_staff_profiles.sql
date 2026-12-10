-- Kharis Care migration 14: staff profiles.
-- Rules: backend/docs/staff-profiles.md.
--
-- public.staff_profiles holds the few working details an agency needs about a
-- staff member: a contact phone, the hours they are contracted for, and the
-- weekly hours at which the system should WARN (never block). One row per
-- member, created the first time something is set; no row means nothing has
-- been recorded yet. Nobody writes it directly through the API: signed-in
-- users go through the staff profile functions (migration 15).
--
-- A profile's member (membership_id) never changes, on any path (trigger
-- staff_profiles_membership_id_immutable).
--
-- The Supabase CLI does not wrap a migration in a transaction, so this file
-- opens and commits its own: it applies all-or-nothing.
begin;

-- 1. The table.
create table public.staff_profiles (
  membership_id             uuid primary key,
  agency_id                 uuid not null references public.agencies (id) on delete restrict,
  phone                     text,
  contracted_hours_per_week numeric(4,1),
  weekly_hour_limit         numeric(4,1),
  created_at                timestamptz not null default now(),
  updated_at                timestamptz not null default now(),
  -- The member belongs to the same agency as the profile.
  constraint staff_profiles_membership_same_agency_fkey
    foreign key (agency_id, membership_id)
    references public.memberships (agency_id, id)
    on delete restrict,
  -- 7 to 20 characters of digits, spaces, + ( ) and -, at least 7 digits,
  -- no space at either end (the functions trim before saving).
  constraint staff_profiles_phone_check
    check (phone is null
           or (phone ~ '^[0-9 +()-]{7,20}$'
               and phone = btrim(phone)
               and char_length(regexp_replace(phone, '[^0-9]', '', 'g')) >= 7)),
  -- Zero is allowed (zero-hours contracts).
  constraint staff_profiles_contracted_hours_check
    check (contracted_hours_per_week between 0 and 168),
  -- The weekly hours at which the system warns. Not tied to the contracted
  -- hours: the agency chooses, and nothing here ever blocks care.
  constraint staff_profiles_weekly_hour_limit_check
    check (weekly_hour_limit > 0 and weekly_hour_limit <= 168)
);

-- 2. Index.
-- The agency-wide list that coordinators and above read, and the link to
-- agencies. The primary key already serves "this member's profile" and the
-- link back to memberships, so no other index is needed.
create index staff_profiles_agency_idx
  on public.staff_profiles (agency_id);

-- 3. updated_at, kept by the shared helper from migration 1.
create trigger staff_profiles_set_updated_at before update on public.staff_profiles
  for each row execute function private.set_updated_at();

-- 4. A profile's member is permanent: the audit history identifies a profile
--    by it. Refused on every path, the service role and the SQL editor
--    included (the same kind of rule as clients_id_immutable).
create function private.staff_profile_id_immutable()
returns trigger language plpgsql set search_path = ''
as $$
begin
  if new.membership_id is distinct from old.membership_id then
    raise exception 'A staff profile''s member cannot be changed';
  end if;
  return new;
end $$;
revoke all on function private.staff_profile_id_immutable() from public, anon, authenticated;

create trigger staff_profiles_membership_id_immutable
  before update of membership_id on public.staff_profiles
  for each row execute function private.staff_profile_id_immutable();

-- 5. Row-level security and grants: signed-in users may only read; nobody
--    writes through the API. The service role keeps select, insert and update
--    for operator repairs, but cannot delete or truncate (the same pattern as
--    clients).
alter table public.staff_profiles enable row level security;
revoke all on public.staff_profiles from anon, authenticated;
grant select (membership_id, agency_id, phone, contracted_hours_per_week,
              weekly_hour_limit, created_at, updated_at)
  on public.staff_profiles to authenticated;
revoke delete, truncate on public.staff_profiles from service_role;

-- Read: an active coordinator, manager or admin of the agency sees all of its
-- profiles (agency-wide, like the staff directory). Every active member,
-- carers included, sees their own. Deactivated members, other agencies,
-- platform staff and anon see nothing. The own-row lookup reads memberships
-- under its own policy, which always shows an active caller their own row.
create policy staff_profiles_read on public.staff_profiles for select to authenticated
  using (agency_id = (select private.current_agency_id())
         and ((select private.current_app_role()) in ('coordinator', 'registered_manager', 'admin')
              or membership_id = (select m.id from public.memberships m
                                   where m.user_id = (select auth.uid())
                                     and m.status = 'active')));

commit;
