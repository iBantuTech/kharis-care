# Held records: nothing a phone sends is ever dropped

Status: golden rule decided by the owner on 2026-12-14; design approved by the owner on 2026-12-14 (Task 13, Part A); extended to visit events on 2026-12-18 (Task 16b) and to task answers on 2026-12-21 (Task 18). This is the source of truth for held records. Do not change a rule here without the owner's agreement.

Built in migration 20 (`20261214215711_held_records.sql`: the table and the upload door) and migration 21 (`20261215051302_held_record_decisions.sql`: accept, dismiss and erasure). Migration 27 (`20261218111736_submit_visit_event.sql`) added the first real care record, visit events. Migration 32 (`20261221125856_submit_task_result.sql`) added answers to care tasks. Migration 36 (`20261221210407_visit_note_doors.sql`) added visit notes. The shelf now takes four kinds of record: the throwaway `sync_probe` notes, `visit_events` (check-ins and check-outs, see [visits.md](visits.md)), `visit_task_results` (answers to tasks, see [care-tasks.md](care-tasks.md)) and `visit_notes` (what a carer writes in words, see [visit-notes.md](visit-notes.md)). Later care tables reuse the design.

## Purpose

In sync test T4b, a carer was deactivated while offline. The server rightly refused their two unsent notes, and the app then threw the notes away. They ended up nowhere.

**The golden rule: a record a phone sends is never dropped.** The server either files it normally, or **holds** it, with a reason, for someone above the author to decide. Care is never blocked: a refused record is held, not lost.

Three places take part:

- **The upload door:** one per kind of record. The phone sends every note to `submit_probe_note`, every check-in or check-out to `submit_visit_event`, every task answer to `submit_task_result` and every visit note to `submit_visit_note`.
- **The shelf** (`held_records`): where a note waits when it cannot be filed.
- **The decision** (`accept_held_record`, `dismiss_held_record`): a person above the author files it or puts it aside, once.

## The table `public.held_records`

| Column | Why it exists |
|---|---|
| `id` | The held record's own id. People decide by it. |
| `agency_id` | The tenant wall. |
| `membership_id` | The author: the member whose phone sent the record. |
| `target_table` | Which kind of record it is: `sync_probe`, `visit_events`, `visit_task_results` or `visit_notes`. |
| `record_id` | The record's own id, made on the phone. |
| `payload` | The record exactly as the phone sent it (a JSON object, at most 4,096 bytes). One exception: when the visit is not known, a visit event is kept without its location, and any text that is not one of our codes is left out (below). Emptied only by erasure. |
| `client_id` | The client the record is about, so erasure can find it. Always empty for the probe. For a visit event or a task answer: the visit's client, whenever the visit is known. **Signed-in users cannot read this column** (migration 27): an author could otherwise learn the client of a colleague's visit. The audit event `held_record.viewed` may name the client; that is safe, because anyone who can see another person's event is a coordinator or above, and they may see all the agency's clients anyway. |
| `reason_code` | Why it was held (below). |
| `status` | `held`, `accepted` or `dismissed`. Starts as `held`. |
| `received_at` | When the server first received it. |
| `decided_by`, `decided_at` | Who decided, and when. Empty while held. |
| `dismiss_reason` | Why it was dismissed (codes below). |
| `dismiss_note` | Optional words from the person who dismissed it, at most 500 characters. Never copied into the audit log. |

- One row per record: unique on `(agency_id, target_table, record_id)`, so a repeated upload is recognised.
- The author, the decider and the client always belong to the same agency (composite foreign keys).
- The decision columns always match the status (`held_records_decision_check`).
- **Rows are never deleted or truncated**, on any path, the SQL editor included.
- **Only two changes are allowed**, on any path: one decision (`held` to `accepted` or `dismissed`) and an erasure. Anything else fails with "Held records can only be decided or erased".

## The probe's door: `public.submit_probe_note`

```
submit_probe_note(
  p_id uuid, p_agency_id uuid, p_membership_id uuid, p_note text,
  p_corrects uuid, p_device_created_at timestamptz
) returns jsonb
```

It takes exactly what the phone would have inserted into `sync_probe`. Signed-in users only.

### Results

`{"outcome": ..., "reason_code": ...}`. A normal refusal is a result, never an error.

| `outcome` | `reason_code` | Meaning for the phone |
|---|---|---|
| `stored` | null | Filed in `sync_probe`. Done. |
| `duplicate` | null | Already filed (a repeated upload, or a held note that was accepted since). Done. |
| `held` | a code below | On the shelf, waiting for a decision. Safe on the server; stop sending it. |
| `already_held` | a code below | It was already on the shelf. Also returned after it was **dismissed**. Stop sending it. |

