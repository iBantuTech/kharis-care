-- Kharis Care migration 39: logged reads for managers (Task 19a, Phase 1).
-- Rules: backend/docs/manager-reads.md. Audit catalogue: backend/docs/audit-events.md.
--
-- Every view of client or care data by a manager is logged. These functions give
-- a coordinator or above what they may see today, and write exactly one audit
-- event for each call, in the same transaction: no log row, no data. The log
-- holds ids, codes, dates and counts, never a name, address, label or words.
-- Migration 41 closes the managers' direct read of the tables.
--
-- Every function works the same way:
--   1. private.manager_reader() says who is asking, or refuses;
--   2. ONE statement builds the whole answer, so it shows one moment and never a
--      mix of before and after (anything it calls must be stable, never volatile);
--   3. private.log_view() checks the caller again and writes the log row;
--   4. the answer goes back as one json document. The API cuts a function that
--      returns rows at its row limit without a word; a document is never cut.
-- They are volatile because they write; in a read-only transaction they fail.
-- They take no agency lock: a slow read must never hold up a check-in.
--
-- The Supabase CLI does not wrap a migration in a transaction, so this file
-- opens and commits its own: it applies all-or-nothing.
begin;

-- 1. The answer to a visit's task that counts (backend/docs/care-tasks.md, "The
--    current answer"): leave out every answer that another answer corrects, then
--    take the newest. The one place for this rule in the database.
create view private.current_task_results as
  select distinct on (r.agency_id, r.visit_id, r.visit_task_id)
         r.agency_id, r.visit_id, r.visit_task_id, r.id, r.outcome
    from public.visit_task_results r
   where not exists (select 1 from public.visit_task_results c
                      where c.agency_id = r.agency_id and c.corrects = r.id)
   order by r.agency_id, r.visit_id, r.visit_task_id,
            r.occurred_at desc, r.received_at desc, r.id desc;

-- 2. The notes of a visit that count (backend/docs/visit-notes.md, "The current
--    notes"): every note that no other note corrects.
create view private.current_visit_notes as
  select n.agency_id, n.visit_id, n.id
    from public.visit_notes n
   where not exists (select 1 from public.visit_notes c
                      where c.agency_id = n.agency_id and c.corrects = n.id);

revoke all on private.current_task_results, private.current_visit_notes
  from public, anon, authenticated, service_role;

-- 3. manager_reader: the caller's own membership, when they are an active
--    coordinator or above. The refusals speak only about the caller, so they may
--    differ; what the caller asked for has not been looked at yet.
create function private.manager_reader()
returns public.memberships language plpgsql stable security definer set search_path = ''
as $$
declare
  v_uid uuid := (select auth.uid());
  v_me  public.memberships;
begin
  if v_uid is null then
    raise exception 'You must be signed in to see care records';
  end if;
  select * into v_me from public.memberships m where m.user_id = v_uid;
  if not found then
    raise exception 'You are not a member of an agency';
  end if;
  if v_me.status <> 'active' then
    raise exception 'Your access changed while this request was running';
  end if;
  if v_me.role = 'carer' then
    raise exception 'Your role cannot see this';
  end if;
  return v_me;
end $$;

-- 4. log_view: the last step of every read. It reads the caller's row again (a
--    fresh look, held until the end), so somebody deactivated or made a carer
--    while the answer was being built gets nothing. Then it writes the log row.
create function private.log_view(
  p_reader       public.memberships,
  p_action       text,
  p_subject_type text,
  p_subject_id   uuid,
  p_details      jsonb
)
returns void language plpgsql volatile security definer set search_path = ''
as $$
begin
  perform 1 from public.memberships m
   where m.id = p_reader.id
     and m.user_id = (select auth.uid())
     and m.agency_id = p_reader.agency_id
     and m.status = 'active'
     and m.role <> 'carer'
   for share;
  if not found then
    raise exception 'Your access changed while this request was running';
  end if;
  perform private.record_audit(p_reader.agency_id, 'app', p_reader.id,
                               p_action, p_subject_type, p_subject_id, p_details);
