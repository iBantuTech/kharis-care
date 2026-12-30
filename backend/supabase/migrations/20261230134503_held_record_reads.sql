-- Kharis Care migration 40: logged reads of held records (Task 19a, Phase 1).
-- Rules: backend/docs/manager-reads.md and held-records.md.
--
-- Two functions for people strictly above the author in the staff tree, the same
-- people who may decide a held record. They follow the pattern of migration 39:
-- private.manager_reader(), ONE statement for the whole answer, private.log_view()
-- (which checks the caller again), one json document. No agency lock.
--
-- held_records.client_id is never returned: signed-in users may not read it
-- (migration 27). It is used for one thing only, as the subject of the log row.
--
-- The Supabase CLI does not wrap a migration in a transaction, so this file
-- opens and commits its own: it applies all-or-nothing.
begin;

-- 1. list_held_records: one status, at most 200 at a time, without any content.
--    Waiting records: oldest first. Decided ones: newest first, by arrival.
--    "next" is the place of the last record on this page, or null when there is
--    no more; the caller sends it back unchanged as p_after. It is a place, never
--    a row count, so a record decided between two pages makes no other record go
--    missing. It gives no rights: the caller's own team is worked out every time.
--    "total" counts the whole status, on every page. Records held_record_list.viewed.
create function public.list_held_records(p_status text default 'held', p_after jsonb default null)
returns jsonb language plpgsql volatile security definer set search_path = ''
as $$
declare
  v_me      public.memberships;
  v_at      timestamptz;
  v_id      uuid;
  v_total   bigint;
  v_rows    bigint;
  v_records jsonb;
  v_next    jsonb;
begin
  select * into v_me from private.manager_reader();
  if p_status is null or p_status not in ('held', 'accepted', 'dismissed') then
    raise exception 'Unknown status';
  end if;
  if p_after is not null then
    begin
      v_at := (p_after ->> 'received_at')::timestamptz;
      v_id := (p_after ->> 'id')::uuid;
    exception when data_exception then
      v_at := null;  -- not a time or not an id: refused just below
    end;
    if v_at is null or v_id is null then
      raise exception 'This page does not exist';
    end if;
  end if;

  with mine as materialized (
    select h.id, h.agency_id, h.membership_id, h.target_table, h.reason_code,
           h.status, h.received_at, h.decided_at
      from public.held_records h
     where h.agency_id = v_me.agency_id
       and h.status = p_status
       -- Strictly below the caller: depth 0 is the caller.
       and h.membership_id in (select t.membership_id
                                 from private.subtree(v_me.id) t where t.depth > 0)
  ), numbered as (
    select x.*,
           case when p_status = 'held'
                then row_number() over (order by x.received_at, x.id)
                else row_number() over (order by x.received_at desc, x.id desc) end as place
      from mine x
     where p_after is null
        or (p_status = 'held'  and (x.received_at, x.id) > (v_at, v_id))
        or (p_status <> 'held' and (x.received_at, x.id) < (v_at, v_id))
  ), page as (
    -- One more than a page holds, only to know whether there is a next page.
    select * from numbered where place <= 201
  )
  select (select count(*) from mine),
         count(*) filter (where p.place <= 200),
         coalesce(jsonb_agg(jsonb_build_object(
           'held_id',          p.id,
           'author_member_id', p.membership_id,
           'author_name',      m.full_name,
           'target_table',     p.target_table,
           'reason_code',      p.reason_code,
           'status',           p.status,
           'received_at',      p.received_at,
           'decided_at',       p.decided_at)
           order by p.place) filter (where p.place <= 200), '[]'::jsonb),
         case when count(*) > 200 then
           (jsonb_agg(jsonb_build_object('received_at', p.received_at, 'id', p.id))
             filter (where p.place = 200)) -> 0 end
    into v_total, v_rows, v_records, v_next
    from page p
    join public.memberships m
      on m.agency_id = p.agency_id and m.id = p.membership_id;

  perform private.log_view(v_me, 'held_record_list.viewed', 'agency', v_me.agency_id,
    jsonb_build_object('status', p_status,
                       'page', case when p_after is null then 'first' else 'next' end,
                       'rows', v_rows));
  return jsonb_build_object('total', v_total, 'records', v_records, 'next', v_next);
end $$;

-- 2. read_held_record: one held record with its content, and the names of the
--    author and of the person who decided. Records held_record.viewed about the
--    client, so "who opened this client's record" stays one lookup. When the
--    client is not known (also after an erasure) the log row is about the held
--    record, and says so.
create function public.read_held_record(p_held_id uuid)
returns jsonb language plpgsql volatile security definer set search_path = ''
as $$
declare
  v_me     public.memberships;
  v_client uuid;
  v_table  text;
  v_result jsonb;
begin
  select * into v_me from private.manager_reader();

  select h.client_id, h.target_table,
         jsonb_build_object(
           'id',              h.id,
           'agency_id',       h.agency_id,
           'membership_id',   h.membership_id,
           'author_name',     m.full_name,
           'target_table',    h.target_table,
           'record_id',       h.record_id,
           'payload',         h.payload,
           'reason_code',     h.reason_code,
           'status',          h.status,
           'received_at',     h.received_at,
           'decided_by',      h.decided_by,
           'decided_by_name', d.full_name,
           'decided_at',      h.decided_at,
           'dismiss_reason',  h.dismiss_reason,
           'dismiss_note',    h.dismiss_note)
    into v_client, v_table, v_result
    from public.held_records h
    join public.memberships m
      on m.agency_id = h.agency_id and m.id = h.membership_id
    left join public.memberships d
      on d.agency_id = h.agency_id and d.id = h.decided_by
   where h.agency_id = v_me.agency_id
     and h.id = p_held_id
     and h.membership_id in (select t.membership_id
                               from private.subtree(v_me.id) t where t.depth > 0);
  -- Unknown, another agency's, the caller's own or not below them: the same words.
  if not found then
    raise exception 'You cannot see this record';
  end if;

  if v_client is not null then
    perform private.log_view(v_me, 'held_record.viewed', 'client', v_client,
      jsonb_build_object('held_record', p_held_id, 'target_table', v_table));
  else
    perform private.log_view(v_me, 'held_record.viewed', 'held_record', p_held_id,
      jsonb_build_object('held_record', p_held_id, 'target_table', v_table, 'client', 'not_known'));
  end if;
  return v_result;
end $$;

-- 3. Rights: signed-in users only; the functions decide who gets an answer.
revoke all on function public.list_held_records(text, jsonb) from public, anon;
grant execute on function public.list_held_records(text, jsonb) to authenticated;
revoke all on function public.read_held_record(uuid) from public, anon;
grant execute on function public.read_held_record(uuid) to authenticated;

commit;
