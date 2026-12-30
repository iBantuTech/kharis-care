# Clients: what we store, who can see and change it, and how a client is erased

Status: designed by the user and the planner; decisions confirmed by the user on 2026-12-10 (Task 6). This is the source of truth for client rules. Do not change a rule here without the user's agreement.

Built in migration 11 (`clients`: the table), migration 12 (`client_functions`: the functions) and migration 13 (`client_follow_responsible`: clients follow their responsible person).

## Purpose

A client is a person the agency cares for at home. We store the minimum needed to schedule visits and to check that a carer is at the right place (geostamp). Medical details, NHS number, next of kin, key-safe codes and care plans come in later tasks.

## The table `public.clients`

| Column | Why it exists |
|---|---|
| `id` | Permanent client id. Visits, care plans and medical records will point at it. It can never be changed, on any path: the audit history and erasure requests identify the client by it. |
| `agency_id` | The tenant wall. Every read filters on it. An agency with clients cannot be deleted. |
| `display_name` | What staff see on rotas and lists. Required, at most 200 characters. |
| `preferred_name` | What the client likes to be called. Optional, at most 200. |
| `date_of_birth` | Identifies the person; age-based care rules come later. Required, not in the future. |
| `address_line1`, `address_line2`, `town` | Where visits happen. Line 1 and town required; line 2 optional. Each at most 200. |
| `postcode` | Grouping visits by area. Required, at most 12. No UK format check (geocoding later can check it). |
| `latitude`, `longitude` | The point a carer's location is checked against. Both set or both empty; latitude -90 to 90, longitude -180 to 180; 6 decimal places. |
| `status` | `active`, `on_hold` or `discharged` (below). Starts as `active`. |
| `responsible_member_id` | The coordinator or manager answerable for this client's care overall (below). |
| `created_at`, `updated_at` | Housekeeping; `updated_at` is kept by a trigger. |

Text fields that are set must contain a real character (not only spaces). Later client tables link with `(agency_id, client_id)`, so a record can never point at another agency's client.

## Statuses

- `active`: receiving care; visits can be scheduled.
- `on_hold`: a temporary pause (hospital stay, holiday). The record is kept; no visits.
- `discharged`: care has ended. The record is kept.

Every move between the three is allowed, including `discharged` back to `active` or `on_hold`: people come back.

## The responsible person

- The responsible person is answerable for the client's care overall. It is NOT who visits on a given day; that is the rota (a later task).
- **Rule:** the responsible person is an active member of the same agency whose role is not carer. It is checked when the transaction commits, so a function can move clients and change a member in one go.
- **When it is checked:**
  - On every path, the operator path included: when a client is added or its responsible person changes, and when a member becomes a carer.
  - When a member is deactivated: for signed-in users only. The operator path (`contain_agency`, hand repairs in the SQL editor) may leave a client with a deactivated responsible person, the same way it may leave a member under a deactivated manager (decided by the user on 2026-12-10). Such a client can still be edited; `change_client_responsible` gives it an active responsible person again.

## Who can see clients

- An active coordinator, manager or admin of the agency sees ALL of the agency's clients (agency-wide, not only their branch), for the same reason as the staff directory: cover and "nobody forgotten" need the whole agency.
- **They see them only through functions that log each view** (since migration 41): `list_clients`, `list_clients_to_schedule` and `read_client`. Nobody who signs in can read the table directly: "permission denied". See [manager-reads.md](manager-reads.md).
- The client's usual care tasks come with `read_client`, for the same people; carers never get them. See [care-tasks.md](care-tasks.md).
- Carers have **no API read** of clients (decided in Task 16). A carer's phone receives, through the sync stream only, the 11 approved columns of the clients they have any visit with, cancelled ones included (since Task 16b), from the narrow copy `carer_client_details` (migration 25), never from `clients`: never `status`, `responsible_member_id`, `created_at` or `updated_at`. `clients` itself is never published, because PowerSync's first copy of a table reads every column. See [visits.md](visits.md).
- Deactivated members, other agencies, platform staff and `anon` see nothing.

## Who can change clients

Signed-in staff change clients only through four functions. Nobody can insert, update or delete the table directly through the API.

- **The branch rule.** You may act on a client when its responsible person is you or anyone below you in the staff tree. A responsible person you choose must also be you or below you, active, and not a carer. Example: a coordinator can only manage their own clients; a manager can manage their own and their coordinators'.
- `add_client(...)`: an active coordinator or above adds a client. Status starts as `active`. Carers get "Your role cannot add clients".
- `update_client_details(client, ...)`: replaces all nine detail fields at once (name, preferred name, date of birth, address lines, town, postcode, latitude, longitude), as a form does.
  - A blank optional field (preferred name, address line 2) is saved as empty.
  - Coordinates are compared to 6 decimal places, so resending the same point is not a change.
  - An update that changes nothing changes no row and writes no event.
