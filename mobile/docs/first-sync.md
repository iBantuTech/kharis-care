# First sync: how the phone side of the Task 9 probe works

Status: built and demonstrated on a real phone (Samsung S9, Android 10) on 2026-12-12. The backend side is in [backend/docs/sync-probe.md](../../backend/docs/sync-probe.md).

Updated on 2026-12-16 (Task 13b): a note the server refuses is no longer dropped. It is shown as Rejected, with a reason. See [held-notes.md](held-notes.md).

Updated on 2026-12-19 (Task 17): the app now opens on the carer's visits, and "My notes" exists only in development builds (the button "Open My notes" at the bottom of the list). Sign-in, identity and sync below still work this way, for check-ins too. The visit screens are in [visit-screens.md](visit-screens.md).

## 1. What it is

The Task 9 probe proves that a note typed on a phone reaches Postgres and comes back, offline included, before any real care table exists. The app has two screens: sign-in, and "My notes". The table behind it, `sync_probe`, is throwaway and is dropped after G1. The wiring (session, identity, PowerSync connector, sync status) carries into the real carer app.

Fake data only. Test logins end in `@test.local`.

## 2. The files

All in `mobile/src/`.

| File | What it does |
|---|---|
| `lib/supabase.ts` | The one Supabase client, and the only way to sign in and out. The session is kept in secure storage (`session-store.ts`). |
| `lib/identity.ts` | Looks up the user's active membership and agency online, and keeps a copy (ids only). Decides who may sign in while notes exist only on this phone. Sends a deactivated user's waiting notes before the app signs them out. |
| `lib/powersync/schema.ts` | The phone's local tables: `sync_probe`, matching the server's columns, and `held_notes`, the rejected copies, which never sync. |
| `lib/powersync/connector.ts` | Gives PowerSync the user's token, and sends waiting notes through the server's upload door. Keeps a copy of a rejected note before it leaves the queue. |
| `lib/powersync/upload-result.ts` | Decides what the server's answer to a note means: done, held, retry or not sent. |
| `lib/powersync/database.ts` | Opens the local database, starts and stops sync, saves notes (the only writer, behind the save gate), reads the upload queue, and clears the phone (refusing while notes exist only on this phone). |
| `components/sign-in.tsx` | The sign-in screen: email, password, "Show password", plain error messages. |
| `app/_layout.tsx` | The root. Draws the screen that fits. Who is signed in and what is cleared is decided in `lib/sign-in-flow.ts` (section 9). |
| `components/notes-screen.tsx` (until Task 17: `app/index.tsx`) | "My notes": the sync status box, adding a note, the list with labels, the reason under a rejected note, sign-out. |

The Expo starter screens and components were removed; nothing used them.

## 3. How sign-in, identity and sync fit together

1. **Sign-in.** The user signs in with email and password. Supabase keeps the session in the phone's secure storage. A session is a few KB and some phones refuse large values there, so it is stored in pieces of about 1,800 characters. If a piece is missing, the app shows the sign-in screen and clears nothing.
2. **Identity.** `memberships` is never synced to the phone, but every note needs the writer's `membership_id` and `agency_id`. So after sign-in the app reads the user's own membership row online (RLS allows it) and keeps a copy with ids only, no name or email. **The first sign-in on a phone must be online.** Later, offline, the copy is used, but only for the same user.
3. **Sync.** PowerSync asks for credentials. The connector hands over the Supabase access token. PowerSync checks it against the Supabase signing key and sends the user their own `sync_probe` rows (see the stream in `backend/powersync/sync-rules.yaml`).
4. **Upload.** A new note is saved on the phone at once, with an id made on the phone (`uuid()`), and queued. The connector sends it to the server function `submit_probe_note`, **as the user**. The function files the note, or holds it for someone above the author to decide. (Until Task 13b this was a plain insert.) The phone never sets `created_at`; the server does.
5. **Sign-out.** Sync stops and the phone is cleared, so the next user starts empty. If the app signs the user out by itself, their held copies stay, hidden, for that same user (see [held-notes.md](held-notes.md), section 5).

Each user receives **only their own notes**, even owners and managers. The database would let a manager read the agency's rows, but the stream sends only the user's own.

## 4. Rules for uploads and unsent notes

**Uploads.** A note is never dropped. The server files it or holds it, or it stays on the phone. What the phone does with each answer is in [held-notes.md](held-notes.md), section 3.

**History.** From 2026-12-12 until Task 13b, a probe-only policy dropped any note the server refused and logged only the code. Test T4b lost two notes that way. The policy is gone from the code. Never bring it back.

**Unsent notes are never wiped:**
- Sign-out is disabled while any note waits to upload, or was rejected and not sent (the phone has the only copy). The screen says why.
- Clearing the phone refuses while such notes exist, whatever asks for it.
- If a session ends by itself while such notes exist, the notes and the identity copy stay. Only the same user may sign in on that phone. Anyone else sees: "This phone holds records from another user that have not reached the server. That user must sign in on this phone first, or speak to their manager."
- Saving is paused (the save gate in `database.ts`) while the queue is counted for sign-out or clearing, so no note can be saved between the check and the clear.
- Sign-out is for this phone only (`scope: 'local'`). Other devices with the same login stay signed in.

