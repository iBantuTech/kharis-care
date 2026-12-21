-- Kharis Care migration 30: care tasks, the three tables (Task 18, Phase 1).
-- Rules: backend/docs/care-tasks.md.
--
--   public.client_tasks        a client's usual tasks, set by managers.
--   public.visit_tasks         the tasks planned for one visit: copied from the
--                              usual tasks, or added for this visit only.
--   public.visit_task_results  what the carer did, made on the phone.
--
-- Nothing is ever edited. A usual task can be retired once, a visit's task can
-- be withdrawn once, a result never changes. Rows are deleted only by
-- private.erase_client, together with their client (migration 33).
--
-- Nobody writes here through the API. Managers go through the functions of
-- migration 31, phones through the upload door of migration 32.
--
-- Until migration 33 a client who has tasks cannot be erased: the foreign keys
-- refuse it with an error, so nothing is half erased.
--
-- The Supabase CLI does not wrap a migration in a transaction, so this file
-- opens and commits its own: it applies all-or-nothing.
begin;

-- 1. A client's usual tasks.
create table public.client_tasks (
  id          uuid primary key default gen_random_uuid(),
  -- The tenant wall.
  agency_id   uuid not null references public.agencies (id) on delete restrict,
  -- Whose task.
  client_id   uuid not null,
  -- The task in plain words, written by a manager.
  label       text not null,
  -- The care area: the nine of the paper care plan, or other.
  area        text not null,
  -- The order on the list.
  sort_order  integer not null default 0,
  -- Who added it, and when.
  created_by  uuid not null,
  created_at  timestamptz not null default now(),
  -- Who stopped it, and when. Both empty while the task is active.
  retired_at  timestamptz,
  retired_by  uuid,

  -- A visit's task links with (agency_id, source_task_id).
  constraint client_tasks_agency_id_id_key unique (agency_id, id),
  -- The client and the people belong to the same agency as the task.
  constraint client_tasks_client_same_agency_fkey
    foreign key (agency_id, client_id)
    references public.clients (agency_id, id) on delete restrict,
  constraint client_tasks_created_by_same_agency_fkey
    foreign key (agency_id, created_by)
    references public.memberships (agency_id, id) on delete restrict,
  constraint client_tasks_retired_by_same_agency_fkey
    foreign key (agency_id, retired_by)
    references public.memberships (agency_id, id) on delete restrict,
  -- 1 to 200 characters, at least one that is not a space.
  constraint client_tasks_label_check
    check (label ~ '\S' and char_length(label) <= 200),
  constraint client_tasks_area_check
    check (area in ('safe_environment', 'communication', 'breathing', 'eating_drinking',
                    'elimination', 'personal_cleansing_dressing', 'body_temperature',
                    'mobilising', 'sleeping', 'other')),
  constraint client_tasks_sort_order_check
    check (sort_order >= 0),
  -- Retiring is all or nothing.
  constraint client_tasks_retired_complete_check
    check ((retired_at is null) = (retired_by is null))
);

-- "This client's tasks", erasure, and the client foreign key.
create index client_tasks_client_idx
  on public.client_tasks (agency_id, client_id);

-- 2. The tasks of one visit. The label and area are copies, so a visit always
--    shows what was planned. There is no client_id: the visit gives it.
create table public.visit_tasks (
  id             uuid primary key default gen_random_uuid(),
  agency_id      uuid not null references public.agencies (id) on delete restrict,
  -- Which visit.
  visit_id       uuid not null,
  -- The usual task it was copied from. Empty for a task of this visit only.
  source_task_id uuid,
  label          text not null,
  area           text not null,
  sort_order     integer not null default 0,
  -- Who put it on the visit, and when (a task can be added after scheduling).
  created_by     uuid not null,
  created_at     timestamptz not null default now(),
  -- Who withdrew it, and when. Both empty while the task still stands.
  withdrawn_at   timestamptz,
  withdrawn_by   uuid,

  -- A result links with all three, so it can only name a task of its own
  -- visit. Also serves "this visit's tasks" and the visit foreign key.
  constraint visit_tasks_agency_visit_id_key unique (agency_id, visit_id, id),
  -- A usual task is on a visit at most once. Tasks without a source are not
  -- limited (empty values never clash). Also serves the source foreign key.
  constraint visit_tasks_source_once_key unique (agency_id, source_task_id, visit_id),
  constraint visit_tasks_visit_same_agency_fkey
    foreign key (agency_id, visit_id)
    references public.visits (agency_id, id) on delete restrict,
  constraint visit_tasks_source_same_agency_fkey
    foreign key (agency_id, source_task_id)
    references public.client_tasks (agency_id, id) on delete restrict,
  constraint visit_tasks_created_by_same_agency_fkey
    foreign key (agency_id, created_by)
    references public.memberships (agency_id, id) on delete restrict,
  constraint visit_tasks_withdrawn_by_same_agency_fkey
    foreign key (agency_id, withdrawn_by)
    references public.memberships (agency_id, id) on delete restrict,
  -- The same rules as client_tasks.
  constraint visit_tasks_label_check
    check (label ~ '\S' and char_length(label) <= 200),
  constraint visit_tasks_area_check
    check (area in ('safe_environment', 'communication', 'breathing', 'eating_drinking',
                    'elimination', 'personal_cleansing_dressing', 'body_temperature',
                    'mobilising', 'sleeping', 'other')),
  constraint visit_tasks_sort_order_check
    check (sort_order >= 0),
  -- Withdrawing is all or nothing.
  constraint visit_tasks_withdrawn_complete_check
    check ((withdrawn_at is null) = (withdrawn_by is null))
);