### Reason codes

| Code | When |
|---|---|
| `author_not_active` | The author's membership was not active when the record arrived. |
| `access_changed` | The author's access changed while the request was running: they were active at first but no longer when the function took its locks, or a carer was promoted at that moment. |
| `agency_contained` | Either of the above, and the agency has **no active member left**. `contain_agency` sets no flag on the agency, so this is how it is recognised. |
| `invalid_record` | The author is active, but the record breaks a rule: a blank note or one over 200 characters; no device time; it corrects itself or a note that is not filed in this agency; or its id is already used by another member's note. This points at a bug in our app, so it must be seen. |

Visit events use these four as well, with their own content rules, and two more: `visit_not_assigned` and `already_recorded` (next section). Task answers use these four and `visit_not_assigned`.

### The order of the checks

1. Signed in, and running under READ COMMITTED.
2. The refusals that raise an error (below).
3. The author lock.
4. Already filed: `duplicate`.
5. Already held: `already_held`.
6. The author is not active: held.
7. The record breaks a rule: held as `invalid_record`.
8. The write fence: an active non-carer takes the agency lock, then the author is re-read and held until the end. No longer active, or a carer promoted in between: held. (The promoted carer skipped the agency lock, and asking for it after the row lock could deadlock.)
9. Filed in `sync_probe` (its own fence trigger checks again): `stored`.

The content of an inactive author's note is not checked when it is held. It is checked when someone accepts it.

### Errors

When the function raises an error, the record is **neither filed nor held**, so the phone must keep its copy, whatever the error is. All of these carry the general code `P0001`; only the message tells them apart.

| Message | Cause | Does sending it again help? |
|---|---|---|
| "Too many records are waiting for a decision; this one will be sent again later" | The author already has too many held records: 100 for a probe note, 500 for a visit event, a task answer or a visit note (see Limits) | Yes, later, once some are decided |
| "You must be signed in to send a record" | No signed-in user | Yes, after signing in |
| "You are not a member of an agency" | The login has no membership | No |
| "You can only send records as yourself, in your own agency" | **Tampering:** the record names another member or agency | No |
| "A record id is required" | No id | No |
| "This record is too large to send" | Over 4,096 bytes | No |
| "This record id is already in use" | Another member's held record in the same agency has this id | No |
| "This request must run under READ COMMITTED, not ..." | Never happens through the API | No |

Errors can also come from outside the function: no answer, a server error, an expired token (`401`) or a database deadlock (`40P01`). Sending again is right for all of those.

A value that is not a valid uuid or time is refused by the database before the function runs, so it cannot be held. The phone keeps that record too.

## The door for visit events: `public.submit_visit_event`

Built in migration 27. The same four results, the same errors with the same messages, the same size limit and the same author lock as the probe's door. The number of held records allowed is higher (see Limits). The signature, the content rules and the words the phone shows are in [visits.md](visits.md).

| Extra reason code | When |
|---|---|
| `visit_not_assigned` | The visit is not the author's, or was not found. One code for both, so the answer does not say whether the visit exists. |
| `already_recorded` | The visit already has a check-in (or check-out). |

What differs from the probe's door:

- **The fence comes before the content check.** For an active non-carer the agency lock is taken early, because the client and the visit are locked next and the agency lock must come before any row lock.
- **It locks the visit's client, then the visit,** so an event cannot slip past an erasure or a cancellation that runs at the same moment.
- **An event with no known visit is held without its location** (decided by the owner on 2026-12-18). It has no client to link to, so an erasure could never find the location, which may be an erased client's home. The payload then says `location_removed: true`; who, when and which visit stay. Since migration 32 a `kind` that is not `check_in` or `check_out` is left out too, and the payload says `text_removed: true`.
- **There is no direct way in and no fence trigger.** Nobody has the right to insert into `visit_events`, so the door itself is the fence.

## The door for task answers: `public.submit_task_result`

Built in migration 32. It works like the door for visit events: the same four results, errors, limits and locks, and no direct way in. It adds no new reason code: it uses the probe's four and `visit_not_assigned`. The signature, the content rules and the words for the phone are in [care-tasks.md](care-tasks.md).

What differs from the door for visit events:

- **There is no `already_recorded`.** A task can have several answers; which one counts is in [care-tasks.md](care-tasks.md).
- **An answer with no known visit keeps its ids, its time and our own codes.** An `outcome` or `reason` that is not one of our codes is left out, and the payload says `text_removed: true`. The server does this itself, whatever app sent it.