end $$;

revoke all on function private.manager_reader() from public, anon, authenticated;
revoke all on function private.log_view(public.memberships, text, text, uuid, jsonb)
  from public, anon, authenticated;

-- 5. list_visits: the agency's visits that touch 1 to 7 days, counted in the
--    agency's own time zone. The start of a visit counts and its end does not: a
--    visit over midnight is on both days, one that ends at midnight is not on the
--    next. No date means today, where the agency is. Names, times and counts
--    only. Records visit_list.viewed.
create function public.list_visits(p_from date default null, p_days integer default 1)
returns jsonb language plpgsql volatile security definer set search_path = ''
as $$
declare
  v_me     public.memberships;
  v_zone   text;
  v_from   date;
  v_start  timestamptz;
  v_end    timestamptz;
  v_rows   integer;
  v_visits jsonb;
begin
  select * into v_me from private.manager_reader();
  if p_days is null or p_days not between 1 and 7 then
    raise exception 'Choose 1 to 7 days';
  end if;
  if p_from is not null and p_from not between date '2000-01-01' and date '2100-12-31' then
    raise exception 'Choose a real date';
  end if;

  -- The days as two moments. A day is 23 or 25 hours when the clocks change.
  select a.time_zone, coalesce(p_from, (now() at time zone a.time_zone)::date)
    into v_zone, v_from
    from public.agencies a where a.id = v_me.agency_id;
  v_start := v_from::timestamp at time zone v_zone;
  v_end   := (v_from + p_days)::timestamp at time zone v_zone;

  with picked as materialized (
    select v.id, v.agency_id, v.client_id, v.assigned_member_id,
           v.planned_start, v.planned_end, v.cancelled_at
      from public.visits v
     where v.agency_id = v_me.agency_id
       and v.planned_start < v_end
       and v.planned_end > v_start
       -- Changes no result (a visit is at most 24 hours long); it lets the index
       -- on planned_start skip the older visits.
       and v.planned_start > v_start - interval '24 hours'
     order by v.planned_start, v.id
     limit 5001
  )
  select count(*),
         coalesce(jsonb_agg(jsonb_build_object(
           'visit_id',           v.id,
           'client_id',          v.client_id,
           'client_name',        c.display_name,
           'assigned_member_id', v.assigned_member_id,
           'assigned_name',      m.full_name,
           'planned_start',      v.planned_start,
           'planned_end',        v.planned_end,
           'cancelled_at',       v.cancelled_at,
           'check_in_at',        ci.occurred_at,
           'check_out_at',       co.occurred_at,
           'tasks_done',         t.done,
           'tasks_not_done',     t.not_done,
           'tasks_unanswered',   t.unanswered,
           'notes',              n.notes)
           order by v.planned_start, c.display_name, v.id), '[]'::jsonb)
    into v_rows, v_visits
    from picked v
    join public.clients c
      on c.agency_id = v.agency_id and c.id = v.client_id
    join public.memberships m
      on m.agency_id = v.agency_id and m.id = v.assigned_member_id
    -- At most one of each kind per visit (visit_events_visit_kind_key).
    left join public.visit_events ci
      on ci.agency_id = v.agency_id and ci.visit_id = v.id and ci.kind = 'check_in'
    left join public.visit_events co
      on co.agency_id = v.agency_id and co.visit_id = v.id and co.kind = 'check_out'
    -- An answer counts on a withdrawn task too (it happened); a withdrawn task
    -- without an answer is not waiting for one.
    cross join lateral (
      select count(*) filter (where r.outcome = 'done')     as done,
             count(*) filter (where r.outcome = 'not_done') as not_done,
             count(*) filter (where r.id is null and x.withdrawn_at is null) as unanswered
        from public.visit_tasks x
        left join private.current_task_results r
          on r.agency_id = x.agency_id and r.visit_id = x.visit_id and r.visit_task_id = x.id
       where x.agency_id = v.agency_id and x.visit_id = v.id
    ) t
    cross join lateral (
      select count(*) as notes
        from private.current_visit_notes cn
       where cn.agency_id = v.agency_id and cn.visit_id = v.id
    ) n;
  if v_rows > 5000 then
    raise exception 'Choose fewer days';
  end if;

  perform private.log_view(v_me, 'visit_list.viewed', 'agency', v_me.agency_id,
    jsonb_build_object('from', v_from, 'days', p_days, 'rows', v_rows));
  return jsonb_build_object('from', v_from, 'days', p_days, 'time_zone', v_zone, 'visits', v_visits);
