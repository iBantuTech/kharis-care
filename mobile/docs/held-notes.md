# Held notes: what the phone does when a note is not filed

Status: built in Task 13b and proven on a real phone (Samsung S9, Android 10) against hosted `kharis-care-dev` on 2026-12-16. The server side is in [backend/docs/held-records.md](../../backend/docs/held-records.md).

This was built on the throwaway `sync_probe` notes first. Since Task 17 the notes screen exists only in development builds.

**Check-ins and check-outs follow the same rules** (sections 1, 3, 5 and 6). They have their own upload door, `submit_visit_event`, their own table on the phone, `held_events`, and their own texts: see [visit-screens.md](visit-screens.md). Two reasons exist only for them: `visit_not_assigned` and `already_recorded`.

## 1. The rule

**A note a carer wrote is never dropped, and a refused note never looks uploaded** (the owner's decision, 2026-12-14).

Every note ends in one of three places:

- **filed** on the server, as a normal record;
- **held** on the server, on a shelf where someone above the author decides what happens to it;
- **still on the phone**, waiting to be sent, or marked as not sent.

Before this, the phone threw away any note the server refused. Test T4b lost two notes that way (see [sync-tests.md](sync-tests.md)).

## 2. What the carer sees

| Status | Meaning |
|---|---|
| **Waiting to upload** | Only on the phone. It will be sent by itself. |
| **Uploaded, waiting for confirmation** | The server filed it. Its copy has not come back to the phone yet. |
| **Saved** | The server's copy is on the phone. |
| **Rejected** | The server did not file it. The reason is under the note. |

A rejected note goes straight from "Waiting to upload" to "Rejected".

While any note is rejected, a banner says: "Rejected means a note was not added to the records. It has not been lost. The reason is under each note." The status box shows the number, for example "Nothing waiting to upload. 2 notes rejected."

The text under a rejected note:

| Reason code | Text |
|---|---|
| `author_not_active`, `access_changed` | Your access changed before this note was saved. It is kept safely for your manager to decide. |
| `agency_contained` | Your agency's account is on hold. This note is kept safely for the people above you to decide. |
| `invalid_record` | The system could not accept this note. It is kept safely. Please tell your manager. |
| `not_sent` | This note could not be sent. It is still on this phone. Please tell your manager. |

The first four codes come from the server. `not_sent` is the phone's own: the server has no copy.

## 3. What the phone does with each answer

The connector (`src/lib/powersync/connector.ts`) sends each note through the server's upload door, `submit_probe_note`. One file, `src/lib/powersync/upload-result.ts`, decides what the answer means:

| Answer | Result | What the phone does |
|---|---|---|
| `stored`, `duplicate` | done | The note leaves the queue. |
| `held`, `already_held` | held | Saves a rejected copy, then the note leaves the queue. |
| No response, HTTP 401, 404, 408, 429 or 5xx | retry | The note stays in the queue and is sent again. |
| "Too many records are waiting…" or "You must be signed in…" | retry | Same. |
| A deadlock, or a server that is not set up correctly (function missing or not callable) | retry | Same. Nothing is wrong with the note. |
| An answer that is not from our server (for example a public Wi-Fi sign-in page) | retry | Same. |
| The five refusals that can never succeed (for example "This record is too large to send") | not sent | Saves a rejected copy on this phone, then the note leaves the queue. |
| Any other refusal | not sent | Same, and the log says "not recognised". |

Three points that matter:

- **The copy is saved before the note leaves the queue.** If the app dies in between, the note is sent again, the server answers `already_held`, and the copy is written again. If the copy cannot be saved, the note stays in the queue.
- **A rejected note does not block the notes behind it.**
- **The server's errors share one code (`P0001`), so the phone compares the exact message text.** If a message in the server function changes, `upload-result.ts` must change with it. Until then, a changed message would count as "not sent": the note is kept, but a retry would no longer happen. Own error codes are planned.

A held reason the phone does not know yet is still treated as held, and shown with the `invalid_record` text.

## 4. The table on the phone: `held_notes`

Defined in `src/lib/powersync/schema.ts`. It is **local-only**: PowerSync never uploads or downloads it.

| Column | What it holds | Why |
|---|---|---|
| `id` | The note's own id, the same as in `sync_probe` | Finds the server's copy if the note is accepted later |
| `user_id` | The signed-in user whose note it is | Every list is filtered by it |
| `note` | The text as the carer wrote it | So the carer can still read it |
| `corrects` | The note this one corrects, if any | Same as the original |
| `device_created_at` | When the phone made the note | Order and time in the list |
| `state` | `held` (the server has it) or `not_sent` (only this phone has it) | Decides whether sign-out is safe |
| `reason_code` | The server's reason, or `not_sent` | Chooses the text |
| `updated_at` | When the phone last wrote the copy | For investigation |

**When someone accepts a held note**, it arrives through sync with the same id. The phone then shows it as Saved, once, and deletes the rejected copy.

## 5. When copies are kept or cleared

| What happens | `held` copies | `not_sent` notes and waiting notes |
|---|---|---|
| The user taps Sign out | Cleared. The server has them. | Sign-out is blocked while there are any |
| The app signs the user out (deactivated, or the session ended) | Kept, and hidden until the same user signs in again | Kept |
| A different user signs in | Cleared before that user sees the list | That user is refused while there are any |

**When the app signs the user out, the ordinary synced notes are cleared**, and only the rejected copies stay. If a note is still waiting in the upload queue, nothing is cleared.

**Sign-out blocked by a `not_sent` note:** "You cannot sign out yet. A note that could not be sent is only on this phone."

**A different user refused:** "This phone holds records from another user that have not reached the server. That user must sign in on this phone first, or speak to their manager."

**A deactivated carer who opens the app with unsent notes:** the app sends the waiting notes first, then signs them out. The server puts those notes on the shelf. If sending fails, the notes stay on the phone and the next sign-in tries again. The app waits **30 seconds** at most (the owner's decision, 2026-12-16): then it cancels the request, waits for the upload to stop, and signs out. If the server already had the cancelled note, sending it again creates no duplicate. This is in `src/lib/identity.ts` and `sendWaitingRecords()` in `src/lib/powersync/database.ts`.

## 6. Logging and Sentry

**The log** gets the result, the reason code, the error code, the HTTP status and the error type. Never a note's text, a server message, a token or a session.

**Sentry** is told about two reasons only, at least once per note. (If the app dies in the middle and sends the note again, it may report twice; that only adds an event to the same issue.)

- `invalid_record`: probably a bug in the app;
- `not_sent`: the only copy of a note is on one phone.

It receives a fixed text ("Rejected note: not_sent") with the author's user and agency ids. They are passed with the report, because a deactivated carer's notes are sent before the app has set them in Sentry. The other reasons are normal events, so they are not reported.

**Each reason is its own Sentry issue.** At first both fell into one issue, and the first `not_sent` sent no email because that issue was already open. `reportRejectedNote` in `src/lib/sentry.ts` now sets a separate group for each reason.

Sentry emails once for a new issue, and again only if a resolved issue comes back. **So resolve these issues once handled.** While one is open, the same reason from another carer sends no email.

## 7. Developer buttons

Development builds only, in the panel under the notes list. They are not in a production bundle (checked 2026-12-16).

| Button | What it adds | Result |
|---|---|---|
| Add a note the server will hold | `DEV-invalid`, 201 characters (the limit is 200) | Rejected, `invalid_record`, on the server's shelf |
| Add a note the server will refuse (blocks sign-out) | `DEV-too-large`, over the server's 4,096-byte limit | Rejected, `not_sent`, only on this phone |

**Removing a `DEV-too-large` note** means clearing the app's data on the test phone. This deletes everything the app keeps there, so first make sure nothing real is waiting:

```powershell
adb shell pm clear tech.ibantu.khariscare
```

Then sign in again, online.

## 8. The proof (2026-12-16)

Samsung SM-G960U1 (Galaxy S9), Android 10, development build, hosted migrations 1 to 21, as Carer A. Server times are UTC. Times on the phone come from screen recordings and are approximate.

| Test | Result | Evidence |
|---|---|---|
| P1 A normal note | PASS | Written 11:35:01, on the server 2.1 s later, Saved 7.2 s after the tap |
| P2 A lost answer | PASS | Sent twice. The second answer was `duplicate`. One row |
| P3 A note the server holds | PASS | On the shelf as `invalid_record`, Rejected on the phone, Sentry email with ids only. The next note was filed normally |
| P4 Deactivated while offline (T4b again) | PASS | Two notes written offline, then Carer A was deactivated. Both held as `author_not_active`, neither lost. Rejected about 20 to 23 s after reconnecting; "Uploaded" never appeared |
| P4b Deactivated while the app was closed | PASS | Two unsent notes. On opening, both reached the shelf (14:24:05 and 14:24:07), then the app showed the "not active" message |
| P5 Decisions | PASS | One P4 note accepted: filed with its original id and times. One dismissed: not filed |
| P6 Reactivated | PASS | The accepted note was Saved, once. The dismissed one stayed Rejected. Same after a restart |
| P7 Another user on the same phone | PASS | With four of Carer A's rejected copies on the phone, Owner B saw only their own note. Afterwards the copies were gone from the phone and all still on the server |
| P7 A note that cannot be sent | PASS | Rejected, with sign-out blocked before and after a restart. The next note was filed normally. Nothing on the server, as expected |
| P7 Sentry for `not_sent` | PASS after a fix | No email at first (section 6). After the fix: a new issue, and an email about 2 minutes after the event |
| P7 Clearing the app's data | PASS | After signing in again, the saved notes came back, no Rejected notes, and sign-out worked |

The deactivation, the decisions and the reactivation were run in the SQL editor as Owner A's signed-in identity, because there are no manager screens yet.

## 9. Known limits and open items

**On the phone:**

- **A dismissal does not reach the phone.** The note stays Rejected. Showing decisions belongs to the Phase 1 screens.
- **There is no way out for a `not_sent` note in the app.** It stays and blocks sign-out until the app's data is cleared. Real records need a proper way, for example a manager's help.
- **A deactivated carer cannot read their rejected notes** once the app has signed them out.
- **Rejected note text stays in the phone's storage while the carer is signed out.** On the data-protection list, to settle before real data.
- **A full shelf makes notes wait.** With 100 held notes for one author, the next note that would be held is retried, and the notes behind it wait too.

- **A stuck sign-in token can still delay the sign-out of a deactivated carer.** The 30-second limit covers the sending, the wait for a token included. But if the token is expiring at that very moment and its renewal never answers, Supabase's own sign-out waits for it too, and the opening screen stays longer. No note is lost. Belongs with the token work (item 2 in [sync-tests.md](sync-tests.md), section 10).
- **Going back to an app version from before Task 13b is not safe while a note is marked "could not be sent".** The old version does not know about these copies: it would allow sign-out and never show them. First check on the current version that no note is waiting or could not be sent.

**Not tested on the phone:** `access_changed` and `agency_contained`. They use the same path as `author_not_active`. The race behind `access_changed` needs the planned two-connection script.

**Alerts:** a repeat of the same reason sends no Sentry email while the issue is open (section 6).

**For every real table later:** its own upload door, the same four results, and a rejected copy on the phone. The server's checklist is in [held-records.md](../../backend/docs/held-records.md), "Adding a real table".
