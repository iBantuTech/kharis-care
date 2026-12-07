-- Kharis Care migration 1: tenancy core.
-- Tables: country_settings, agencies, agency_settings, role_surface_settings,
-- memberships, private.platform_staff. RLS on, explicit grants only.

-- 0. Nothing is exposed by default.
alter default privileges in schema public revoke all on tables from anon, authenticated;
alter default privileges in schema public revoke all on sequences from anon, authenticated;

create schema if not exists private;      -- helpers and secrets, never exposed
grant usage on schema private to authenticated;

create type public.app_role as enum
  ('carer', 'coordinator', 'registered_manager', 'admin');

-- 1. Countries (data, not code). Only the UK is switched on.
create table public.country_settings (
  country_code      text primary key check (country_code ~ '^[A-Z]{2}$'),
  name              text not null,
  default_time_zone text not null,
  currency          text not null check (currency ~ '^[A-Z]{3}$'),
  data_region       text not null,
  regulator_name    text,
  enabled           boolean not null default false,
  created_at        timestamptz not null default now()
);
insert into public.country_settings
  (country_code, name, default_time_zone, currency, data_region, regulator_name, enabled)
values ('GB', 'United Kingdom', 'Europe/London', 'GBP', 'eu-west-2',
        'Care Quality Commission (England)', true);

-- 2. Agencies (the tenants).
create table public.agencies (
  id           uuid primary key default gen_random_uuid(),
  name         text not null check (length(trim(name)) > 0),
  country_code text not null references public.country_settings (country_code),
  time_zone    text not null,
  status       text not null default 'active'
               check (status in ('active', 'suspended', 'closed')),
  created_at   timestamptz not null default now(),
  updated_at   timestamptz not null default now()
);
comment on column public.agencies.status is
  'Informational in v1: does NOT block access. To contain an agency, deactivate its memberships. Enforcement (suspended = read-only, closed = no access after export) is designed with the billing phase.';

create table public.agency_settings (
  agency_id                      uuid primary key
                                 references public.agencies (id) on delete cascade,
  geo_radius_m                   integer not null default 150 check (geo_radius_m > 0),
  unrecorded_dose_alert_minutes  integer not null default 60
                                 check (unrecorded_dose_alert_minutes > 0),
  photos_enabled                 boolean not null default false,
  updated_at                     timestamptz not null default now()
);

create table public.role_surface_settings (
  agency_id       uuid not null references public.agencies (id) on delete cascade,
  role            public.app_role not null,
  allow_app       boolean not null default true,
  allow_dashboard boolean not null default true,
  primary key (agency_id, role),
  check (allow_app or allow_dashboard)
);

-- 3. Memberships: one login belongs to one agency with one role.
create table public.memberships (
  id             uuid primary key default gen_random_uuid(),
  user_id        uuid not null unique references auth.users (id) on delete restrict,
  agency_id      uuid not null references public.agencies (id) on delete restrict,
  role           public.app_role not null,
  status         text not null default 'active'
                 check (status in ('invited', 'active', 'deactivated')),
  full_name      text,
  created_at     timestamptz not null default now(),
  deactivated_at timestamptz,
  unique (agency_id, id)
);
create index memberships_agency_id_idx on public.memberships (agency_id);

-- 4. Platform operator (support staff). Not reachable through the API.
create table private.platform_staff (
  user_id    uuid primary key references auth.users (id) on delete cascade,
  created_at timestamptz not null default now()
);

-- 5. Helpers. security definer so they read memberships without recursion.
create function private.current_agency_id()
returns uuid language sql stable security definer set search_path = ''
as $$
  select m.agency_id from public.memberships m
  where m.user_id = (select auth.uid()) and m.status = 'active'
$$;

create function private.current_app_role()
returns public.app_role language sql stable security definer set search_path = ''
as $$
  select m.role from public.memberships m
  where m.user_id = (select auth.uid()) and m.status = 'active'
$$;

create function private.is_platform_staff()
returns boolean language sql stable security definer set search_path = ''
as $$
  select exists (select 1 from private.platform_staff ps
                 where ps.user_id = (select auth.uid()))
$$;

revoke all on function private.current_agency_id() from public;
revoke all on function private.current_app_role() from public;
revoke all on function private.is_platform_staff() from public;
grant execute on function private.current_agency_id() to authenticated;
grant execute on function private.current_app_role() to authenticated;
grant execute on function private.is_platform_staff() to authenticated;

-- 6. Triggers: updated_at, time zone check, default rows for a new agency.
create function private.set_updated_at()
returns trigger language plpgsql set search_path = ''
as $$ begin new.updated_at = now(); return new; end $$;

create function private.validate_time_zone()
returns trigger language plpgsql set search_path = ''
as $$
begin
  if not exists (select 1 from pg_catalog.pg_timezone_names where name = new.time_zone) then
    raise exception 'Unknown time zone: %', new.time_zone;
  end if;
  return new;
end $$;

