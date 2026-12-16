# Held records: nothing a phone sends is ever dropped

Status: golden rule decided by the owner on 2026-12-14; design approved by the owner on 2026-12-14 (Task 13, Part A). This is the source of truth for held records. Do not change a rule here without the owner's agreement.

Built in migration 20 (`20261214215711_held_records.sql`: the table and the upload door) and migration 21 (`20261215051302_held_record_decisions.sql`: accept, dismiss and erasure). It works today for the throwaway `sync_probe` notes only. The real care tables reuse the design.

## Purpose

In sync test T4b, a carer was deactivated while offline. The server rightly refused their two unsent notes, and the app then threw the notes away. They ended up nowhere.

**The golden rule: a record a phone sends is never dropped.** The server either files it normally, or **holds** it, with a reason, for someone above the author to decide. Care is never blocked: a refused record is held, not lost.

Three places take part:

- **The upload door** (`submit_probe_note`): the phone sends every note here.
- **The shelf** (`held_records`): where a note waits when it cannot be filed.
- **The decision** (`accept_held_record`, `dismiss_held_record`): a person above the author files it or puts it aside, once.

## The table `public.held_records`

| Column | Why it exists |
|---|---|
| `id` | The held record's own id. People decide by it. |
| `agency_id` | The tenant wall. |
| `membership_id` | The author: the member whose phone sent the record. |
| `target_table` | Which kind of record it is. Only `sync_probe` today. |
| `record_id` | The record's own id, made on the phone. |
| `payload` | The record exactly as the phone sent it (a JSON object, at most 4,096 bytes). Emptied only by erasure. |
| `client_id` | The client the record is about. Always empty for the probe. |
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

## The upload door: `public.submit_probe_note`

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
| "Too many records are waiting for a decision; this one will be sent again later" | The author already has 100 held records | Yes, later, once some are decided |
| "You must be signed in to send a record" | No signed-in user | Yes, after signing in |
| "You are not a member of an agency" | The login has no membership | No |
| "You can only send records as yourself, in your own agency" | **Tampering:** the record names another member or agency | No |
| "A record id is required" | No id | No |
| "This record is too large to send" | Over 4,096 bytes | No |
| "This record id is already in use" | Another member's held record in the same agency has this id | No |
| "This request must run under READ COMMITTED, not ..." | Never happens through the API | No |

Errors can also come from outside the function: no answer, a server error, an expired token (`401`) or a database deadlock (`40P01`). Sending again is right for all of those.

A value that is not a valid uuid or time is refused by the database before the function runs, so it cannot be held. The phone keeps that record too.

## Locks

`submit_probe_note` takes up to three locks, always in this order:

1. **The author lock:** `pg_advisory_xact_lock(hashtextextended('held_records:' || <author membership id>, 0))`.
2. **The agency lock**, only for an active non-carer about to write to `sync_probe`.
3. **The author's membership row**, `FOR SHARE`.

Why the author lock exists: a phone that misses an answer sends the same note again, possibly while the first request is still running. If a deactivation landed between the two, one could file the note and the other could hold it. With the author lock, one author's uploads run one at a time, so a note is never both filed and held. It also makes the limit of 100 exact.

Since migration 21 the fence on `sync_probe` takes it too, when an author inserts their own note directly, so the old way in and the new one cannot run at the same moment either.

Why it may come before the agency lock: both places take it first, before the agency lock, so it cannot cause a deadlock. It can only delay that author's own uploads, never the agency. Deactivated members and carers never take the agency lock.

Accept and dismiss follow the usual fencing pattern (see [schema-map.md](schema-map.md), section 4), then lock the held row.

## Who can see held records

- An active member sees their own held records and those of **everyone beneath them** in the staff tree (`private.my_team_ids()`). Visibility follows the tree as it is now.
- Peers, people lower down, other branches, other agencies, deactivated members, platform staff and `anon` see nothing.
- A deactivated author sees nothing from the server. Their phone keeps its own copy (Part B).
- The service role and the SQL editor can read everything.
- Nobody writes to the table through the API, the service role included.
- The table is **never** in the `powersync` publication: the payload can hold the full text of a care record.

## Who can decide

Any active person **strictly above** the author in the staff tree: coordinators, managers, admins and the owner. Never the author, a peer, someone lower, another branch, another agency or a deactivated member.

An unknown record, another agency's record and one outside your branch all get the same error, "You cannot decide this record", so nobody can tell whether it exists. A record is decided once; after that, "This record was already decided".

### `public.accept_held_record(p_held_id uuid)`

Files the record as a real one, **as the original author**, with the original id, text, correction link and phone time. Its `created_at` is the time the server first received it. The held row stays and becomes `accepted`.

It refuses, and changes nothing, when:

- "Accept the note it corrects first": the corrected note is not filed yet. If that note does not exist at all, or was dismissed, dismiss this one.
- "This record cannot be accepted as it is; dismiss it": it breaks a rule, or its id is already used.
- "This record's content was erased; it can only be dismissed".

