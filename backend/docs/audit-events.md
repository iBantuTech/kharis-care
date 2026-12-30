# Audit events: what is recorded, and who can see it

Status: designed by the user and the planner on 2026-12-10 (Task 5). Do not change a rule here without the user's agreement. Later tasks add rows to the catalogue below.

## Purpose

A permanent, tamper-resistant record of who did what to whom, and when, and of which manager looked at which client's data. Each event is written by the same function that makes the change or gives the data, in the same transaction, so a call that fails or is refused leaves no event.

The table is `public.audit_events` (migration 9). The functions that write to it were wired up in migration 10.

## Rules

- **Ids and codes only in `details`.** Never a name, never free text. An append-only log cannot forget personal data, so names are looked up from the live tables by id.
- **No API writes.** Signed-in users may only read. Nobody can insert, update or delete through the API, the service role included (it may read). Rows are written only by `private.record_audit`, which no API role can call.
- **Immutable on every path.** Update, delete and truncate all fail with "Audit events cannot be changed or deleted", for `postgres` and the privileged path too.
- **Refused or failed attempts are not recorded.** They roll back with the failed call.
- **Managers' views of client and care data are recorded** (since migrations 39 to 41; decided by the user on 2026-12-21, Spec 7.2). A coordinator or above reads it only through functions that write one event for each view: no event, no data. The event says who looked, at what and when, never what they saw. Not recorded: people reading their own rows, phone copies, operators' reads, and data that is not about clients or care (staff profiles, this log). See [manager-reads.md](manager-reads.md).
- **Kept forever in v1.** No retention or deletion job.
- **Source.** `app` means a signed-in person did it, and the actor is recorded. `operator` means the service role or SQL editor did it (no actor). `system` is reserved for later automatic jobs (no actor).
- **Size.** `details` is a JSON object of at most 2,048 bytes.
- **Request references.** The `request_ref` of `client.erased` and `client.operator_discharged` is a reference code such as `ERASE-2027-001` or `DISCH-2027-001`, never a name. See [clients.md](clients.md).
- **Staff profiles.** Staff profile events never hold the phone number or the hours, only which columns changed and whether it was a self-change or a clear. See [staff-profiles.md](staff-profiles.md).
- **Held records.** Held record events never hold the note itself or the words written when dismissing it. The actor of `held_record.created` is the author, even when they are deactivated. For a probe note, `held_record.accepted` is also the late-entry marker; a visit event, a task answer and a visit note have their own `late_entry` column. No words of a visit note, and no extra fact of a visit event, ever go in the log; storing a note or extras writes no event (see [visit-notes.md](visit-notes.md)). See [held-records.md](held-records.md).
- **Visits.** The audit entries `visit.added` and `visit.cancelled` hold ids and the reason code only: never times, names or addresses. They stay when a client is erased. A check-in or check-out writes **no** audit event: it is a row in `visit_events`, which has an author and times, cannot be changed, and is deleted only when its client is erased. Holding one, and deciding it, is audited like any held record. See [visits.md](visits.md).
- **Care tasks.** Task events hold ids, the care area's code and a number of visits. **Never the label:** it can describe someone's health, and this log cannot forget. An answer to a task writes **no** audit event: like a check-in, it is a permanent row with an author and times. Holding one, and deciding it, is audited. The tasks that `add_visit` copies onto a new visit write no events of their own. See [care-tasks.md](care-tasks.md).

## Who can see what

- The caller must be an active member of the agency. Other agencies, platform staff, deactivated members and `anon` see nothing.
- You see events whose actor is you or anyone beneath you in the staff tree (`private.my_team_ids()`, built on `private.subtree`). The owner therefore sees every `app` event of the agency.
- Events with no actor (`operator`, `system`) are visible to admins only.
- Visibility follows the tree as it is now, not as it was when the event happened. If a member moves to another branch, their past events move with them: the new branch sees them, the old one no longer does. Deactivated members beneath you stay visible.
- Operators read the full log with the service role or the SQL editor.

## Action catalogue