end $$;

-- 6. read_visit: one visit in full: the plan, the client's names, the check-in
--    and check-out with their extras, the tasks with every answer, and every
--    note. What counts is marked is_current. Records visit.viewed, about the
--    client, so "who opened this client's record" is one lookup.
--    No limit on size: it holds only what was recorded for this one visit, and a
--    note or answer left out without a word would be worse than a long page.
create function public.read_visit(p_visit_id uuid)
returns jsonb language plpgsql volatile security definer set search_path = ''
as $$
declare
  v_me     public.memberships;
  v_client uuid;
  v_result jsonb;
begin
  select * into v_me from private.manager_reader();

  select v.client_id,
         jsonb_build_object(
           'time_zone', a.time_zone,
           'visit', jsonb_build_object(
             'id',                 v.id,
             'agency_id',          v.agency_id,
             'client_id',          v.client_id,
             'assigned_member_id', v.assigned_member_id,
             'assigned_name',      am.full_name,
             'planned_start',      v.planned_start,
             'planned_end',        v.planned_end,
             'created_by',         v.created_by,
             'created_by_name',    cm.full_name,
             'created_at',         v.created_at,
             'cancelled_at',       v.cancelled_at,
             'cancelled_by',       v.cancelled_by,
             'cancelled_by_name',  xm.full_name,
             'cancel_reason',      v.cancel_reason),
           'client', jsonb_build_object(
             'id',             c.id,
             'display_name',   c.display_name,
             'preferred_name', c.preferred_name),
           'events', (
             select coalesce(jsonb_agg(jsonb_build_object(
                      'id',                   e.id,
                      'agency_id',            e.agency_id,
                      'visit_id',             e.visit_id,
                      'membership_id',        e.membership_id,
                      'author_name',          m.full_name,
                      'kind',                 e.kind,
                      'occurred_at',          e.occurred_at,
                      'received_at',          e.received_at,
                      'latitude',             e.latitude,
                      'longitude',            e.longitude,
                      'accuracy_m',           e.accuracy_m,
                      'location_unavailable', e.location_unavailable,
                      'late_entry',           e.late_entry,
                      'device_id',            x.device_id,
                      'location_reason',      x.location_reason,
                      'is_mock',              x.is_mock)
                      order by e.kind), '[]'::jsonb)  -- check_in, then check_out
               from public.visit_events e
               join public.memberships m
                 on m.agency_id = e.agency_id and m.id = e.membership_id
               left join public.visit_event_extras x
                 on x.agency_id = e.agency_id and x.event_id = e.id
              where e.agency_id = v.agency_id and e.visit_id = v.id),
           'tasks', (
             select coalesce(jsonb_agg(jsonb_build_object(
                      'id',             t.id,
                      'agency_id',      t.agency_id,
                      'visit_id',       t.visit_id,
                      'source_task_id', t.source_task_id,
                      'label',          t.label,
                      'area',           t.area,
                      'sort_order',     t.sort_order,
                      'created_by',     t.created_by,
                      'created_at',     t.created_at,
                      'withdrawn_at',   t.withdrawn_at,
                      'withdrawn_by',   t.withdrawn_by,
                      'answers', (
                        select coalesce(jsonb_agg(jsonb_build_object(
                                 'id',            r.id,
                                 'agency_id',     r.agency_id,
                                 'visit_id',      r.visit_id,
                                 'visit_task_id', r.visit_task_id,
                                 'membership_id', r.membership_id,
                                 'author_name',   m.full_name,
                                 'outcome',       r.outcome,
                                 'reason',        r.reason,
                                 'corrects',      r.corrects,
                                 'occurred_at',   r.occurred_at,
                                 'received_at',   r.received_at,
                                 'late_entry',    r.late_entry,
                                 'is_current',    cr.id is not null)
                                 order by r.occurred_at desc, r.received_at desc, r.id desc), '[]'::jsonb)
                          from public.visit_task_results r
                          join public.memberships m
                            on m.agency_id = r.agency_id and m.id = r.membership_id
                          left join private.current_task_results cr
                            on cr.agency_id = r.agency_id and cr.visit_id = r.visit_id
                           and cr.visit_task_id = r.visit_task_id and cr.id = r.id
                         where r.agency_id = t.agency_id
                           and r.visit_id = t.visit_id
                           and r.visit_task_id = t.id))
                      order by t.sort_order, t.label, t.id), '[]'::jsonb)
               from public.visit_tasks t
              where t.agency_id = v.agency_id and t.visit_id = v.id),
           'notes', (
             select coalesce(jsonb_agg(jsonb_build_object(
                      'id',            n.id,
                      'agency_id',     n.agency_id,
                      'visit_id',      n.visit_id,
                      'membership_id', n.membership_id,
                      'author_name',   m.full_name,
                      'body',          n.body,
                      'corrects',      n.corrects,
                      'occurred_at',   n.occurred_at,
                      'received_at',   n.received_at,
                      'late_entry',    n.late_entry,
                      'is_current',    cn.id is not null)
                      order by n.occurred_at desc, n.received_at desc, n.id desc), '[]'::jsonb)
               from public.visit_notes n
               join public.memberships m
                 on m.agency_id = n.agency_id and m.id = n.membership_id
               left join private.current_visit_notes cn
                 on cn.agency_id = n.agency_id and cn.visit_id = n.visit_id and cn.id = n.id
              where n.agency_id = v.agency_id and n.visit_id = v.id))
    into v_client, v_result
    from public.visits v
    join public.agencies a on a.id = v.agency_id
    join public.clients c on c.agency_id = v.agency_id and c.id = v.client_id
    join public.memberships am on am.agency_id = v.agency_id and am.id = v.assigned_member_id
    join public.memberships cm on cm.agency_id = v.agency_id and cm.id = v.created_by
    left join public.memberships xm on xm.agency_id = v.agency_id and xm.id = v.cancelled_by
   where v.agency_id = v_me.agency_id and v.id = p_visit_id;
  -- Unknown, or another agency's: the same words, so nobody can test an id.
  if not found then
    raise exception 'You cannot see this visit';
  end if;

  perform private.log_view(v_me, 'visit.viewed', 'client', v_client,
    jsonb_build_object('visit', p_visit_id));
  return v_result;