-- 3. What the carer did. Codes only, never free text. The current answer for a
--    task: leave out every result that another one corrects, then take the
--    newest by occurred_at (then received_at, then id).
create table public.visit_task_results (
  -- Made on the phone, so a repeated upload can never create a second row.
  id            uuid primary key,
  agency_id     uuid not null references public.agencies (id) on delete restrict,
  visit_id      uuid not null,
  -- Which task of that visit.
  visit_task_id uuid not null,
  -- The author: the member whose phone made the result.
  membership_id uuid not null,
  -- done or not_done.
  outcome       text not null,
  -- Why it was not done. Empty when done.
  reason        text,
  -- The earlier result this one replaces.
  corrects      uuid,
  -- When it happened, by the phone's clock.
  occurred_at   timestamptz not null,
  -- When the server first received it (for a late entry: when it was held).
  received_at   timestamptz not null default now(),
  -- True only when someone above the author filed it from the held shelf.
  late_entry    boolean not null default false,

  -- A correction links with all four (below).
  constraint visit_task_results_correction_key
    unique (agency_id, visit_task_id, membership_id, id),
  -- The task is on that visit, in the same agency (and so is the visit).
  constraint visit_task_results_task_same_visit_fkey
    foreign key (agency_id, visit_id, visit_task_id)
    references public.visit_tasks (agency_id, visit_id, id) on delete restrict,
  constraint visit_task_results_author_same_agency_fkey
    foreign key (agency_id, membership_id)
    references public.memberships (agency_id, id) on delete restrict,
  -- A correction names a result of the same task by the same author.
  constraint visit_task_results_corrects_own_result_fkey
    foreign key (agency_id, visit_task_id, membership_id, corrects)
    references public.visit_task_results (agency_id, visit_task_id, membership_id, id)
    on delete restrict,
  constraint visit_task_results_corrects_not_self_check
    check (corrects <> id),
  constraint visit_task_results_outcome_check
    check (outcome in ('done', 'not_done')),
  -- done has no reason; not_done has exactly one known reason.
  constraint visit_task_results_reason_check
    check ((outcome = 'done') = (reason is null)
           and reason in ('client_declined', 'client_unwell', 'client_unavailable',
                          'not_needed_today', 'could_not_complete', 'other')),
  -- A real moment, not "infinity".
  constraint visit_task_results_occurred_at_check
    check (isfinite(occurred_at))
);

-- "This task's results", "has this visit any result?", and the task foreign key.
create index visit_task_results_task_idx
  on public.visit_task_results (agency_id, visit_id, visit_task_id);
-- "My results" (the read policy and the sync stream), and the author foreign key.
create index visit_task_results_author_idx
  on public.visit_task_results (agency_id, membership_id);
-- "Was this result corrected?", and the correction foreign key.
create index visit_task_results_corrects_idx
  on public.visit_task_results (corrects) where corrects is not null;

-- 4. The guards, on every path (postgres and the service role included).
--    A delete is allowed only while private.erase_client names the client in a
--    setting that lasts for its own transaction (as for visit_events), and only
--    for that client's rows. They do not block DROP TABLE.

-- A usual task can only be retired, once.
create function private.client_tasks_guard()
returns trigger language plpgsql set search_path = ''
as $$
begin
  if tg_op = 'TRUNCATE' then
    raise exception 'Client tasks cannot be deleted';
  end if;
  if tg_op = 'DELETE' then
    if old.client_id::text = current_setting('kharis.erasing_client', true) then
      return old;
    end if;
    raise exception 'Client tasks cannot be deleted';
  end if;
  if old.retired_at is not null and new is distinct from old then
    raise exception 'A retired task cannot be changed';
  end if;
  if new.id            is distinct from old.id
     or new.agency_id  is distinct from old.agency_id
     or new.client_id  is distinct from old.client_id
     or new.label      is distinct from old.label
     or new.area       is distinct from old.area
     or new.sort_order is distinct from old.sort_order
     or new.created_by is distinct from old.created_by
     or new.created_at is distinct from old.created_at then
    raise exception 'A client''s task cannot be changed; retire it and add a new one';
  end if;
  return new;