| Action | Source | Subject | `details` keys (ids and codes only) | Written by |
|---|---|---|---|---|
| `member.added` | app | member (the new one) | `role`, `managed_by` | `add_member` |
| `member.renamed` | app | member | `by_self` (true or false) | `rename_member` |
| `member.deactivated` | app | member | `reports_moved` (number); `receiver` (membership id), present only when at least one report moved | `deactivate_member` |
| `member.reactivated` | app | member | `manager` (membership id) | `reactivate_member` |
| `member.reassigned` | app | member | `from_manager`, `to_manager` (membership ids) | `reassign_member` |
| `member.role_changed` | app | member | `from_role`, `to_role`, `moved` (number) | `change_member_role` |
| `member.owner_created` | operator | member | none | `private.create_owner` |
| `agency.contained` | operator | agency (its id) | `members_deactivated` (number). Written only if the agency exists; an unknown id still returns 0 with no event (decided by the user on 2026-12-10). | `private.contain_agency` |
| `client.added` | app | client | `responsible` (membership id), `status` | `add_client` |
| `client.updated` | app | client | `fields` (array of changed column names, never values) | `update_client_details` |
| `client.status_changed` | app | client | `from_status`, `to_status` | `set_client_status` |
| `client.responsible_changed` | app | client | `from_responsible`, `to_responsible` (membership ids) | `change_client_responsible`; also `deactivate_member` and `change_member_role`, one per moved client |
| `client.erased` | operator | client | `request_ref` (the written request's reference) | `private.erase_client` |
| `client.operator_discharged` | operator | client | `from_status`, `request_ref` (the operator's written record). Its own action, separate from `client.status_changed`, so that event keeps its fixed keys (decided by the user on 2026-12-11). | `private.discharge_client` |
| `staff_profile.phone_updated` | app | staff_profile (the member's membership id) | `by_self` (true or false), `cleared` (true or false). Never the number. | `update_staff_phone` |
| `staff_profile.hours_updated` | app | staff_profile (the member's membership id) | `fields` (array of changed column codes, never values). When the owner sets their own hours, actor and subject are the same. | `update_staff_hours` |
| `held_record.created` | app | held_record | `reason_code`, `target_table`, `record_id` (the record's own id, made on the phone) | `submit_probe_note`, `submit_visit_event`, `submit_task_result`, `submit_visit_note` |
| `held_record.accepted` | app | held_record | `reason_code` (why it had been held), `record_id` | `accept_held_record` |
| `held_record.dismissed` | app | held_record | `reason_code` (why it had been held), `dismiss_reason`. Never the dismiss note. | `dismiss_held_record` |
| `visit.added` | app | visit | `client` (client id), `assigned` (membership id). Never the planned times. | `add_visit` |
| `visit.cancelled` | app | visit | `reason` (the cancel reason code) | `cancel_visit` |
| `client_task.added` | app | client_task | `client` (client id), `area` (code), `visits` (number of open visits it was put on). Never the label. | `add_client_task` |
| `client_task.retired` | app | client_task | `client` (client id), `area` (code), `visits` (number of open visits it was withdrawn from) | `retire_client_task` |
| `visit_task.added` | app | visit_task | `visit` (visit id), `area` (code). Never the label. | `add_visit_task` |
| `visit_task.withdrawn` | app | visit_task | `visit` (visit id), `area` (code) | `withdraw_visit_task` |
| `client.viewed` | app | client | none | `read_client` |
| `visit.viewed` | app | client (the visit's) | `visit` (visit id) | `read_visit` |
| `held_record.viewed` | app | client when known, otherwise held_record | `held_record` (its id), `target_table`; and `client` = `not_known`, present only when the client is not known (also after an erasure) | `read_held_record` |
| `visit_list.viewed` | app | agency (its id) | `from` (the first day), `days`, `rows` (numbers) | `list_visits` |
| `client_list.viewed` | app | agency (its id) | `kind` (`all` or `schedule`), `rows` (number) | `list_clients`, `list_clients_to_schedule` |
| `held_record_list.viewed` | app | agency (its id) | `status`, `page` (`first` or `next`), `rows` (number) | `list_held_records` |

The test `audit_wiring_test.sql` (K01) checks that every member and agency event has exactly the keys listed here; `client_functions_test.sql` (K01) does the same for client events, and `client_follow_test.sql` checks the moves written by `deactivate_member` and `change_member_role`. `staff_profile_functions_test.sql` (K01) does the same for staff profile events, and (K03) checks that no staff profile event holds a digit. `held_records_test.sql` (S11) and `held_record_decisions_test.sql` (A04, D04) check the exact keys of the held record events (`visit_event_upload_test.sql` H25 and A04 for visit events), and D11 checks that none holds text from a note. `visit_functions_test.sql` (K01, K02) checks the exact details of the visit events, and (K05) that none holds text. `care_task_functions_test.sql` (K01) checks the exact keys of the four care task events, and (K03) that none holds a label. `task_result_upload_test.sql` (H15, A04) checks the held record events of task answers. `visit_note_upload_test.sql` (H15, A04) checks the held record events of visit notes, and (H16) that no event holds any words of a note; `visit_event_extras_test.sql` (U03) that none holds an extra. `carer_attack_test.sql` (K06) checks the exact subject and details of the six `viewed` events, and `manager_read_lists_test.sql` (G07), `read_visit_test.sql` (G04), `read_client_test.sql` (G04) and `held_record_reads_test.sql` (G06) that none holds a name, words or a location. A new action needs a new row here and in the matching test.

## Adding a new action

1. Add a row to the catalogue above, with ids and codes only.
2. Call `private.record_audit(agency, source, actor, action, subject_type, subject_id, details)` inside the function that makes the change, after the change.
3. Add a wiring test and a row to the K01 list.

For a function that only **shows** client or care data, use `private.log_view` instead of step 2 (it checks the caller again first), and give the function a kind and a call in `carer_attack_test.sql` (K01 to K07). See [manager-reads.md](manager-reads.md).