## The door for visit notes: `public.submit_visit_note`

Built in migration 36. It works like the door for task answers: the same four results, errors, limits and locks, no direct way in, and no new reason code. The signature, the byte rule and the words for the phone are in [visit-notes.md](visit-notes.md).

- **There is no `already_recorded`.** A visit can have several notes; a correction replaces its note.
- **A note with no known visit is held without its words** (owner, 2026-12-21): there is no client to link them to, so an erasure could never find them. The payload keeps the ids and the time and says `text_removed: true`. Such a note can only be dismissed.

## Locks

`submit_probe_note` takes up to three locks, always in this order:

1. **The author lock:** `pg_advisory_xact_lock(hashtextextended('held_records:' || <author membership id>, 0))`.
2. **The agency lock**, only for an active non-carer about to write to `sync_probe`.
3. **The author's membership row**, `FOR SHARE`.

`submit_visit_event` takes the same three, then the visit's client (`FOR KEY SHARE`) and the visit (`FOR SHARE`). `submit_task_result` takes exactly the same. One author lock covers all three doors.

Why the author lock exists: a phone that misses an answer sends the same note again, possibly while the first request is still running. If a deactivation landed between the two, one could file the note and the other could hold it. With the author lock, one author's uploads run one at a time, so a note is never both filed and held. It also makes the limits exact.

Since migration 21 the fence on `sync_probe` takes it too, when an author inserts their own note directly, so the old way in and the new one cannot run at the same moment either.

Why it may come before the agency lock: both places take it first, before the agency lock, so it cannot cause a deadlock. It can only delay that author's own uploads, never the agency. Deactivated members and carers never take the agency lock.

Accept and dismiss follow the usual fencing pattern (see [schema-map.md](schema-map.md), section 4), then lock the held row.

## Who can see held records

- **Directly from the table,** an active member sees only the records they sent themselves (since migration 41).
- **People strictly above the author,** coordinators included, use `list_held_records` and `read_held_record` (migration 40). These are exactly the people who can decide the record. Each view is logged: [manager-reads.md](manager-reads.md). Visibility follows the tree as it is now.
- Peers, people lower down, other branches, other agencies, deactivated members, platform staff and `anon` see nothing.
- Nobody signed in can read `client_id` (see the table above), and neither function returns it. A query with `select *` is therefore refused: name the columns.
- A deactivated author sees nothing from the server. Their phone keeps its own copy (Part B).
- The service role and the SQL editor can read everything.
- Nobody writes to the table through the API, the service role included.
- The table is **never** in the `powersync` publication: the payload can hold the full text of a care record.

## Who can decide

Any active person **strictly above** the author in the staff tree: coordinators, managers, admins and the owner. Never the author, a peer, someone lower, another branch, another agency or a deactivated member.

An unknown record, another agency's record and one outside your branch all get the same error, "You cannot decide this record", so nobody can tell whether it exists. A record is decided once; after that, "This record was already decided".

### `public.accept_held_record(p_held_id uuid)`

Files the record as a real one, **as the original author**, with the original id, content and phone time. The time the server first received it is kept too (`created_at` for a note, `received_at` for a visit event or a task answer). The held row stays and becomes `accepted`.

**A visit event** is filed in `visit_events` with `late_entry` true. The visit need not be the author's (they may have covered it), and it may be cancelled.

**When the visit is not the author's own,** the person accepting must also be the client's responsible person, or above them (decided by the owner on 2026-12-18). It is the same branch rule as for `cancel_visit`: an accepted event fills the visit's one place and stops it from being cancelled, so the author's side alone cannot decide that for another branch. Somebody above both always exists: at the latest, the owner. Dismissing needs only someone above the author.

It refuses, and changes nothing, when:

- "This visit belongs to another branch; someone above both must accept it".
- "This visit already has a record of this kind; dismiss this one".
- "This record cannot be accepted as it is; dismiss it": the visit does not exist in this agency, the content breaks a rule, or its id is already used.
- "This record's content was erased; it can only be dismissed".

**A task answer** is filed in `visit_task_results` with `late_entry` true. The visit may be cancelled and the task withdrawn. The rule for a visit that is not the author's own applies here too. It refuses, and changes nothing, when:

- "This visit belongs to another branch; someone above both must accept it".
- "Accept the result it corrects first": the answer it corrects is not filed yet. If that answer was dismissed or does not exist, dismiss this one.
- "This record cannot be accepted as it is; dismiss it": the visit does not exist in this agency, the task is not on it, it corrects something other than the author's own answer to the same task, the content breaks a rule, or its id is already used.
- "This record's content was erased; it can only be dismissed".