end $$;

-- 7. read_client: one client's details, the responsible person's name, and the
--    usual tasks, stopped ones included. Records client.viewed.
create function public.read_client(p_client_id uuid)
returns jsonb language plpgsql volatile security definer set search_path = ''
as $$
declare
  v_me     public.memberships;
  v_result jsonb;
begin
  select * into v_me from private.manager_reader();

  select jsonb_build_object(
           'client', jsonb_build_object(
             'id',                    c.id,
             'agency_id',             c.agency_id,
             'display_name',          c.display_name,
             'preferred_name',        c.preferred_name,
             'date_of_birth',         c.date_of_birth,
             'address_line1',         c.address_line1,
             'address_line2',         c.address_line2,
             'town',                  c.town,
             'postcode',              c.postcode,
             'latitude',              c.latitude,
             'longitude',             c.longitude,
             'status',                c.status,
             'responsible_member_id', c.responsible_member_id,
             'responsible_name',      m.full_name,
             'created_at',            c.created_at,
             'updated_at',            c.updated_at),
           'tasks', (
             select coalesce(jsonb_agg(jsonb_build_object(
                      'id',         t.id,
                      'agency_id',  t.agency_id,
                      'client_id',  t.client_id,
                      'label',      t.label,
                      'area',       t.area,
                      'sort_order', t.sort_order,
                      'created_by', t.created_by,
                      'created_at', t.created_at,
                      'retired_at', t.retired_at,
                      'retired_by', t.retired_by)
                      order by t.sort_order, t.label, t.id), '[]'::jsonb)
               from public.client_tasks t
              where t.agency_id = c.agency_id and t.client_id = c.id))
    into v_result
    from public.clients c
    join public.memberships m on m.agency_id = c.agency_id and m.id = c.responsible_member_id
   where c.agency_id = v_me.agency_id and c.id = p_client_id;
  if not found then
    raise exception 'You cannot see this client';
  end if;

  perform private.log_view(v_me, 'client.viewed', 'client', p_client_id, '{}'::jsonb);
  return v_result;