**Logging:** never tokens, passwords, sessions, server messages or note text. Only the result, the reason code, the error code, the HTTP status and the error type.

## 5. Connection method: WebSocket

`startSync()` connects with WebSocket, not PowerSync's default HTTP stream. On the demo phone the HTTP stream never got an answer: it timed out after 30 seconds, and nothing reached PowerSync's logs, while the phone's browser reached the same server. WebSocket worked first time. Re-check HTTP on newer phones before the real app.

## 6. Set-up

Values go in `mobile/.env.local`, which is gitignored. `mobile/.env.example` holds the names only.

| Name | Where the value comes from |
|---|---|
| `EXPO_PUBLIC_SUPABASE_URL` | Supabase dashboard, project settings, API |
| `EXPO_PUBLIC_SUPABASE_PUBLISHABLE_KEY` | Supabase dashboard, API keys (the publishable key, never the secret one) |
| `EXPO_PUBLIC_POWERSYNC_URL` | PowerSync dashboard, the instance URL. It starts with `https://`. It is **not** the database host (`db.….supabase.co`); the app stops with a clear message if it does not start with `https://`. |

Values are fixed when the app is bundled. After changing `.env.local`, stop Metro and start it again with `--clear`.

Commands, from `C:\dev\kharis-care\mobile`:

- `npx expo start --dev-client --clear` when the development build is already on the phone. This task added no native code, so no rebuild was needed.
- `npx expo run:android` only when native code changes or the build is missing.
- `npx tsc --noEmit` (typecheck) and `npx expo lint` (lint).

If the hosted Supabase project was idle, the first sign-in can fail for a few minutes while it wakes. The app says so.

## 7. Running the demo

The labels on each note:

- **Waiting to upload** (amber): still in the phone's upload queue.
- **Uploaded, waiting for confirmation** (grey): the server filed it; its copy has not come back yet.
- **Saved** (green): the server's copy has arrived.
- **Rejected** (red): the server did not file it. The reason is under the note. Added in Task 13b; this checklist does not cover it, see [held-notes.md](held-notes.md), sections 7 and 8.

The checklist:

1. Sign in as the Agency A carer. You see "Signing in…", then "Getting things ready…", then the notes.
2. Online, add a note. It turns Saved and appears in the hosted `sync_probe` table.
3. Airplane mode on, add two notes. They stay "Waiting to upload", sign-out is disabled, and they are not in the hosted table.
4. Airplane mode off. Both turn Saved; exactly two new rows, no duplicates.
5. Close the app completely and reopen it. You are still signed in and the notes are there.
6. Sign out and in again. The list empties, then fills from the server.
7. Sign in as Owner B. No Agency A notes. Add "From B", then sign in as Carer A: "From B" is not there.

In airplane mode a development build shows a red overlay for each failed reconnect (every few seconds). That is expected and only happens in development. Tap Dismiss.

Results on 2026-12-12: every step passed. Upload after reconnecting took about 8 seconds.

## 8. Known gaps and open items

- **Offline-safe identity.** The first sign-in must be online. The real app needs a better design.
- **Rejected records.** Done for the probe in Task 13b (2026-12-16). Real care tables need their own version. The remaining limits are in [held-notes.md](held-notes.md), section 9.
- **A refused note briefly looked uploaded.** Fixed in Task 13b: it goes straight from "Waiting to upload" to "Rejected".
- **Deactivated user with unsent notes.** Mostly solved in Task 13b: their notes are sent and held when they next open the app online. Still open: a note that could not be sent (`not_sent`) keeps the phone locked to that user, with no way out in the app.
- **Own rows only.** Managers do not receive staff notes on the phone. Decide what the real streams send to whom.
- **Phone clocks drift.** The demo phone ran about 2 seconds ahead of the server. Trust the server's `created_at` for order.
- **Sign-in methods.** Email and password for now. Social sign-in, email codes or Workspace sign-in are a decision for the planner, with the invite flow.
- **Look and feel (week 2).** Logo, background, and an eye icon in the password field instead of the "Show password" link.
- **Noisy offline errors.** Offline retries are logged as errors. The real app should treat offline as a normal state.
- **Expected warning.** `Trying to close for the second time` appeared once during a reload. Watch whether it appears at other times.

## 9. Opening without signal (Task 14b)

**The rule.** No signal is not the same as signed out. Only three things end a sign-in: the carer taps Sign out, the server clearly refuses the session, or the server clearly says that the carer is not active. A record that exists only on this phone is never cleared by any of this.

**What the app shows when it opens**

| On the phone | What happens |
|---|---|
| No stored session | Sign-in screen. The first sign-in needs a connection |
| Session valid, own identity copy | Asks for the membership (5 seconds at most), then opens |
| Session expired, own identity copy | Opens at once. Renewed when there is signal |
| Session expired; the server gives an error, does not answer, or a Wi-Fi login page answers | The same: stays open and tries again |
| Clearly refused | Sign-in screen: "Your sign-in has ended". Unsent records stay. The same person signs in and they are sent |
| Session, but no or a damaged identity copy | "Connect to the internet to finish signing in", with Try again and Sign out. Clears nothing |
| Identity copy of someone else | If that person has unsent records: refused. Otherwise the server must confirm the new person before anything is cleared |
| Session cannot be read | Read three times, then the sign-in screen. Clears nothing |