**A visit note** is filed in `visit_notes` with `late_entry` true. The visit may be cancelled. The rule for a visit that is not the author's own applies here too. It refuses, and changes nothing, when:

- "This visit belongs to another branch; someone above both must accept it".
- "Accept the note it corrects first": the note it corrects is not filed yet. If that note was dismissed or does not exist, dismiss this one.
- "This record cannot be accepted as it is; dismiss it": the visit does not exist in this agency, the words are missing (held without them) or break a rule, it corrects something other than the author's own note on the same visit, or its id is already used.
- "This record's content was erased; it can only be dismissed".

**A probe note** is filed in `sync_probe`. It refuses, and changes nothing, when:

- "Accept the note it corrects first": the corrected note is not filed yet. If that note does not exist at all, or was dismissed, dismiss this one.
- "This record cannot be accepted as it is; dismiss it": it breaks a rule, or its id is already used.
- "This record's content was erased; it can only be dismissed".

**The late-entry marker** of an accepted probe note is its held row and its audit event. `sync_probe` has no column for it, because PowerSync sees every column of a published table.

The fence on `sync_probe` normally refuses a row for anyone but the signed-in person. Migration 21 added one exception: that exact record (same id, agency and author) was accepted by that person in the same transaction. A direct insert through the API still cannot use it, because the insert policy demands the caller's own membership.

The fence also respects the shelf: an author cannot insert their own note directly while it is held or after it was dismissed ("This record is on the held shelf; it cannot be filed directly"). Otherwise a decision could be bypassed. An accepted note is already filed, so it gives the normal duplicate error (`23505`).

### `public.dismiss_held_record(p_held_id uuid, p_reason text, p_note text default null)`

Keeps the held row and its content, and records who, when and why. Nothing is filed.

It works the same for every kind of record, and for one that could never be accepted.

| Reason | Meaning |
|---|---|
| `entered_elsewhere` | The information was recorded another way |
| `not_care_record` | A test, or written by mistake |
| `cannot_use_as_sent` | The content cannot be used |
| `other` | Anything else; a note helps |

The note is optional for every reason, and a blank one is saved as none. An erased record is dismissed without a note ("This record's content was erased; dismiss it without a note"). So is any record that is not linked to a client: every probe note, and a record whose visit was unknown ("This record is not linked to a client; dismiss it without a note", migration 36). A later erasure could never find those words.

### Deciding from the SQL editor (until there are screens)

Both functions need a signed-in person; there is no operator path. Run them as the person who is deciding, **with their agreement**, because the audit log names them.

**The waiting records, oldest first** (at most 200). `commit` keeps the log row of the view:

```sql
begin;
select set_config('request.jwt.claims',
  json_build_object('sub', '<their user id>', 'role', 'authenticated')::text, true);
set local role authenticated;
select r ->> 'held_id' as held_id, r ->> 'author_name' as author,
       r ->> 'target_table' as kind, r ->> 'reason_code' as reason, r ->> 'received_at' as received_at
  from jsonb_array_elements(public.list_held_records() -> 'records') r;
commit;
```

**One record with its content:** the same block with this in place of the last `select`:

```sql
select jsonb_pretty(public.read_held_record('<held id>'));
```

*On hosted, until migrations 39 to 41 are pushed,* these functions do not exist. Use this in place of the last `select`; after the push it shows only the person's own records:

```sql
select id, membership_id, reason_code, received_at, payload
  from public.held_records where status = 'held' order by received_at;
```

**To decide,** use the same block with one of these in place of the last `select`:

```sql
select public.accept_held_record('<held id>');
select public.dismiss_held_record('<held id>', 'entered_elsewhere');
```

## Limits

- **4,096 bytes** per record. A normal probe note needs well under 1,200.
- **500 held records per author** for visit events, task answers and visit notes (raised from 100 in migration 32, decided by the owner on 2026-12-21: one day of visits can be 80 records). **100 for probe notes.** Accepted and dismissed ones do not count.
- **All kinds are counted together.** So an author with 100 or more held records cannot have another probe note held: that note waits on the phone, with whatever is queued behind it. An active author at the limit can still file valid notes.

## Audit events

`held_record.created` (actor: the author, even when deactivated), `held_record.accepted` and `held_record.dismissed` (actor: the person who decided). Ids and codes only, never text from a note. Details in [audit-events.md](audit-events.md).

A filed note writes no event, and neither does a refused call.

## Erasure

`private.erase_client` empties `payload`, `client_id` and `dismiss_note` on every held row of that client. The row stays with its ids, codes and decision, and its audit events stay.