- `set_client_status(client, status)`: any move between the three statuses. The same status again is refused ("This client already has that status").
- `change_client_responsible(client, new person)`: the current and the new responsible person must both be in your branch. The same person again is refused.
- An unknown client, another agency's client and a client outside your branch all get the same error, "You cannot change this client", so nobody can tell whether a client exists.
- Missing or wrong details get plain messages ("A name is required", "Give both latitude and longitude, or neither", ...). The table's checks stay as the safety net.
- Every function follows the write-fencing pattern in `CLAUDE.md` and writes one audit event in the same transaction. Refused calls write none.
- **Nobody in the app can delete a client**, owners and admins included. See Erasure.

## Clients follow their responsible person

- **Deactivation** (`deactivate_member`): the member's clients move to the same person who receives their reports (the nearest active person above them). One `client.responsible_changed` event per client, with the deactivator as actor.
- **Demotion to carer** (`change_member_role`): the same, to the same person who receives their reports.
- **Promotion, and demotion to any role but carer:** clients stay.
- **Reassign** (`reassign_member`): clients stay with the member and move with them into the new branch.
- **Reactivation:** clients do not move back, just as reports do not.
- **Safety net:** if a member change ever forgot to move the clients, the commit-time rule would refuse the whole change. A client is never left without a responsible person.

The `member.deactivated` and `member.role_changed` events are unchanged: their counts (`reports_moved`, `moved`) count members only.

## Audit events

`client.added`, `client.updated`, `client.status_changed`, `client.responsible_changed`, `client.operator_discharged` and `client.erased`. Ids and codes only: never a name, address or date of birth (`client.updated` lists changed column names, never values). Details in [audit-events.md](audit-events.md).

## Erasure (operators only)

`private.erase_client(client id, request reference)` is the one and only way to delete a client. It is not available to the app, admins or owners; only the service role and the SQL editor can run it.

**Whether a record may legally be erased is for the agency's data-protection adviser, not this function or this document.** What follows is the technical procedure; it is general information, not legal advice. Care records may have to be kept for a set period.

### Procedure (the paper trail)

1. A written erasure request arrives. Give it a reference such as `ERASE-2027-001` (capital letters, digits and hyphens, 3 to 40 characters). Keep the letter itself **outside** the database.
2. The data-protection adviser decides whether the record may be erased. Keep their decision with the letter.
3. The client must be discharged first. The function refuses any other status.
   - Normally this is done in the app, by the client's responsible person or someone above them (`set_client_status`), which records `client.status_changed`.
   - If nobody in the agency can act (for example after `contain_agency`), the operator runs, in the SQL editor or with the service role:
     `select private.discharge_client('<client id>', 'DISCH-2027-001');`
     It takes the agency lock itself, refuses an unknown or already-discharged client, changes only the status, and records `client.operator_discharged` (operator, no actor, `from_status` and the reference). The reference points at the operator's written record of why (capital letters, digits and hyphens, 3 to 40 characters; never a name). It works for a client of any agency, but use it only when the app route is impossible (decided by the user on 2026-12-11). It must run under READ COMMITTED (the default).
4. In the SQL editor (or with the service role), run:
   `select private.erase_client('<client id>', 'ERASE-2027-001');`
   It must run under READ COMMITTED (the default).