create function private.agencies_after_insert()
returns trigger language plpgsql security definer set search_path = ''
as $$
begin
  insert into public.agency_settings (agency_id) values (new.id);
  insert into public.role_surface_settings (agency_id, role, allow_app, allow_dashboard)
  values (new.id, 'carer', true, false),
         (new.id, 'coordinator', true, true),
         (new.id, 'registered_manager', true, true),
         (new.id, 'admin', true, true);
  return new;
end $$;

-- 6a. Write fencing for admin changes (membership, agency, settings).
--
-- Rules, in the order they run on every admin write:
--   1. lock_actor_agency (statement trigger): an active admin takes ONE lock
--      per agency before any row lock, so admin writes and operator
--      containment always lock in the same order and cannot deadlock each
--      other. Non-admins never take it (they cannot write anyway).
--   2. recheck_admin_authority (row trigger): after the row lock, with a fresh
--      snapshot, confirm the actor is still an active admin of that agency.
--      Revocation therefore takes effect for writes that were already running.
--   3. keep_one_active_admin (row trigger, memberships only): an agency can
--      never lose its last active admin through the API.
-- Privileged paths (service role, SQL editor, migrations) have no auth.uid():
-- they skip rules 1 to 3, so they can always repair an agency. They must use
-- private.contain_agency() when containing an agency (see below).

create function private.lock_actor_agency()
returns trigger language plpgsql security definer set search_path = ''
as $$
declare v_agency uuid;
begin
  if (select auth.uid()) is null then
    return null;
  end if;
  -- Only an active admin can take the lock. Everyone else is stopped by
  -- row-level security anyway, and must not be able to stall the agency's
  -- legitimate admin writes or operator containment. agency_id cannot be
  -- changed through the API, so this read is stable.
  select m.agency_id into v_agency from public.memberships m
    where m.user_id = (select auth.uid())
      and m.role = 'admin' and m.status = 'active';
  if v_agency is not null then
    perform pg_advisory_xact_lock(hashtextextended(v_agency::text, 0));
  end if;
  return null;
end $$;

create function private.recheck_admin_authority()
returns trigger language plpgsql security definer set search_path = ''
as $$
declare v_agency uuid;
begin
  if (select auth.uid()) is null then
    return new;  -- privileged paths (service role, SQL editor, migrations)
  end if;
  v_agency := (case tg_table_name
                 when 'agencies' then to_jsonb(old) ->> 'id'
                 else to_jsonb(old) ->> 'agency_id' end)::uuid;
  -- Runs after the row lock, with a fresh snapshot: waits for any in-flight
  -- change to the actor's own membership, then rechecks the latest version.
  perform 1 from public.memberships m
    where m.user_id = (select auth.uid())
      and m.agency_id = v_agency
      and m.role = 'admin' and m.status = 'active'
    for share;
  if not found then
    raise exception 'Your admin access changed while this request was running';
  end if;
  return new;
end $$;

create function private.keep_one_active_admin()
returns trigger language plpgsql security definer set search_path = ''
as $$
begin
  -- Privileged paths (service role, SQL editor, migrations) have no auth.uid()
  -- and can repair an agency.
  if (select auth.uid()) is null then
    return new;
  end if;
  if old.role = 'admin' and old.status = 'active'
     and (new.role <> 'admin' or new.status <> 'active') then
    -- Serialise concurrent changes in the same agency.
    perform 1 from public.agencies a where a.id = old.agency_id for update;
    if not exists (
      select 1 from public.memberships m
      where m.agency_id = old.agency_id
        and m.role = 'admin' and m.status = 'active'
        and m.id <> old.id
    ) then
      raise exception 'An agency must keep at least one active admin';
    end if;
  end if;
  return new;
end $$;

-- Operator containment: takes the same agency lock first, then deactivates
-- every member. Call it from the SQL editor or service role, never from the
-- API. If it errors, containment is NOT complete: run it again and check.
--
-- REQUIRES the READ COMMITTED isolation level (the Supabase default) and
-- refuses to run under any other. Under REPEATABLE READ or SERIALIZABLE the
-- transaction's snapshot is taken before the lock wait, so the update below
-- could not see a member committed by the lock holder while we waited, and
-- containment would report success with that member still active. Under READ
-- COMMITTED the update gets a fresh snapshot after the lock is held, so it
-- sees every membership committed under lock_agency_on_membership_insert.
create function private.contain_agency(p_agency_id uuid)
returns integer language plpgsql security definer set search_path = ''
as $$
declare n integer;
begin
  if current_setting('transaction_isolation') <> 'read committed' then
    raise exception 'contain_agency must run under READ COMMITTED, not %',
      current_setting('transaction_isolation');
  end if;
  perform pg_advisory_xact_lock(hashtextextended(p_agency_id::text, 0));
  update public.memberships
     set status = 'deactivated', deactivated_at = now()
   where agency_id = p_agency_id and status <> 'deactivated';
  get diagnostics n = row_count;
  return n;
end $$;
revoke all on function private.contain_agency(uuid) from public, anon, authenticated;
-- The operator's own role (service_role, or postgres in the SQL editor) can run it.
grant usage on schema private to service_role;
grant execute on function private.contain_agency(uuid) to service_role;

