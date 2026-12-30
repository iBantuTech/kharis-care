# Visit notes, and the extra facts of a check-in or check-out

Task 18b (Phase 1), migrations 35 to 38. Fake data only until the pilot.

Related: [visits.md](visits.md) (visits and their events), [care-tasks.md](care-tasks.md) (tasks and answers), [held-records.md](held-records.md) (the held shelf), [clients.md](clients.md) (erasure), [audit-events.md](audit-events.md).

## The idea

- **A visit note** is what a carer writes in words about a visit. It is made on the phone and never changed. To put something right, the carer writes a new note that **corrects** the old one. Nothing is deleted, except when a client is erased.
- **Never block care.** A note needs no check-in. A note on a cancelled visit is stored. A note the server cannot file goes on the held shelf; it is never dropped.
- **Notes are internal** in Phase 1. Sharing with family is Phase 4.
- **The extras** are three facts the phone can send with a check-in or check-out: which phone (an install id), why there is no location, and whether the phone said the location was faked. They are for managers. The server stores them and never decides anything from them.

## The tables

### `public.visit_notes`: what the carer wrote (migration 35)

| Column | Type | Why |
|---|---|---|
| `id` | uuid, primary key | Made on the phone, so a repeated upload never makes a second row |
| `agency_id` | uuid | The tenant wall |
| `visit_id` | uuid | Which visit. Foreign key `(agency_id, visit_id)` to visits |
| `membership_id` | uuid | The author. Foreign key `(agency_id, membership_id)` to memberships |
| `body` | text | The words: at least one non-space character, at most 1,500 characters and 3,000 bytes as sent (see below) |
| `corrects` | uuid, may be empty | The earlier note this one replaces: the same author's note on the same visit (foreign key on agency, visit, author and id). Never itself |
| `occurred_at` | timestamptz | When it was written, by the phone's clock. A real moment, not "infinity" |
| `received_at` | timestamptz | When the server first received it (for a late entry: when it was held) |
| `late_entry` | boolean | True only when someone above the author filed it from the held shelf |

### `public.visit_event_extras`: the extra facts of an event (migration 35)

| Column | Type | Why |
|---|---|---|
| `event_id` | uuid, primary key | Which event; one row at most. Foreign key `(agency_id, event_id)` to visit_events (a new unique key on visit_events makes this possible; no new column there) |
| `agency_id` | uuid | The tenant wall |
| `device_id` | uuid, may be empty | An **install id** the phone makes once. It is **not** a hardware id or an advertising id. A reinstall makes a new one |
| `location_reason` | text, may be empty | Why there is no location: `permission_denied`, `location_off`, `timed_out`, `no_provider` or `other`. Empty when there is a location, or when the phone did not say (older builds) |
| `is_mock` | boolean, may be empty | The phone said the location came from a mock provider. Empty: unknown |

A row exists only when the phone sent at least one of the three.

**Why a separate table, and not three columns on `visit_events`:** `visit_events` is published whole to PowerSync, so a new column there would reach PowerSync at once (its first copy of a table reads every column). The extras are for managers only, so they live in their own table, which is **never published** (owner, 2026-12-21).

### Protection, on every path

- Both tables refuse every update, delete and truncate, the service role and the SQL editor included. The only exception: `private.erase_client` may delete one client's rows while it runs.
- A reason for "no location" can never sit beside an event that has a location (a trigger checks it on every insert; the door already drops such a reason).
- Row-level security is on. anon has nothing. Signed-in users may only read, named columns only. The service role may read and nothing else.

## The current notes

A visit can have several notes. To show them: **leave out every note that another note corrects; show the rest, newest first** (by `occurred_at`, then `received_at`, then `id`). A correction can itself be corrected. The phone's clock may have been set back, so a correction can look older than the note it corrects: it still replaces it.

## The byte rule