5. Check that the client is gone, that a `client.erased` event holds the reference, that no held record still points at the client (`select count(*) from public.held_records where client_id = '<client id>';` gives 0), that no visit is left (`select count(*) from public.visits where client_id = '<client id>';` gives 0; a visit's events, tasks and answers cannot exist without the visit, so none is left either), that no usual task is left (`select count(*) from public.client_tasks where client_id = '<client id>';` gives 0), and that no copy is left (`select count(*) from public.carer_client_details where client_id = '<client id>';` gives 0).
6. Record the outcome alongside the letter.

### Rules

- **Never put a name in the reference.** It is kept forever in the audit log.
- **An erased id is never erased again.** The function refuses any id that already has a `client.erased` event, in any agency, so a delayed retry cannot erase a different record. Operators never insert a client with a chosen id; new clients always get a fresh one.
- The function takes the agency lock, re-reads the client, deletes everything that points at it (held records are emptied), then the client, and writes `client.erased` (source `operator`, no actor, `details = {"request_ref": ...}`).
- Held records can point at a client: held visit events (migration 27) and held task answers (migration 32) do, whenever their visit is known. They are **emptied, not deleted** (migration 21): the content, the client link and the dismiss note go; the row stays with its ids, codes and decision. See [held-records.md](held-records.md).
- **The order** (migration 33): the answers to tasks, the visits' tasks, the visit events, the visits, the usual tasks, the carer's copy, and the client last.
- **Care tasks** (migration 33): the client's usual tasks, the tasks of their visits and every answer are deleted. Nothing else can ever delete them. Their `client_task.*` and `visit_task.*` audit events stay: they never held a label.
- **Visit events** (migration 28), the check-ins and check-outs with their locations, are deleted before their visits. Nothing else can ever delete a visit event.
- **A phone that sends after the erasure:** a new event is held without its location, because there is no client left to link it to. A new answer to a task is held too, without a client; it holds only ids and codes. Both can only be dismissed. One that was already held is recognised, and nothing new is kept. See [visits.md](visits.md).
- **Visits** (migration 23) are deleted with the client, cancelled ones included. Their `visit.*` events stay (ids and codes only).
- **The carer's copy** in `carer_client_details` (migration 25) is deleted with the client.
- **Every later task that adds a table with a `client_id` must add it to `erase_client`**, at the `-- ERASE: add every table with a client_id here` marker, children before parents. A table that hangs from a visit has no `client_id`, but must be added there too (as `visit_events`, `visit_tasks` and `visit_task_results`).
- The audit log keeps the client id and the reference and nothing else. It never held personal data, so nothing in it needs erasing.

## Protection

- Row-level security is on, with no policy: nothing is open to signed-in users (the read policy `clients_read` was dropped in migration 41).
- `authenticated` and `anon` have no rights at all on the table.
- The service role keeps select, insert and update for operator repairs, but cannot delete or truncate, so the paper trail cannot be skipped through the API (decided by the user on 2026-12-10). The SQL editor (as `postgres`) still can delete: operators must always use `erase_client` instead.
- The commit-time rule (`clients_responsible` on clients, `memberships_client_responsible` on memberships).
- The id never changes: `clients_id_immutable` refuses it on every path, the service role and the SQL editor included ("A client's id cannot be changed").
- A trigger copies the 11 phone columns to `carer_client_details` whenever a client is added or one of them changes (on every path). Because the copy is linked without cascade, a client cannot be deleted directly while it exists: `erase_client` is the way.
- **Operators editing clients by hand** (a repair in the SQL editor) take the agency lock first, in the same transaction: `select pg_advisory_xact_lock(hashtextextended('<agency uuid>'::uuid::text, 0));`. Member changes and the client functions hold that lock while they move clients, so a repair then waits for them instead of racing them (without it, Postgres may cancel one of the two, and it must be run again).

## Not built yet

Medical details, key-safe codes, NHS number, next of kin, the full care plan (a first list of care tasks exists: [care-tasks.md](care-tasks.md)), family access, rota screens (Phase 2), geocoding. Each comes in its own task.

Contact details, next of kin, allergies and notes: a separate task, each field with a carer yes or no (see [visits.md](visits.md)).

## Tests

- `clients_test.sql` (61): the table's protection (the permanent id included), row checks, the commit-time rule, that nobody reads the table directly, and who gets what from the functions.
- The tests of the three functions are listed in [manager-reads.md](manager-reads.md).
- `client_functions_test.sql` (82): the four functions and erasure, their refusals, events and grants.
- `client_follow_test.sql` (19): clients follow their responsible person, the safety net, containment, and the unchanged grants of the two replaced functions.
- `operator_discharge_test.sql` (24): the operator's discharge: who may run it, its refusals, that only the status changes, its one event, and the responsible-person rule afterwards, a contained agency included.
- `client_isolation_test.sql` (1): `set_client_status` refuses to run outside READ COMMITTED, with the generic message.
- `held_record_decisions_test.sql` (E01 to E10): erasing a client empties their held records and leaves another client's alone.
- `visit_event_rules_test.sql` (E01 to E12, L01 to L05): erasing a client deletes their visit events, empties the held ones and leaves no location behind, also when a phone sends afterwards.
- `task_result_rules_test.sql` (E01 to E11, L01 to L04): erasing a client deletes their tasks and answers, empties the held ones and leaves no words about the client behind, also when a phone sends afterwards.
- `visit_functions_test.sql` (E01 to E05): erasing a client deletes their visits and keeps the events; `sync_guard_test.sql` (S08, S09): the copy's 11 columns; S07: `clients` is never published.
- `carer_client_details_test.sql` (24): the copy follows its client, nobody reads it through the API, and erasure removes it.