**What counts as a refusal.** Only a 4xx answer with one of these codes: `refresh_token_not_found`, `refresh_token_already_used`, `session_not_found`, `session_expired`, `user_not_found`, `user_banned`. Everything else, unknown errors included, means "try again later".

**Coming back.** While the app is on screen without sync, it asks Supabase's health address after 2, 4 and 8 seconds, then every 15. Only Supabase's own answer counts. Then it renews the sign-in, connects sync and checks the membership. Without a clear answer about the membership it asks again every 30 seconds. Nothing asks for the session while the token has expired and Supabase has not answered.

**When renewing keeps failing** although Supabase answers: after about 2 minutes, "We could not renew your sign-in. Your work is saved on this phone." with "Sign in again". Only the same person can go on, nothing is cleared, and the visit stays open behind it. Sentry gets the short code once.

**Signing out.** Without a connection the app first warns: "You need the internet to sign in again." Removing the sign-in then takes 10 seconds at most.

**The rule for a damaged or missing identity copy.** A missing copy does not prove that the phone is empty: Android deletes a value it cannot decrypt. First the server must confirm the person. Then the records and drafts on the phone say whose they are. If they all belong to this person, everything stays. If not, or if there are none, the phone's data is cleared, but never a record that has not reached the server: if there is one, the person is refused and only the "last seen near" times are cleared. Visits and client details come back from the server. What is cleared includes another person's unsaved drafts and the phone's copies of records the server holds. One known gap: a note the server holds without its words (unknown visit) can have its only words in that copy (Task 18e).

**The files** (in `src/lib/`)

| File | What it does |
|---|---|
| `session-rules.ts` | Reads the stored session, sorts the server's answers |
| `session-store.ts` | Keeps and removes the session in secure storage |
| `renewal-filter.ts` | Lets a renewal end a sign-in only after a clear refusal |
| `connection-keeper.ts`, `connection.ts` | Finds out whether the server is back; connects that to the phone |
| `identity-rules.ts` | What the membership answer means |
| `sign-in-flow.ts`, `app-session.ts` | Who is signed in and which screen shows; connects that to the phone |
| `account-steps.ts` | The steps of Sign in, Sign in again and Sign out |

**Known limits**

- **Proven on one phone only so far:** the S9, development build, and four tests are still open there (O8, O11, O12, O14). The release build and the Huawei are WAITING: [sync-tests.md](sync-tests.md), section 12.
- **No time limit offline, for now** (owner's decision, Dec 2026). Someone who finds the phone, or a carer deactivated while offline, can read what is already on it until it connects. The app lock, the encrypted database and the remote wipe must come before real data. On the data-protection adviser list.
- **An offline sign-out leaves that session open on the server.** The phone cannot tell the server. The session is gone from the phone.
- **A removal that fails.** The app says that sign-out did not work and goes on; the carer can try again. Nothing is lost. What happens on the server depends on the sign-in on the phone. Still valid and online: the library ends the session on the server, so the app goes on until the token expires (1 hour at most), and then the carer must sign in again. Expired, or about to expire: the server is not asked, so the session stays open there.
- **A sign-in whose answer takes longer than 30 seconds stores nothing**, also when the server answers later. The carer signs in again. If the answer came just in time and the phone is still saving it at 30 seconds, the app can say "no connection" and the sign-in still works a moment later. It is the person who typed that password. Only if saving hangs for a long time could that be someone who has already handed the phone on.
- **A refusal is not remembered when the phone cannot delete the session.** The app shows the sign-in screen, but after a restart without signal it can open again with the same carer's own visits, until it is online. That is no more than the limit "No time limit offline" allows.
- **A new sign-in can be lost in the moment it is saved.** If the server's refusal of the old sign-in arrives while "Sign in again" is writing the new one, the new one is removed too. The carer signs in once more. Nothing else is lost.
- **A piece of the session that cannot be deleted at sign-out** stays in the secure storage until the next sign-in or sign-out. The app still says signed out: without the count nobody can use it.
- **An older build cannot read the new session format** and signs the carer out. Pieces of the session can then stay in the secure storage until a build from Task 14b or later signs out. Sign out before you install an older build.
- **After a failed renewal the library waits 60 seconds, by the phone's clock.** If the clock is moved back in that time, the wait is longer.
- **Coming back can take up to about a minute.**
- **A damaged identity copy and "not active" together:** the waiting records are not sent. They stay on the phone.
- **A carer deactivated while the phone stays online** is told at the next outage or the next start, not at once.
- **`database.ts`, `connector.ts`, `connection.ts` and `identity.ts` have no tests in the repo.** They were tested with scratch tests only (Dec 2026). The pure rules, the flow, the keeper, the store and the filter do have tests.