- **Characters** are counted as Postgres counts them (Unicode characters): at most **1,500**, about 250 words.
- **Bytes** are counted as the words are sent: in UTF-8, written as JSON, without the two quote marks around them. English is one byte a letter, `€` three, an emoji four; a line break, quote mark or backslash two (JSON writes `\n`, `\"`, `\\`); an invisible control character six (`\u0001`). At most **3,000** bytes. Counting this way (a review fix) is what makes the next line true; counting the stored bytes alone let a note full of line breaks and emoji, or of pasted control characters, pass the limits and still be too large to send.
- The whole upload must fit in **4,096 bytes** (the doors' cap). Ids and times take about 400, so a body within both limits always fits.
- **Over 1,500 characters or 3,000 bytes as sent, but within 4,096:** held as `invalid_record` (the words are kept when the visit is known).
- **Over 4,096 bytes:** refused with "This record is too large to send"; nothing reaches the server and the phone keeps it.
- **The phone counts both and stops the typing at whichever comes first,** so neither case should happen.

## Who reads what, through the API

| Who | `visit_notes` | `visit_event_extras` |
|---|---|---|
| Any active member, directly from the table | only the notes they wrote | only the extras of events they wrote |
| Coordinator, registered manager, admin, owner, through `read_visit` | every note of their agency | every row of their agency |
| A deactivated member, another agency, platform staff, anon | nothing | nothing |

Before migration 41 the second group read the tables directly. Now each of their views is logged: [manager-reads.md](manager-reads.md).

Nobody writes through the API. The doors are the only way in.

## The upload door: `public.submit_visit_note`

```
submit_visit_note(p_id uuid, p_agency_id uuid, p_membership_id uuid, p_visit_id uuid,
                  p_body text, p_corrects uuid, p_occurred_at timestamptz)
returns jsonb {"outcome": ..., "reason_code": ...}
```

Built like `submit_task_result`: the same locks in the same order, the write fence, READ COMMITTED, the 4,096-byte cap, and the shared limit of **500 held records per author** (events, answers and notes together).

**Outcomes:** `stored`, `duplicate` (already stored for this author, even if the words differ), `held` (with a reason), `already_held` (held before, with its reason, whatever the decision).

**Held reason codes and the words for the phone:**

| Code | When | Words |
|---|---|---|
| `visit_not_assigned` | the visit is not the author's, or the server does not know it | "This visit is not on your list. Your manager will decide." |
| `invalid_record` | blank or missing words, too long, no visit, a missing or endless time, a `corrects` that points at nothing (yet), at someone else's note, at another visit's note or at itself, or an id that is already someone else's note | "Something in this record was not right. Your manager will decide." |
| `author_not_active` | the author was deactivated | "Your account was not active when this arrived. Your manager will decide." |
| `access_changed` | the author's access changed while it was being sent | "Your access changed while this was being sent. Your manager will decide." |
| `agency_contained` | the agency is contained | "Your agency's access is paused. This is kept safely." |

**Errors** (nothing is stored or held; the phone keeps its copy):

| Message | What the phone does |
|---|---|
| "Too many records are waiting for a decision; this one will be sent again later" | retry later |
| "You must be signed in to send a record" | retry later |
| "You are not a member of an agency" | never retry |
| "You can only send records as yourself, in your own agency" | never retry |
| "A record id is required" | never retry |
| "This record is too large to send" | never retry |
| "This record id is already in use" | never retry |

### A note on a visit the server does not know

A held note keeps the client of its visit (`held_records.client_id`), so an erasure of that client finds and empties it. When the visit is **not known in the author's agency**, there is no client to link the words to, so an erasure could never find them. Such a note is held **without its words**: the content keeps the ids and the time and says `"text_removed": true` (owner, 2026-12-21). A visit is only unknown after an erasure (then the words must go anyway) or a bug.

**Can a carer's words be lost?** Not on the server while the visit is known: the words are kept, linked to the client. For an unknown visit the server keeps no words, but the phone keeps its own Rejected copy (see [held-notes.md](../../mobile/docs/held-notes.md)) until the carer taps Sign out, the app data is cleared, or the phone is lost. Only then are those words gone. After an erasure that is the right result.

## The event door: three new values

```
submit_visit_event(p_id, p_agency_id, p_membership_id, p_visit_id, p_kind, p_occurred_at,
                   p_latitude, p_longitude, p_accuracy_m, p_location_unavailable,
                   p_device_id uuid default null,
                   p_location_reason text default null,
                   p_is_mock boolean default null)
```

- **Older builds are unaffected.** The Task 17 build and the Huawei build send 10 values; those calls work exactly as before, store no extras row, and a held event looks exactly as before. The old 10-value version was replaced, not kept beside the new one, because two versions would make those calls ambiguous.
- **The extras are cleaned, never a reason to hold** (owner, 2026-12-21): an unknown `p_location_reason` is stored as `other`; a reason sent together with a location is dropped. The event itself is always handled as before.
- **On the held shelf** the content carries the cleaned extras (only those that were sent). Accept files them with the event. With no known visit they stay (an id, a code and a yes/no), while the location is still removed.
- **What they are for (Phase 2, no flags now):** a manager can see "check-in and check-out from different phones" (two device ids) and "no location because permission was refused".

## The held shelf

- `held_records.target_table` also allows `'visit_notes'`. The reason codes did not change.
- **Accept** (someone strictly above the author): the visit must exist (it may be cancelled) and the words must pass the rules. A note held without its words cannot be accepted, only dismissed. For a visit of another branch, the client's responsible person or someone above them must agree ("This visit belongs to another branch; someone above both must accept it"). A correction needs its note first ("Accept the note it corrects first"). It is filed as the original author, with the original id and phone time, `received_at` = when it was held, and `late_entry` = true.
- **Dismiss:** someone strictly above the author. The row and its content stay.
- **No note of why for a record linked to no client** (all four kinds: probe notes, events, answers and visit notes): "This record is not linked to a client; dismiss it without a note". An erasure could never find those words. The dismissal itself, with its reason code, still works.

## Cancelling and erasing

- **A note does NOT stop a visit being cancelled** (owner, 2026-12-21). A note does not prove care happened ("family rang, not needed"); a check-in or an answer does. The notes stay and show against the cancelled visit.
- **`private.erase_client`** deletes the client's notes (before their visits) and the extras of their events (before the events), and empties their held notes like every held record. A note held without a client has no words to empty. The procedure is in [clients.md](clients.md).

## Audit events

Storing a note writes **no** audit event (the note is itself a permanent record with an author and times). Holding and deciding write the shelf's events (`held_record.created`, `.accepted`, `.dismissed`), with ids and codes only. **No words of a note ever go in the audit log.** Storing extras writes nothing either.

## What a phone receives

Stream `my_visit_notes` in `backend/powersync/sync-rules.yaml`: the notes the user **wrote**, while their membership is active, whoever the visit belongs to.

| Column | On the phone |
|---|---|
| `id`, `agency_id`, `visit_id`, `membership_id`, `corrects` | text (uuids) |
| `body` | text |
| `occurred_at`, `received_at` | text (times) |
| `late_entry` | 0 or 1 |

- PowerSync leaves out empty fields, so a note that corrects nothing shows no `corrects`.
- It filters by membership only, so it adds nothing to PowerSync's 1,000-lookup limit.
- `visit_event_extras` is never sent. `my_visit_events` keeps exactly its 12 columns.
- A note on a colleague's visit (accepted from the shelf) arrives without that visit.

### For the screens (Task 18c)

- Send notes in the order they were written: a correction that arrives before its note is held as `invalid_record`.
- Show the current notes (rule above), including notes still waiting to upload. A correction replaces its note on screen.
- Count characters and bytes while typing; stop at 1,500 characters or 3,000 bytes. Count the bytes exactly as the server does: the UTF-8 length of `JSON.stringify(body)` minus 2. JavaScript and Postgres escape the same characters, so the counts match, and any note within both limits reaches the server (filed or held), never refused as too large.
- Add the three new values to every event the phone sends: the install id (made once, kept on the phone), the reason when there is no location, and the mock flag. A negative accuracy is still sent as "location unavailable".
- Map the reason codes above in `mobile/src/lib/powersync/upload-result.ts`; the error messages are the same as the other doors'.

## Hosted setup (the owner does this, after the pull request is merged)

**Not before the Task 14 server checks are done** (Tuesday 22 December 2026). Until then nothing touches hosted, and Carer A must not be used.

In this order. Deploying the streams first fails, because PowerSync cannot find the table.

1. **Push,** from an up-to-date `main`, one command at a time: `npx supabase migration list --remote`, then `npx supabase db push --dry-run --remote`, then `npx supabase db push --remote`. The dry run must list exactly the migrations not yet on hosted. If Task 18's push has not happened yet, that is **30 to 38**: then also do the grant in [care-tasks.md](care-tasks.md) (Hosted setup, step 2) in step 2 below, because the rules file holds both tasks' streams.
2. **PowerSync's database login,** in the SQL editor:

   ```sql
   grant select on public.visit_notes to powersync_role;
   ```

   Then check it. `visit_event_extras`, `clients` and `held_records` must stay closed:

   ```sql
   select t as table_name,
          has_table_privilege('powersync_role', 'public.' || t,
            'select,insert,update,delete,truncate,references,trigger')
          or has_any_column_privilege('powersync_role', 'public.' || t,
            'select,insert,update,references') as any_right,
          has_table_privilege('powersync_role', 'public.' || t, 'select') as may_read
     from unnest(array['clients', 'held_records', 'visit_event_extras', 'visit_notes']) t;
   ```

   Expected: `false`, `false` for the first three; `true`, `true` for `visit_notes`.
3. **Streams.** Paste `backend/powersync/sync-rules.yaml` into the PowerSync dashboard, validate, then deploy.
4. **Check that the phone still syncs:** send one probe note and wait for "Saved".

## Stream proof checklist

pgTAP cannot test what PowerSync sends. **Fake data only.** How to read the Sync Test, and how to act as a signed-in person in the SQL editor, is in [visits.md](visits.md) (Stream proof checklist): the SQL box runs only the first statement, and rows are read from the tables or from `ps_untyped`, not counted in `ps_oplog`.

### Two extra blocks for the SQL editor

**List the notes that are really there.** These are the expected answers; do not trust old notes:

```sql
select m.full_name as author, n.visit_id, n.id as note_id, n.corrects, n.late_entry, n.body
  from public.visit_notes n
  join public.memberships m on m.agency_id = n.agency_id and m.id = n.membership_id
 order by m.full_name, n.occurred_at;
```

**Send a note as a carer** (change the email, the visit id and the words; fake words only):

```sql
begin;
select set_config('request.jwt.claims',
  json_build_object('sub', (select id from auth.users where email = 'carer.a@test.local'),
                    'role', 'authenticated')::text, true);
set local role authenticated;
select public.submit_visit_note(gen_random_uuid(), m.agency_id, m.id,
         '<visit id>', 'Fake note for the proof', null, now())
  from public.memberships m where m.user_id = (select auth.uid());
commit;
```

### Before the check

1. As Owner A, make sure Carer A and Carer 2 A are active and each has a coming visit (see [care-tasks.md](care-tasks.md), Before the check).
2. In Agency B, as its owner: one fake client and one coming visit for Carer B, if none is left.
3. Run the list above.

### The check

Switch **Development tokens ON** (Development instance only), then connect in **Sync Test** as each user.

| User | `visit_notes` | Never present |
|---|---|---|
| Carer A | none yet | a `visit_event_extras`, `clients` or `held_records` table; anything of Carer 2 A or Agency B |
| Carer 2 A | none yet | anything of Carer A or Agency B |
| Carer B | none yet | anything of Agency A |

And for each user: `visit_events` rows have exactly their 12 columns, and no `device_id`, `location_reason` or `is_mock`.

### Live changes (stay connected; do not reconnect)

Connected as **Carer A** for steps 1 to 6:

1. **Their own note arrives.** Send a note as Carer A on their own visit: it appears with its 9 columns, `late_entry` 0, no `corrects`.
2. **A correction arrives.** Send a second note as Carer A with `corrects` = the first note's id: it appears; the first stays.
3. **A colleague's note never arrives.** Send one as Carer 2 A on their own visit: nothing changes on Carer A's copy, also after a minute.
4. **A held note does not arrive.** Send one as Carer A on Carer 2 A's visit: the answer says `held`, `visit_not_assigned`, and nothing arrives.
5. **An event with extras changes nothing in the stream.** Send a check-in as Carer A on another own visit with the 13 values (for example `p_device_id => gen_random_uuid()`): the event arrives with its 12 columns only.
6. **A visit with only a note can still be cancelled.** As Owner A, cancel a coming visit of Carer A that has only a note: it works; the visit shows `cancelled_at` and its note stays.
7. **Deactivation empties the copy.** Connect as Carer 2 A: their own note from step 3 is there, Carer A's are not. Stay connected and deactivate them as Owner A: everything is gone (0 buckets). Reactivate them afterwards.
8. **Switch Development tokens OFF** and check that the page shows them off.

### What to do if it fails

Only if the Sync Test shows a leak: **stop**, and take the table out of the feed at once.

```sql
alter publication powersync drop table public.visit_notes;
revoke select on public.visit_notes from powersync_role;
```

Then deploy the previous `sync-rules.yaml` (without `my_visit_notes`), and follow the rest of "What to do if it fails" in [visits.md](visits.md). The permanent migration then updates S04, S14 and B01.

### Answers recorded

**Run 1: 22 December 2026 (UTC), hosted `kharis-care-dev` (migrations 1 to 38), streams version 7. Result: PASS.** Run together with the proof in [care-tasks.md](care-tasks.md), which records the hosted setup, the data added and the first check of tasks.

- First check: no notes yet for Carer A, Carer 2 A or Carer B; no `visit_event_extras`, `clients` or `held_records` table. The phone copy of `visit_events` had exactly its 12 columns (seen with `pragma_table_info`), with no `device_id`, `location_reason` or `is_mock`.
- Live, without reconnecting, as Carer A: their own note on their visit Y arrived with 9 columns, `late_entry` 0 and no `corrects` (1); a correction sent straight after it arrived with `corrects` = the first note's id, and the first note stayed (2); Carer 2 A's note on their own visit never arrived, the ops count unchanged (3); Carer A's note on Carer 2 A's visit was held as `visit_not_assigned` and did not arrive (4); a check-in sent with all 13 values (an install id and `is_mock` true) arrived with its 12 columns only, and on the server `visit_event_extras` held the install id, no reason (the event had a location) and `is_mock` true (5); visit Y, with only the two notes, could be cancelled: it arrived with `cancelled_at` and its notes stayed (6).
- Carer 2 A: their own note only (not Carer A's notes, nor Carer A's held note on the same visit); deactivated while connected, the copy went to 0 buckets (7). Carer 2 A was reactivated afterwards.
- Development tokens ON for the run and OFF afterwards (8).
- Left on hosted (fake): 3 notes (one a correction), 1 held note, 1 check-in with its extras row.

## Known gaps

- **A note does not block cancelling, while a mistaken check-in or answer does,** even when corrected. Both go to the Phase 2 corrections work.
- **A carer cannot withdraw a note,** only correct it with new words. A note written on the wrong visit stays there. Phase 2 corrections.
- **PowerSync (a processor) holds every agency's note text.** On the data-protection adviser list, with the task labels and the check-in locations.
- **The phone's install id** links a carer's events to one phone. On the adviser list with every use of location.
- **Races are not tested.** The two-connection script must add: a note against `erase_client` and `accept_held_record`; a carer deactivated or promoted while sending; two members sending the same note id at once.

## Tests

- `visit_notes_test.sql` (82): both tables' protection, links and checks (the character and byte limits, control characters counted as sent), the guards, who sees what (directly and through `read_visit`), no direct writes.
- `visit_note_upload_test.sql` (71): the note door, corrections and the current notes, every reason code and error, words kept or removed, the limit of 500, accept, dismiss, who may decide.
- `visit_event_extras_test.sql` (30): one event door with 13 values, older 10-value calls unchanged, the clean-up, held and accepted extras, who reads them, never published.
- `visit_note_rules_test.sql` (19): a note does not block cancelling, erasure removes notes and extras and leaves no words, and the dismiss-note rule for events and answers.
- `visit_notes_isolation_test.sql` (2): both doors refuse to run outside READ COMMITTED.
- Changed: `held_record_decisions_test.sql` (D01 and D02 dismiss a probe note without a note; new D12 proves the refusal), `visit_event_upload_test.sql` (P01 names the new signature), `visit_events_test.sql` (G03 truncates with cascade, since the extras point at events).
- Guards: `carer_attack_test.sql` (rows for both tables, F01 25 functions at Task 18b, new F29: no sending a note as a colleague), `sync_guard_test.sql` (S04, S07 now names `visit_event_extras`, new S14: the 9 published columns of `visit_notes`; S10 unchanged), `sync_probe_test.sql` B01.
