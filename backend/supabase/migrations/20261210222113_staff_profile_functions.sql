-- Kharis Care migration 15: staff profile functions.
-- Rules: backend/docs/staff-profiles.md. Audit actions: backend/docs/audit-events.md.
--
-- The only two ways a signed-in user writes public.staff_profiles (migration 14):
--   update_staff_phone: yourself (any role, carers included) or someone
--     strictly below you in the chain.
--   update_staff_hours: a manager or admin, for someone strictly below them;
--     the owner alone may also set their own (decided by the user on
--     2026-12-11). Coordinators and carers never set hours.
-- The target must be an active member. Both create the profile row the first
-- time something is set. A call that changes nothing changes no row and
-- writes no event. Neither deletes a profile. No existing function changes.
--
-- Fencing follows the member functions: READ COMMITTED; active non-carer
-- members take the agency lock first, then re-read themselves FOR SHARE;
-- authority comes from private.lock_chain. A carer changing their own phone
-- never takes the agency lock (the same as rename_member's self path).
--
-- The Supabase CLI does not wrap a migration in a transaction, so this file
-- opens and commits its own: it applies all-or-nothing.
begin;

-- 1. update_staff_phone. Blank or null clears the phone; otherwise spaces at
--    either end are trimmed. Records staff_profile.phone_updated with
--    by_self and cleared, never the number.
create function public.update_staff_phone(p_membership_id uuid, p_phone text)
returns void language plpgsql security definer set search_path = ''
as $$
declare
  v_uid     uuid := (select auth.uid());
  v_phone   text := case when p_phone ~ '\S' then btrim(p_phone) end;
  v_actor   public.memberships;
  v_target  public.memberships;
  v_profile public.staff_profiles;
begin
  if v_uid is null then
    raise exception 'You must be signed in to change a member';
  end if;
  -- The same rule as staff_profiles_phone_check, with a plain message.
  if v_phone is not null
     and not (v_phone ~ '^[0-9 +()-]{7,20}$'
              and char_length(regexp_replace(v_phone, '[^0-9]', '', 'g')) >= 7) then
    raise exception 'A phone number must be 7 to 20 characters of digits, spaces, +, ( ) and -, with at least 7 digits';
  end if;
  perform private.assert_read_committed();

  -- 1. Before the lock: only an active member goes on.
  select * into v_actor from public.memberships m where m.user_id = v_uid;
  if not found then
    raise exception 'You are not a member of an agency';
  end if;
  if v_actor.status <> 'active' then
    raise exception 'Your access changed while this request was running';
  end if;

  if v_actor.role = 'carer' then
    -- 2a. A carer can change only their own phone, and never takes the agency
    --     lock. Their own row is held FOR SHARE, guarded as rename_member's
    --     update is: if an ancestor deactivates them at the same moment, it
    --     either commits first (and this matches nothing) or waits for us.
    if p_membership_id is distinct from v_actor.id then
      raise exception 'You cannot change this member';
    end if;
    select * into v_target from public.memberships m
     where m.id = v_actor.id and m.user_id = v_uid and m.status = 'active'
     for share;
    if not found then
      raise exception 'Your access changed while this request was running';
    end if;
  else
    -- 2b. The agency lock, before any row lock.
    perform pg_advisory_xact_lock(hashtextextended(v_actor.agency_id::text, 0));

    -- 3. Re-read the actor with a fresh snapshot (and hold it).
    select * into v_actor from public.memberships m
     where m.id = v_actor.id
       and m.user_id = v_uid
       and m.agency_id = v_actor.agency_id
       and m.status = 'active'
     for share;
    if not found then
      raise exception 'Your access changed while this request was running';
    end if;

    -- 4. The target, only within the actor's agency.
    select * into v_target from public.memberships m
     where m.id = p_membership_id and m.agency_id = v_actor.agency_id
     for share;
    if not found then
      raise exception 'You cannot change this member';
    end if;

    -- 5. Allowed: the actor themselves, or anyone strictly above the target
    --    in the target's locked chain.
    if v_target.id <> v_actor.id
       and not exists (select 1 from private.lock_chain(v_target.id) c
                        where c.membership_id = v_actor.id and c.depth > 0) then
      raise exception 'You cannot change this member';
    end if;
  end if;

  -- 6. Only an active member's profile can be changed.
  if v_target.status <> 'active' then
    raise exception 'This member is not active';
  end if;

  -- 7. The profile row: lock it, or create it if something is being set.
  select * into v_profile from public.staff_profiles s
   where s.membership_id = v_target.id
   for update;
  if not found then
    if v_phone is null then
      return;  -- nothing recorded and nothing to record: no row, no event
    end if;
    insert into public.staff_profiles (membership_id, agency_id, phone)
    values (v_target.id, v_target.agency_id, v_phone)
    on conflict (membership_id) do nothing;
    if found then
      perform private.record_audit(v_actor.agency_id, 'app', v_actor.id,
        'staff_profile.phone_updated', 'staff_profile', v_target.id,
        jsonb_build_object('by_self', v_target.id = v_actor.id, 'cleared', false));
      return;
    end if;
    -- A concurrent call created the row first: lock it and carry on as an update.
    select * into v_profile from public.staff_profiles s
     where s.membership_id = v_target.id
     for update;
  end if;

  if v_profile.phone is not distinct from v_phone then
    return;  -- nothing changed: no update, no event
  end if;

  update public.staff_profiles s set phone = v_phone where s.membership_id = v_target.id;
  perform private.record_audit(v_actor.agency_id, 'app', v_actor.id,
    'staff_profile.phone_updated', 'staff_profile', v_target.id,
    jsonb_build_object('by_self', v_target.id = v_actor.id, 'cleared', v_phone is null));
end $$;

-- 2. update_staff_hours. Both values are replaced together; null clears.
--    Values are compared as stored (1 decimal place). Records
--    staff_profile.hours_updated with the changed column codes, never values.
create function public.update_staff_hours(
  p_membership_id             uuid,
  p_contracted_hours_per_week numeric,
  p_weekly_hour_limit         numeric
)
returns void language plpgsql security definer set search_path = ''
as $$
declare
  v_uid        uuid := (select auth.uid());
  v_contracted numeric := round(p_contracted_hours_per_week, 1);
  v_limit      numeric := round(p_weekly_hour_limit, 1);
  v_actor      public.memberships;
  v_target     public.memberships;
  v_profile    public.staff_profiles;
  v_fields     text[];
begin
  if v_uid is null then
    raise exception 'You must be signed in to change a member';
  end if;
  -- The same rules as the table's checks, with plain messages.
  if v_contracted is not null and (v_contracted < 0 or v_contracted > 168) then
    raise exception 'Contracted hours must be between 0 and 168';
  end if;
  if v_limit is not null and (v_limit <= 0 or v_limit > 168) then
    raise exception 'The weekly hour limit must be more than 0 and at most 168';
  end if;
  perform private.assert_read_committed();

  -- 1. Before the lock: only an active manager or admin goes on. Carers and
  --    coordinators never take the agency lock.
  select * into v_actor from public.memberships m where m.user_id = v_uid;
  if not found then
    raise exception 'You are not a member of an agency';
  end if;
  if v_actor.status <> 'active' then
    raise exception 'Your access changed while this request was running';
  end if;
  if v_actor.role not in ('registered_manager', 'admin') then
    raise exception 'Your role cannot set hours';
  end if;

  -- 2. The agency lock, before any row lock.
  perform pg_advisory_xact_lock(hashtextextended(v_actor.agency_id::text, 0));

  -- 3. Re-read the actor with a fresh snapshot (and hold it).
  select * into v_actor from public.memberships m
   where m.id = v_actor.id
     and m.user_id = v_uid
     and m.agency_id = v_actor.agency_id
     and m.status = 'active'
   for share;
  if not found or v_actor.role not in ('registered_manager', 'admin') then
    raise exception 'Your access changed while this request was running';
  end if;

  if p_membership_id = v_actor.id then
    -- 4a. Nobody sets their own hours, except the owner (no manager above
    --     them, so nobody else could).
    if v_actor.managed_by is not null then
      raise exception 'You cannot set your own hours';
    end if;
    v_target := v_actor;
  else
    -- 4b. The target, only within the actor's agency, strictly below the
    --     actor in the target's locked chain.
    select * into v_target from public.memberships m
     where m.id = p_membership_id and m.agency_id = v_actor.agency_id
     for share;
    if not found
       or not exists (select 1 from private.lock_chain(v_target.id) c
                       where c.membership_id = v_actor.id and c.depth > 0) then
      raise exception 'You cannot change this member';
    end if;
  end if;

  -- 5. Only an active member's profile can be changed.
  if v_target.status <> 'active' then
    raise exception 'This member is not active';
  end if;

  -- 6. The profile row: lock it, or create it if something is being set.
  select * into v_profile from public.staff_profiles s
   where s.membership_id = v_target.id
   for update;
  if not found then
    if v_contracted is null and v_limit is null then
      return;  -- nothing recorded and nothing to record: no row, no event
    end if;
    insert into public.staff_profiles
      (membership_id, agency_id, contracted_hours_per_week, weekly_hour_limit)
    values (v_target.id, v_target.agency_id, v_contracted, v_limit)
    on conflict (membership_id) do nothing;
    if found then
      v_fields := array_remove(array[
        case when v_contracted is not null then 'contracted_hours_per_week' end,
        case when v_limit      is not null then 'weekly_hour_limit'         end
      ], null);
      perform private.record_audit(v_actor.agency_id, 'app', v_actor.id,
        'staff_profile.hours_updated', 'staff_profile', v_target.id,
        jsonb_build_object('fields', to_jsonb(v_fields)));
      return;
    end if;
    -- A concurrent call created the row first: lock it and carry on as an update.
    select * into v_profile from public.staff_profiles s
     where s.membership_id = v_target.id
     for update;
  end if;

  -- 7. Which columns change (column codes, in table order).
  v_fields := array_remove(array[
    case when v_profile.contracted_hours_per_week is distinct from v_contracted
         then 'contracted_hours_per_week' end,
    case when v_profile.weekly_hour_limit is distinct from v_limit
         then 'weekly_hour_limit' end
  ], null);
  if cardinality(v_fields) = 0 then
    return;  -- nothing changed: no update, no event
  end if;

  update public.staff_profiles s
     set contracted_hours_per_week = v_contracted,
         weekly_hour_limit         = v_limit
   where s.membership_id = v_target.id;
  perform private.record_audit(v_actor.agency_id, 'app', v_actor.id,
    'staff_profile.hours_updated', 'staff_profile', v_target.id,
    jsonb_build_object('fields', to_jsonb(v_fields)));
end $$;

-- 3. Grants: signed-in users only.
revoke all on function public.update_staff_phone(uuid, text) from public, anon;
grant execute on function public.update_staff_phone(uuid, text) to authenticated;
revoke all on function public.update_staff_hours(uuid, numeric, numeric) from public, anon;
grant execute on function public.update_staff_hours(uuid, numeric, numeric) to authenticated;

commit;