end $$;
revoke all on function private.client_tasks_guard() from public, anon, authenticated;

create trigger client_tasks_guard_update_delete
  before update or delete on public.client_tasks
  for each row execute function private.client_tasks_guard();
create trigger client_tasks_no_truncate
  before truncate on public.client_tasks
  for each statement execute function private.client_tasks_guard();

-- A visit's task can only be withdrawn, once.
create function private.visit_tasks_guard()
returns trigger language plpgsql set search_path = ''
as $$
begin
  if tg_op = 'TRUNCATE' then
    raise exception 'Visit tasks cannot be deleted';
  end if;
  if tg_op = 'DELETE' then
    if exists (select 1 from public.visits v
                where v.agency_id = old.agency_id
                  and v.id = old.visit_id
                  and v.client_id::text = current_setting('kharis.erasing_client', true)) then
      return old;
    end if;
    raise exception 'Visit tasks cannot be deleted';
  end if;
  if old.withdrawn_at is not null and new is distinct from old then
    raise exception 'A withdrawn task cannot be changed';
  end if;
  if new.id                is distinct from old.id
     or new.agency_id      is distinct from old.agency_id
     or new.visit_id       is distinct from old.visit_id
     or new.source_task_id is distinct from old.source_task_id
     or new.label          is distinct from old.label
     or new.area           is distinct from old.area
     or new.sort_order     is distinct from old.sort_order
     or new.created_by     is distinct from old.created_by
     or new.created_at     is distinct from old.created_at then
    raise exception 'A visit''s task cannot be changed; withdraw it and add a new one';
  end if;
  return new;
end $$;
revoke all on function private.visit_tasks_guard() from public, anon, authenticated;

create trigger visit_tasks_guard_update_delete
  before update or delete on public.visit_tasks
  for each row execute function private.visit_tasks_guard();
create trigger visit_tasks_no_truncate
  before truncate on public.visit_tasks
  for each statement execute function private.visit_tasks_guard();

-- A result never changes.
create function private.visit_task_results_guard()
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
  raise exception 'Task results cannot be changed or deleted';
end $$;
revoke all on function private.visit_task_results_guard() from public, anon, authenticated;

create trigger visit_task_results_no_update_delete
  before update or delete on public.visit_task_results
  for each row execute function private.visit_task_results_guard();
create trigger visit_task_results_no_truncate
  before truncate on public.visit_task_results
  for each statement execute function private.visit_task_results_guard();

-- 5. Row-level security and grants: signed-in users may only read; nobody
--    writes through the API, the service role included (it may read). anon
--    gets nothing.
alter table public.client_tasks enable row level security;
revoke all on public.client_tasks from anon, authenticated;
grant select (id, agency_id, client_id, label, area, sort_order,
              created_by, created_at, retired_at, retired_by)
  on public.client_tasks to authenticated;
revoke insert, update, delete, truncate on public.client_tasks from service_role;

alter table public.visit_tasks enable row level security;
revoke all on public.visit_tasks from anon, authenticated;
grant select (id, agency_id, visit_id, source_task_id, label, area, sort_order,
              created_by, created_at, withdrawn_at, withdrawn_by)
  on public.visit_tasks to authenticated;
revoke insert, update, delete, truncate on public.visit_tasks from service_role;

alter table public.visit_task_results enable row level security;
revoke all on public.visit_task_results from anon, authenticated;
grant select (id, agency_id, visit_id, visit_task_id, membership_id, outcome, reason,
              corrects, occurred_at, received_at, late_entry)
  on public.visit_task_results to authenticated;
revoke insert, update, delete, truncate on public.visit_task_results from service_role;

-- Read a client's usual tasks: an active coordinator, manager or admin sees
-- all of the agency's (as for clients). Carers see none: they get the copy on
-- their visits.
create policy client_tasks_read on public.client_tasks for select to authenticated
  using (agency_id = (select private.current_agency_id())
         and (select private.current_app_role())
               in ('coordinator', 'registered_manager', 'admin'));

-- Read a visit's tasks: coordinators and above, the whole agency; any other
-- active member, only the tasks of visits assigned to them.
create policy visit_tasks_read on public.visit_tasks for select to authenticated
  using (agency_id = (select private.current_agency_id())
         and ((select private.current_app_role())
                in ('coordinator', 'registered_manager', 'admin')
              or visit_id in (select v.id from public.visits v
                               where v.agency_id = (select private.current_agency_id())
                                 and v.assigned_member_id = (select private.current_membership_id()))));

-- Read results: coordinators and above, the whole agency; any other active
-- member, only the results they wrote.
create policy visit_task_results_read on public.visit_task_results for select to authenticated
  using (agency_id = (select private.current_agency_id())
         and ((select private.current_app_role())
                in ('coordinator', 'registered_manager', 'admin')
              or membership_id = (select private.current_membership_id())));

commit;