An erased record can still be dismissed, but not with a note ("This record's content was erased; dismiss it without a note"): it no longer points at the client, so a later erasure would not find those words. The whole procedure is in [clients.md](clients.md).

## Known gaps

- **The owner's own held records.** Nobody is above the owner, so nobody can decide them. They stay held, visible to the owner.
- **A contained agency.** Its records stay held until an operator reactivates someone above the author. There is no operator tool for deciding.
- **Races are untested.** They need two database connections at once. The planned two-connection script must cover `access_changed` (a carer promoted at that moment included), the author lock, and a visit event accepted or sent while another takes its place, while its visit is cancelled, or while its client is erased. The same goes for a task answer; the full list is in [care-tasks.md](care-tasks.md).
- **Deciding one by one.** A deactivated carer's day can be 80 held records, and there is no "accept all". Phase 2.
- **A correction whose original was dismissed** can only be dismissed too.
- **Two members sending the same record id at the same moment** is also for that script. `submit_visit_event`, `submit_task_result` and `submit_visit_note` then answer "This record id is already in use"; `submit_probe_note` gives the raw database error (`23505`) instead. The phone keeps its copy either way. The probe's door stays as it is, because it is dropped soon.
- **The old way in to `sync_probe` is still open.** Signed-in users can still insert there directly, and a note refused there is not put on the shelf. It cannot bypass a note that is already there. The app has used the door since Task 13b, and the table is dropped soon, so that right stays until then. `visit_events` never had such a way in.
- **A held record with no known client** (an unknown visit) is never touched by an erasure. That is why its location, and any text that is not one of our codes, is left out. A **dismiss note** written on such a record would also never be found, so since migration 36 `dismiss_held_record` refuses one there (the dismissal itself still works).

## Adding a real table

1. Add its name to `held_records_target_table_check`, in a new migration.
2. Give it its own upload function with the same four results and the same order of checks. Keep the author lock first.
3. Fill `client_id` on the held row, so erasure finds it. Decide what personal data to leave out when the client is not known.
4. Check that 4,096 bytes and 500 records are enough. The new door counts every kind of held record of the author.
5. Give `accept_held_record` its own branch. Until then it refuses the new kind ("This kind of record cannot be accepted yet").
6. Best: give nobody the right to insert directly, so the door is the fence and no fence trigger is needed (as `visit_events`). If direct inserts must be allowed, the table needs its own writer fence with the same exception for accepted records and the same respect for the shelf. Either way, add a proper `late_entry` column.
7. Add its reasons for `invalid_record` to this file, the tests, and the guard edits in [ci.md](ci.md). `visit_event_upload_test.sql` and `task_result_upload_test.sql` are the examples to follow.

## When `sync_probe` is dropped

The full checklist is in [sync-probe.md](sync-probe.md). For held records, that task must:

- **Decide what happens to the held rows** with `target_table = 'sync_probe'`. They cannot be deleted, so the value must stay allowed in the check for as long as they exist.
- Drop or replace `submit_probe_note`, and the probe part of `accept_held_record`. Both fail once the table is gone. The `visit_events`, `visit_task_results` and `visit_notes` parts of accept stay.
- Rewrite `held_records_test.sql`, `held_record_decisions_test.sql` and `held_records_isolation_test.sql` for visit events where `visit_event_upload_test.sql` does not already cover it, and the held row in `carer_attack_test.sql`.

## Tests

- `held_records_test.sql` (94): protection, row checks, the upload door, the limits, and who sees what (directly and through the functions).
- `held_record_reads_test.sql` (55): `list_held_records` and `read_held_record`, see [manager-reads.md](manager-reads.md).
- `held_record_decisions_test.sql` (75): accept, dismiss (D12: no note for a probe note, which has no client), decided once, who can decide, the fence (its exception, and the shelf), and erasure.
- `held_records_isolation_test.sql` (3): the three functions refuse to run outside READ COMMITTED.
- `visit_event_upload_test.sql` (108) and `visit_events_isolation_test.sql` (1): the same for visit events.
- `visit_event_rules_test.sql` (30): held visit events and erasure, among others.
- `task_result_upload_test.sql` (69): the same for task answers, with corrections and the limit of 500. `task_result_rules_test.sql` (29): held answers and erasure, among others.
- `visit_note_upload_test.sql` (71), `visit_notes_isolation_test.sql` (2) and `visit_note_rules_test.sql` (19): the same for visit notes, and the dismiss-note rule for events and answers.
- `carer_attack_test.sql` (F01, F24 to F29) and `sync_guard_test.sql` (S07) guard the table and its functions.
