# First sync: how the phone side of the Task 9 probe works

Status: built and demonstrated on a real phone (Samsung S9, Android 10) on 2026-12-12. The backend side is in [backend/docs/sync-probe.md](../../backend/docs/sync-probe.md).

## 1. What it is

The Task 9 probe proves that a note typed on a phone reaches Postgres and comes back, offline included, before any real care table exists. The app has two screens: sign-in, and "My notes". The table behind it, `sync_probe`, is throwaway and is dropped after G1. The wiring (session, identity, PowerSync connector, sync status) carries into the real carer app.

Fake data only. Test logins end in `@test.local`.

## 2. The files

All in `mobile/src/`.

| File | What it does |
|---|---|
| `lib/supabase.ts` | The one Supabase client. Keeps the session in secure storage, split into chunks. Refreshes the token only while the app is on screen. |
| `lib/identity.ts` | Looks up the user's active membership and agency online, and keeps a copy (ids only). Decides who may sign in while unsent notes are on the phone. |
| `lib/powersync/schema.ts` | The phone's local `sync_probe` table, matching the server's columns. |
| `lib/powersync/connector.ts` | Gives PowerSync the user's token, and uploads waiting notes to Supabase. Holds the probe-only upload policy. |
| `lib/powersync/database.ts` | Opens the local database, starts and stops sync, saves notes (the only writer, behind the save gate), reads the upload queue, and clears the phone (refusing while notes wait). |
| `components/sign-in.tsx` | The sign-in screen: email, password, "Show password", plain error messages. |
| `app/_layout.tsx` | The root. Reacts to sign-in and sign-out, runs the identity check, starts sync, shows the "Getting things ready…" and "Signing out…" screen. |
| `app/index.tsx` | "My notes": the sync status box, adding a note, the list with labels, sign-out. |

The Expo starter screens and components were removed; nothing used them.

## 3. How sign-in, identity and sync fit together

1. **Sign-in.** The user signs in with email and password. Supabase keeps the session in the phone's secure storage. A session is a few KB and some phones refuse large values there, so it is stored in pieces of about 1,800 characters. A missing piece counts as "no session", so the user simply signs in again.
2. **Identity.** `memberships` is never synced to the phone, but every note needs the writer's `membership_id` and `agency_id`. So after sign-in the app reads the user's own membership row online (RLS allows it) and keeps a copy with ids only, no name or email. **The first sign-in on a phone must be online.** Later, offline, the copy is used, but only for the same user.
3. **Sync.** PowerSync asks for credentials. The connector hands over the Supabase access token. PowerSync checks it against the Supabase signing key and sends the user their own `sync_probe` rows (see the stream in `backend/powersync/sync-rules.yaml`).
4. **Upload.** A new note is saved on the phone at once, with an id made on the phone (`uuid()`), and queued. The connector sends it to Supabase as a plain insert, **as the user**, so RLS and the writer fence trigger (migration 19) check it. The phone never sets `created_at`; the server does.
5. **Sign-out.** Sync stops and the phone is cleared, so the next user starts empty.

Each user receives **only their own notes**, even owners and managers. The database would let a manager read the agency's rows, but the stream sends only the user's own.

## 4. Rules decided for the probe only (2026-12-12)

**Upload policy (decision C, refined)**, in `connector.ts`:

| What happened | What the app does |
|---|---|
| Stored, or duplicate id (Postgres `23505`) | Done. A retry that repeats a stored note is harmless. |
| No response, any 5xx (for example a waking hosted project), 401, 408, 429 | Keep the note and retry in a few seconds. |
| Any other refusal (for example `42501` from RLS) | Drop the note and log only the code. |

**Real care records must never be dropped silently.** They will need a visible "rejected records" queue. Do not copy this policy to them.

**Unsent notes are never wiped:**
- Sign-out is disabled while any note waits to upload, and the screen says why.
- Clearing the phone refuses while notes wait, whatever asks for it.
- If a session ends by itself while notes wait, the notes and the identity copy stay. Only the same user may sign in on that phone until they upload. Anyone else sees: "This phone holds notes from another user that have not uploaded yet."
- Saving is paused (the save gate in `database.ts`) while the queue is counted for sign-out or clearing, so no note can be saved between the check and the clear.
- Sign-out is for this phone only (`scope: 'local'`). Other devices with the same login stay signed in.

**Logging:** never tokens, passwords, sessions or note text. Error codes only.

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
- **Uploaded, waiting for confirmation** (grey): left the phone; the server's copy has not come back yet.
- **Saved** (green): the server's copy has arrived.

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
- **Rejected-records queue** for real care records (see section 4).
- **A refused note briefly looks uploaded.** It leaves the queue, so for a few seconds it shows "Uploaded, waiting for confirmation" and sign-out is allowed, until the next sync removes it. Accepted for the probe (decision C); the rejected-records queue fixes this for real records.
- **Deactivated user with unsent notes.** Their notes can never upload, and the phone stays locked to them. The real app needs a manager-side way out.
- **Own rows only.** Managers do not receive staff notes on the phone. Decide what the real streams send to whom.
- **Phone clocks drift.** The demo phone ran about 2 seconds ahead of the server. Trust the server's `created_at` for order.
- **Sign-in methods.** Email and password for now. Social sign-in, email codes or Workspace sign-in are a decision for the planner, with the invite flow.
- **Look and feel (week 2).** Logo, background, and an eye icon in the password field instead of the "Show password" link.
- **Noisy offline errors.** Offline retries are logged as errors. The real app should treat offline as a normal state.
- **Expected warning.** `Trying to close for the second time` appeared once during a reload. Watch whether it appears at other times.