**The late-entry marker** of an accepted probe note is its held row and its audit event. `sync_probe` has no column for it, because PowerSync sees every column of a published table.

The fence on `sync_probe` normally refuses a row for anyone but the signed-in person. Migration 21 added one exception: that exact record (same id, agency and author) was accepted by that person in the same transaction. A direct insert through the API still cannot use it, because the insert policy demands the caller's own membership.

The fence also respects the shelf: an author cannot insert their own note directly while it is held or after it was dismissed ("This record is on the held shelf; it cannot be filed directly"). Otherwise a decision could be bypassed. An accepted note is already filed, so it gives the normal duplicate error (`23505`).

### `public.dismiss_held_record(p_held_id uuid, p_reason text, p_note text default null)`

Keeps the held row and its content, and records who, when and why. Nothing is filed.

| Reason | Meaning |
|---|---|
| `entered_elsewhere` | The information was recorded another way |
| `not_care_record` | A test, or written by mistake |
| `cannot_use_as_sent` | The content cannot be used |
| `other` | Anything else; a note helps |

The note is optional for every reason, and a blank one is saved as none. An erased record is dismissed without a note.

### Deciding from the SQL editor (until there are screens)

Both functions need a signed-in person; there is no operator path. Run them as the person who is deciding, **with their agreement**, because the audit log names them:

```sql
begin;
select set_config('request.jwt.claims',
  json_build_object('sub', '<their user id>', 'role', 'authenticated')::text, true);
set local role authenticated;
select id, membership_id, reason_code, received_at, payload
  from public.held_records where status = 'held' order by received_at;
commit;
```

To decide, use the same block with one of these in place of the `select id, ...`:

```sql
select public.accept_held_record('<held id>');
select public.dismiss_held_record('<held id>', 'entered_elsewhere');
```

## Limits

- **4,096 bytes** per record. A normal probe note needs well under 1,200.
- **100 held records per author.** Accepted and dismissed ones do not count. An active author at the limit can still file valid notes.

## Audit events

`held_record.created` (actor: the author, even when deactivated), `held_record.accepted` and `held_record.dismissed` (actor: the person who decided). Ids and codes only, never text from a note. Details in [audit-events.md](audit-events.md).

A filed note writes no event, and neither does a refused call.

## Erasure

`private.erase_client` empties `payload`, `client_id` and `dismiss_note` on every held row of that client. The row stays with its ids, codes and decision, and its audit events stay.

An erased record can still be dismissed, but not with a note ("This record's content was erased; dismiss it without a note"): it no longer points at the client, so a later erasure would not find those words. The whole procedure is in [clients.md](clients.md).

## Known gaps

- **The owner's own held records.** Nobody is above the owner, so nobody can decide them. They stay held, visible to the owner.
- **A contained agency.** Its records stay held until an operator reactivates someone above the author. There is no operator tool for deciding.
- **The race behind `access_changed` is untested**, the carer promoted at that moment included. It needs two database connections at once. The planned two-connection script must cover it.
- **The old way in is still open.** Signed-in users can still insert into `sync_probe` directly, and a note refused there is not put on the shelf. It cannot bypass a note that is already there. The phone changes over in Part B. Whether to revoke that right is a later decision.

## Adding a real table

1. Add its name to `held_records_target_table_check`, in a new migration.
2. Give it its own upload function with the same four results and the same order of checks. Keep the author lock first.
3. Fill `client_id` on the held row, so erasure finds it.
4. Check that 4,096 bytes and 100 records are enough.
5. Extend `accept_held_record`. Until then it refuses the new kind ("This kind of record cannot be accepted yet").
6. Give the table its own writer fence with the same exception for accepted records and the same respect for the shelf (if direct inserts are allowed at all), and a proper late-entry column.
7. Add its reasons for `invalid_record` to this file, the tests, and the guard edits in [ci.md](ci.md).

## When `sync_probe` is dropped

The full checklist is in [sync-probe.md](sync-probe.md). For held records, that task must:

- **Decide what happens to the held rows** with `target_table = 'sync_probe'`. They cannot be deleted, so the value must stay allowed in the check for as long as they exist.
- Drop or replace `submit_probe_note`, and the probe part of `accept_held_record`. Both fail once the table is gone.
- Rewrite `held_records_test.sql`, `held_record_decisions_test.sql` and `held_records_isolation_test.sql` for the first real table, and the held row in `carer_attack_test.sql`.

## Tests

- `held_records_test.sql` (87): protection, row checks, the upload door, the limits, and who sees what.
- `held_record_decisions_test.sql` (74): accept, dismiss, decided once, who can decide, the fence (its exception, and the shelf), and erasure.
- `held_records_isolation_test.sql` (3): the three functions refuse to run outside READ COMMITTED.
- `carer_attack_test.sql` (F01, F24 to F26) and `sync_guard_test.sql` (S07) guard the table and its functions.
