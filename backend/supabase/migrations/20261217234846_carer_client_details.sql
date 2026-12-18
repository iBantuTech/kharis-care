-- Kharis Care migration 25: carer_client_details (Task 16, Phase 1, added in review).
-- Rules: backend/docs/visits.md.
--
-- PowerSync's first copy of a published table runs SELECT * and ignores a
-- publication column list (found in review of Task 16). So the client columns
-- a carer's phone may receive (the 11 approved by the user on 2026-12-18) live
-- in their own narrow table, and only that table is published. PowerSync never
-- reads public.clients, whatever query it runs.
--
-- The table is a COPY, written only by a trigger on clients, on every path.
-- Nobody reads it through the API (no grants, RLS on, no policy): carers still
-- have no API read of client details. The service role may read it.
-- private.erase_client (latest: migration 23) is replaced by an exact copy
-- plus one step that deletes the copy before the client.
--
-- The Supabase CLI does not wrap a migration in a transaction, so this file
-- opens and commits its own: it applies all-or-nothing.
begin;

-- 1. The table: the 11 approved columns, nothing else.
create table public.carer_client_details (
  -- Which client this copy belongs to (the sync stream sends it as id).
  client_id      uuid primary key,
  -- The tenant wall.
  agency_id      uuid not null,
  display_name   text not null,
  preferred_name text,
  date_of_birth  date not null,
  address_line1  text not null,
  address_line2  text,
  town           text not null,
  postcode       text not null,
  latitude       numeric(9,6),
  longitude      numeric(9,6),
  -- The copy belongs to a client of the same agency. No cascade: erase_client
  -- deletes the copy explicitly, before the client.
  constraint carer_client_details_client_same_agency_fkey
    foreign key (agency_id, client_id)
    references public.clients (agency_id, id) on delete restrict
);

-- 2. The copy: whenever a client is added, or one of the copied columns
--    changes, its copy is written. On every path (signed-in functions, the
--    service role and the SQL editor). security definer, because no API role
--    may write the table itself. Status and responsible-person changes do not
--    fire it.
create function private.copy_carer_client_details()
returns trigger language plpgsql security definer set search_path = ''
as $$
begin
  insert into public.carer_client_details
    (client_id, agency_id, display_name, preferred_name, date_of_birth,
     address_line1, address_line2, town, postcode, latitude, longitude)
  values
    (new.id, new.agency_id, new.display_name, new.preferred_name, new.date_of_birth,
     new.address_line1, new.address_line2, new.town, new.postcode, new.latitude, new.longitude)
  on conflict (client_id) do update
     set agency_id      = excluded.agency_id,
         display_name   = excluded.display_name,
         preferred_name = excluded.preferred_name,
         date_of_birth  = excluded.date_of_birth,
         address_line1  = excluded.address_line1,
         address_line2  = excluded.address_line2,
         town           = excluded.town,
         postcode       = excluded.postcode,
         latitude       = excluded.latitude,
         longitude      = excluded.longitude;
  return null;
end $$;
revoke all on function private.copy_carer_client_details() from public, anon, authenticated;

create trigger clients_copy_carer_details
  after insert or update of agency_id, display_name, preferred_name, date_of_birth,
                            address_line1, address_line2, town, postcode, latitude, longitude
  on public.clients
  for each row execute function private.copy_carer_client_details();

-- 3. Fill the copy for clients that already exist (before the guard below,
--    which would refuse this direct insert).
insert into public.carer_client_details
  (client_id, agency_id, display_name, preferred_name, date_of_birth,
   address_line1, address_line2, town, postcode, latitude, longitude)
select c.id, c.agency_id, c.display_name, c.preferred_name, c.date_of_birth,
       c.address_line1, c.address_line2, c.town, c.postcode, c.latitude, c.longitude
  from public.clients c;

-- 4. The guard, on every path (postgres included): the copy is written only by
--    the trigger above. A direct insert or update runs at trigger depth 1 and
--    is refused; one made by the copy trigger runs at depth 2. A delete is not
--    blocked, so erase_client can remove the copy.
create function private.carer_client_details_guard()
returns trigger language plpgsql set search_path = ''
as $$
begin
  if pg_trigger_depth() < 2 then
    raise exception 'Carer client details are written only by the copy from clients';
  end if;
  return new;
end $$;
revoke all on function private.carer_client_details_guard() from public, anon, authenticated;

create trigger carer_client_details_guard
  before insert or update on public.carer_client_details
  for each row execute function private.carer_client_details_guard();

-- 5. Row-level security and grants: nobody reads or writes it through the
--    API (no grants, and RLS on with no policy). The service role may read
--    only.
alter table public.carer_client_details enable row level security;
revoke all on public.carer_client_details from anon, authenticated;
revoke insert, update, delete, truncate on public.carer_client_details from service_role;

-- 6. erase_client (latest: migration 23): the same function, plus one step
--    that deletes the client's copy before the client.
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
  -- Visits (migration 23).
  delete from public.visits v where v.agency_id = v_agency and v.client_id = v_client.id;
  -- The carer's copy of the client's details (migration 25).
  delete from public.carer_client_details d where d.agency_id = v_agency and d.client_id = v_client.id;
  -- Held records are emptied, not deleted (migration 21).
  update public.held_records h
     set payload = null, client_id = null, dismiss_note = null
   where h.agency_id = v_agency and h.client_id = v_client.id;

  delete from public.clients c where c.id = v_client.id;
  perform private.record_audit(v_agency, 'operator', null, 'client.erased', 'client', v_client.id,
    jsonb_build_object('request_ref', p_request_ref));
end $$;

-- 7. Publish the copy (all of its columns) for PowerSync. clients itself is
--    never published.
alter publication powersync add table public.carer_client_details;

commit;