-- Provisioning: adding a member takes the same agency lock, so containment
-- either sees the new member (and deactivates it) or runs first and the new
-- member is a deliberate later addition. Privileged REACTIVATION of a member
-- during containment is not locked: in the same transaction, first run
--   select pg_advisory_xact_lock(hashtextextended('<agency uuid>', 0));
create function private.lock_agency_on_membership_insert()
returns trigger language plpgsql set search_path = ''
as $$
begin
  perform pg_advisory_xact_lock(hashtextextended(new.agency_id::text, 0));
  return new;
end $$;

-- Trigger names matter: row triggers on the same event fire alphabetically,
-- so the authority recheck (check_...) runs before keep_one_active_admin.
create trigger memberships_00_lock_agency
  before update on public.memberships
  for each statement execute function private.lock_actor_agency();
create trigger memberships_00_lock_agency_insert
  before insert on public.memberships
  for each row execute function private.lock_agency_on_membership_insert();
create trigger memberships_check_actor_authority
  before update on public.memberships
  for each row execute function private.recheck_admin_authority();
create trigger memberships_keep_one_active_admin
  before update of role, status on public.memberships
  for each row execute function private.keep_one_active_admin();

create trigger agencies_00_lock_agency
  before update on public.agencies
  for each statement execute function private.lock_actor_agency();
create trigger agencies_check_actor_authority
  before update on public.agencies
  for each row execute function private.recheck_admin_authority();

create trigger agency_settings_00_lock_agency
  before update on public.agency_settings
  for each statement execute function private.lock_actor_agency();
create trigger agency_settings_check_actor_authority
  before update on public.agency_settings
  for each row execute function private.recheck_admin_authority();

create trigger surface_00_lock_agency
  before update on public.role_surface_settings
  for each statement execute function private.lock_actor_agency();
create trigger surface_check_actor_authority
  before update on public.role_surface_settings
  for each row execute function private.recheck_admin_authority();

create trigger agencies_set_updated_at before update on public.agencies
  for each row execute function private.set_updated_at();
create trigger agency_settings_set_updated_at before update on public.agency_settings
  for each row execute function private.set_updated_at();
create trigger agencies_validate_time_zone before insert or update of time_zone
  on public.agencies for each row execute function private.validate_time_zone();
create trigger agencies_after_insert after insert on public.agencies
  for each row execute function private.agencies_after_insert();

-- 7. Row-level security on every table, then explicit grants.
alter table public.country_settings      enable row level security;
alter table public.agencies              enable row level security;
alter table public.agency_settings       enable row level security;
alter table public.role_surface_settings enable row level security;
alter table public.memberships           enable row level security;
alter table private.platform_staff       enable row level security;

grant select on public.country_settings to authenticated;
grant select on public.agencies to authenticated;
grant update (name, time_zone) on public.agencies to authenticated;
grant select on public.agency_settings to authenticated;
grant update (geo_radius_m, unrecorded_dose_alert_minutes, photos_enabled)
  on public.agency_settings to authenticated;
grant select on public.role_surface_settings to authenticated;
grant update (allow_app, allow_dashboard) on public.role_surface_settings to authenticated;
grant select on public.memberships to authenticated;
grant update (role, status, full_name) on public.memberships to authenticated;

create policy country_settings_read on public.country_settings
  for select to authenticated using (true);

-- agencies
create policy agencies_read on public.agencies for select to authenticated
  using (id = (select private.current_agency_id())
         or (select private.is_platform_staff()));
create policy agencies_admin_update on public.agencies for update to authenticated
  using (id = (select private.current_agency_id())
         and (select private.current_app_role()) = 'admin')
  with check (id = (select private.current_agency_id())
         and (select private.current_app_role()) = 'admin');

-- agency_settings
create policy agency_settings_read on public.agency_settings for select to authenticated
  using (agency_id = (select private.current_agency_id())
         or (select private.is_platform_staff()));
create policy agency_settings_admin_update on public.agency_settings
  for update to authenticated
  using (agency_id = (select private.current_agency_id())
         and (select private.current_app_role()) = 'admin')
  with check (agency_id = (select private.current_agency_id())
         and (select private.current_app_role()) = 'admin');

-- role_surface_settings
create policy surface_read on public.role_surface_settings for select to authenticated
  using (agency_id = (select private.current_agency_id())
         or (select private.is_platform_staff()));
create policy surface_admin_update on public.role_surface_settings
  for update to authenticated
  using (agency_id = (select private.current_agency_id())
         and (select private.current_app_role()) = 'admin')
  with check (agency_id = (select private.current_agency_id())
         and (select private.current_app_role()) = 'admin');

-- memberships: carers see only their own row; coordinators and above see the agency.
create policy memberships_read on public.memberships for select to authenticated
  using (agency_id = (select private.current_agency_id())
         and (user_id = (select auth.uid())
              or (select private.current_app_role())
                 in ('coordinator', 'registered_manager', 'admin')));
create policy memberships_admin_update on public.memberships for update to authenticated
  using (agency_id = (select private.current_agency_id())
         and (select private.current_app_role()) = 'admin')
  with check (agency_id = (select private.current_agency_id())
         and (select private.current_app_role()) = 'admin');