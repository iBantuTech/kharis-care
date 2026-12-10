-- Kharis Care migration 11: clients.
-- Rules and procedures: backend/docs/clients.md.
--
-- public.clients holds the minimum an agency needs about a person it cares
-- for, to schedule visits and geostamp them. Nobody writes it directly through
-- the API: signed-in users go through the client functions (migration 12),
-- and a client is deleted only by private.erase_client (operators only).
--
-- Commit-time rule: a client's responsible person is an active member of the
-- same agency who is not a carer. It is checked on every path when a client is
-- added or changes responsible person, and when a member becomes a carer. When
-- a member is deactivated it is checked for signed-in users only, so that
-- contain_agency and operator repairs still work (decided by the user on
-- 2026-12-10); those may leave a client with a deactivated responsible person,
-- the same way they may leave a member under a deactivated manager.
--
-- A client's id never changes, on any path (trigger clients_id_immutable).
--
-- The Supabase CLI does not wrap a migration in a transaction, so this file
-- opens and commits its own: it applies all-or-nothing.
begin;

-- 1. The table.
create table public.clients (
  id                    uuid primary key default gen_random_uuid(),
  agency_id             uuid not null references public.agencies (id) on delete restrict,
  display_name          text not null,
  preferred_name        text,
  date_of_birth         date not null,
  address_line1         text not null,
  address_line2         text,
  town                  text not null,
  postcode              text not null,
  latitude              numeric(9,6),
  longitude             numeric(9,6),
  status                text not null default 'active',
  responsible_member_id uuid not null,
  created_at            timestamptz not null default now(),
  updated_at            timestamptz not null default now(),
  -- Later client tables link with (agency_id, client_id), so a record can
  -- never point at another agency's client.
  constraint clients_agency_id_id_key unique (agency_id, id),
  -- The responsible person is a member of the same agency.
  constraint clients_responsible_same_agency_fkey
    foreign key (agency_id, responsible_member_id)
    references public.memberships (agency_id, id),
  constraint clients_display_name_check
    check (display_name ~ '\S' and char_length(display_name) <= 200),
  constraint clients_preferred_name_check
    check (preferred_name is null
           or (preferred_name ~ '\S' and char_length(preferred_name) <= 200)),
  constraint clients_date_of_birth_check
    check (date_of_birth <= current_date),
  constraint clients_address_line1_check
    check (address_line1 ~ '\S' and char_length(address_line1) <= 200),
  constraint clients_address_line2_check
    check (address_line2 is null
           or (address_line2 ~ '\S' and char_length(address_line2) <= 200)),
  constraint clients_town_check
    check (town ~ '\S' and char_length(town) <= 200),
  constraint clients_postcode_check
    check (postcode ~ '\S' and char_length(postcode) <= 12),
  -- The geostamp point: both set or both empty, and on the globe.
  constraint clients_location_pair_check
    check ((latitude is null) = (longitude is null)),
  constraint clients_latitude_check
    check (latitude between -90 and 90),
  constraint clients_longitude_check
    check (longitude between -180 and 180),
  constraint clients_status_check
    check (status in ('active', 'on_hold', 'discharged'))
);

-- 2. Indexes.
-- The dashboard's lists by status ("active clients").
create index clients_status_idx
  on public.clients (agency_id, status);
-- "My clients", moving clients when their responsible person is deactivated
-- or demoted, and the membership-side rule check; also serves the foreign key.
create index clients_responsible_idx
  on public.clients (agency_id, responsible_member_id);
-- Grouping clients by area for rotas.
create index clients_postcode_idx
  on public.clients (agency_id, postcode);

-- 3. updated_at, kept by the shared helper from migration 1.
create trigger clients_set_updated_at before update on public.clients
  for each row execute function private.set_updated_at();

-- 3b. The client id is permanent: the audit history and erasure requests
--     identify a client by it. Refused on every path, the service role and
--     the SQL editor included (added after review, approved by the user on
--     2026-12-10).
create function private.client_id_immutable()
returns trigger language plpgsql set search_path = ''
as $$
begin
  if new.id is distinct from old.id then
    raise exception 'A client''s id cannot be changed';
  end if;
  return new;
end $$;
revoke all on function private.client_id_immutable() from public, anon, authenticated;

create trigger clients_id_immutable before update of id on public.clients
  for each row execute function private.client_id_immutable();

-- 4. The commit-time rule. One trigger function for both tables:
--    on clients it checks the changed client; on memberships it checks every
--    client the changed member is responsible for. Deferred, so a function
--    can move clients and change a member in one transaction and the result
--    is checked at commit. The responsible member's row is held FOR SHARE, so
--    a concurrent change to it either waits or is seen.
create function private.check_client_responsible()
returns trigger language plpgsql security definer set search_path = ''
as $$
declare
  v_client public.clients;
  v_member public.memberships;
begin
  if tg_table_name = 'clients' then
    -- Read the client as it is now, not as it was when the check was queued.
    select * into v_client from public.clients c where c.id = new.id;
    if not found then
      return null;
    end if;
    select * into v_member from public.memberships m
     where m.id = v_client.responsible_member_id
       and m.agency_id = v_client.agency_id
     for share;
    if not found or v_member.status <> 'active' or v_member.role = 'carer' then
      raise exception 'A client''s responsible person must be an active member of the agency who is not a carer (client %)',
        v_client.id
        using errcode = '23514';
    end if;
    return null;
  end if;

  -- memberships: read the member as they are now.
  select * into v_member from public.memberships m where m.id = new.id;
  if not found then
    return null;
  end if;
  -- An active non-carer is always fine. A member deactivated on the operator
  -- path (no signed-in user: contain_agency, hand repairs) may keep clients.
  if v_member.role <> 'carer'
     and (v_member.status = 'active'
          or (v_member.status = 'deactivated' and (select auth.uid()) is null)) then
    return null;
  end if;
  select * into v_client from public.clients c
   where c.agency_id = v_member.agency_id
     and c.responsible_member_id = v_member.id
   order by c.id
   limit 1;
  if found then
    raise exception 'A client''s responsible person must be an active member of the agency who is not a carer (client %)',
      v_client.id
      using errcode = '23514';
  end if;
  return null;
end $$;
revoke all on function private.check_client_responsible() from public, anon, authenticated;

create constraint trigger clients_responsible
  after insert or update of responsible_member_id, agency_id on public.clients
  deferrable initially deferred
  for each row execute function private.check_client_responsible();

create constraint trigger memberships_client_responsible
  after update of status, role on public.memberships
  deferrable initially deferred
  for each row execute function private.check_client_responsible();

-- 5. Row-level security and grants: signed-in users may only read; nobody
--    writes through the API. The service role keeps select, insert and update
--    for operator repairs, but cannot delete or truncate: a client is deleted
--    only by private.erase_client, which leaves a paper trail (decided by the
--    user on 2026-12-10).
alter table public.clients enable row level security;
revoke all on public.clients from anon, authenticated;
grant select (id, agency_id, display_name, preferred_name, date_of_birth,
              address_line1, address_line2, town, postcode, latitude, longitude,
              status, responsible_member_id, created_at, updated_at)
  on public.clients to authenticated;
revoke delete, truncate on public.clients from service_role;

-- Read: an active coordinator, manager or admin of the agency sees all of its
-- clients (agency-wide, not limited to their branch). Carers, deactivated
-- members, other agencies, platform staff and anon see nothing.
create policy clients_read on public.clients for select to authenticated
  using (agency_id = (select private.current_agency_id())
         and (select private.current_app_role()) in ('coordinator', 'registered_manager', 'admin'));

commit;