end $$;

-- 8. list_clients: every client of the agency, whatever their status or branch,
--    so nobody on hold or discharged is out of reach. No address or date of
--    birth. Records client_list.viewed.
create function public.list_clients()
returns jsonb language plpgsql volatile security definer set search_path = ''
as $$
declare
  v_me      public.memberships;
  v_rows    integer;
  v_clients jsonb;
begin
  select * into v_me from private.manager_reader();

  select count(*),
         coalesce(jsonb_agg(jsonb_build_object(
           'client_id',             c.id,
           'display_name',          c.display_name,
           'status',                c.status,
           'responsible_member_id', c.responsible_member_id,
           'responsible_name',      m.full_name)
           order by c.display_name, c.id), '[]'::jsonb)
    into v_rows, v_clients
    from (select x.id, x.agency_id, x.display_name, x.status, x.responsible_member_id
            from public.clients x
           where x.agency_id = v_me.agency_id
           limit 5001) c
    join public.memberships m on m.agency_id = c.agency_id and m.id = c.responsible_member_id;
  if v_rows > 5000 then
    raise exception 'Too many clients for one list';
  end if;

  perform private.log_view(v_me, 'client_list.viewed', 'agency', v_me.agency_id,
    jsonb_build_object('kind', 'all', 'rows', v_rows));
  return jsonb_build_object('clients', v_clients);
end $$;

-- 9. list_clients_to_schedule: the clients the caller may add a visit for, by the
--    rule of add_visit: active, and their responsible person is the caller or
--    somebody below them. Records client_list.viewed.
create function public.list_clients_to_schedule()
returns jsonb language plpgsql volatile security definer set search_path = ''
as $$
declare
  v_me      public.memberships;
  v_rows    integer;
  v_clients jsonb;
begin
  select * into v_me from private.manager_reader();

  select count(*),
         coalesce(jsonb_agg(jsonb_build_object(
           'client_id',    c.id,
           'display_name', c.display_name)
           order by c.display_name, c.id), '[]'::jsonb)
    into v_rows, v_clients
    from (select x.id, x.display_name
            from public.clients x
           where x.agency_id = v_me.agency_id
             and x.status = 'active'
             and x.responsible_member_id in
                 (select t.membership_id from private.subtree(v_me.id) t)
           limit 5001) c;
  if v_rows > 5000 then
    raise exception 'Too many clients for one list';
  end if;

  perform private.log_view(v_me, 'client_list.viewed', 'agency', v_me.agency_id,
    jsonb_build_object('kind', 'schedule', 'rows', v_rows));
  return jsonb_build_object('clients', v_clients);
end $$;

-- 10. Grants: signed-in users only.
revoke all on function public.list_visits(date, integer) from public, anon;
grant execute on function public.list_visits(date, integer) to authenticated;
revoke all on function public.read_visit(uuid) from public, anon;
grant execute on function public.read_visit(uuid) to authenticated;
revoke all on function public.read_client(uuid) from public, anon;
grant execute on function public.read_client(uuid) to authenticated;
revoke all on function public.list_clients() from public, anon;
grant execute on function public.list_clients() to authenticated;
revoke all on function public.list_clients_to_schedule() from public, anon;
grant execute on function public.list_clients_to_schedule() to authenticated;

commit;
