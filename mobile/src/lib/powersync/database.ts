// The phone's local database, and starting and stopping sync.
//
// The database works offline from the first moment; sync runs on top of it
// while the user is signed in.
//
// Rule (the user's decision, 2026-12-12): notes that have not uploaded are
// never deleted from the phone. Sign-out is disabled while any are waiting,
// and clearLocalData() refuses too, so no other path can wipe them.
// A rejected note in state 'not_sent' counts the same way (Task 13b): this
// phone has the only copy. A 'held' one does not: the server has it.
//
// The save gate (after review, 2026-12-12): saveNote() is the only way to
// add a note. Before the upload queue is counted for sign-out or clearing,
// the gate is closed and any save in progress is allowed to finish, so no
// note can be saved between the count and the sign-out or the clear.

import { PowerSyncDatabase, SyncStreamConnectionMethod } from '@powersync/react-native';

import { SupabaseConnector } from './connector';
import { AppSchema } from './schema';

export const db = new PowerSyncDatabase({
  schema: AppSchema,
  database: { dbFilename: 'kharis-care.db' },
});

const connector = new SupabaseConnector();

// --- The save gate -------------------------------------------------------

let gateClosed = false;
let savesInProgress = 0;
let onSavesSettled: (() => void)[] = [];

// True from the moment the user's own sign-out may go ahead. It tells
// "the user tapped Sign out" from "the app signed them out".
let signOutChosen = false;

function waitForSavesInProgress(): Promise<void> {
  if (savesInProgress === 0) return Promise.resolve();
  return new Promise((resolve) => onSavesSettled.push(resolve));
}

export class SavingClosedError extends Error {
  constructor() {
    super('Notes cannot be added while signing out.');
    this.name = 'SavingClosedError';
  }
}

// Saves a note on the phone; PowerSync queues it for upload. The id comes
// from SQLite's uuid(), device_created_at is the phone's time now.
// corrects: the id of an earlier note this one corrects (Task 10, T3; only
// the dev-only "Correct this note" button sets it for now). Empty otherwise.
export async function saveNote(input: {
  agencyId: string;
  membershipId: string;
  note: string;
  corrects?: string | null;
}): Promise<void> {
  if (gateClosed) throw new SavingClosedError();
  savesInProgress++;
  try {
    await db.execute(
      `INSERT INTO sync_probe (id, agency_id, membership_id, note, corrects, device_created_at)
       VALUES (uuid(), ?, ?, ?, ?, ?)`,
      [input.agencyId, input.membershipId, input.note, input.corrects ?? null, new Date().toISOString()],
    );
  } finally {
    savesInProgress--;
    if (savesInProgress === 0) {
      const waiters = onSavesSettled;
      onSavesSettled = [];
      waiters.forEach((resolve) => resolve());
    }
  }
}

// Closes the gate, lets saves in progress finish, then counts the notes
// that exist only on this phone.
async function closeGateAndCount(): Promise<number> {
  gateClosed = true;
  await waitForSavesInProgress();
  return onlyOnPhoneCount();
}

// --- Sync -------------------------------------------------------------------

// Connect after sign-in (or at start-up when a saved session exists).
// From then on PowerSync downloads and uploads by itself, and reconnects
// after the phone comes back online. Opens the save gate for this user.
//
// WebSocket, not the default HTTP stream (decided 2026-12-12): on the demo
// phone (Samsung S9, Android 10) the HTTP sync stream never got an answer
// (timed out after 30 s; nothing reached PowerSync's logs) while the
// phone's browser reached the same server. WebSocket worked first time.
// Re-check HTTP on newer phones before the real app.
export async function startSync(): Promise<void> {
  gateClosed = false;
  signOutChosen = false;
  await db.connect(connector, { connectionMethod: SyncStreamConnectionMethod.WEB_SOCKET });
}

// Stop syncing. Keeps all local data, including waiting notes.
export async function stopSync(): Promise<void> {
  await db.disconnect();
}

// --- The upload queue -------------------------------------------------------

// How many notes are still waiting to upload.
export async function waitingUploadCount(): Promise<number> {
  const stats = await db.getUploadQueueStats();
  return stats.count;
}

// The ids of the notes still in PowerSync's upload queue. ps_crud is
// PowerSync's own queue table; only this file reads it.
export async function queuedNoteIds(): Promise<Set<string>> {
  const rows = await db.getAll<{ id: string | null }>(
    "SELECT json_extract(data, '$.id') AS id FROM ps_crud WHERE json_extract(data, '$.type') = 'sync_probe'",
  );
  return new Set(rows.map((row) => row.id).filter((id): id is string => !!id));
}

// Sends the waiting notes once, without starting sync (Task 13b). For a
// deactivated user who opens the app again with unsent notes: the server's
// upload door still takes them and holds them for a decision. Throws when
// something could not be sent; those notes stay in the queue.
// Only call it while sync is not running.
export async function sendWaitingNotes(): Promise<void> {
  if ((await waitingUploadCount()) > 0) await connector.uploadData(db);
}

// --- Rejected notes ------------------------------------------------------------

// How many rejected notes the server does not have.
async function notSentCount(): Promise<number> {
  const row = await db.get<{ n: number }>(
    "SELECT count(*) AS n FROM held_notes WHERE state = 'not_sent'",
  );
  return row.n;
}

// How many notes exist only on this phone: waiting to upload, or not sent.
// The queue is counted first: a note moving from one to the other is then
// counted twice, never missed.
export async function onlyOnPhoneCount(): Promise<number> {
  return (await waitingUploadCount()) + (await notSentCount());
}

// When someone accepts a held note, the server's copy arrives through sync
// with the same id (and created_at, which only the server sets). The
// rejected copy is then no longer needed.
export async function removeAcceptedCopies(): Promise<void> {
  await db.execute(
    'DELETE FROM held_notes WHERE id IN (SELECT id FROM sync_probe WHERE created_at IS NOT NULL)',
  );
}

// --- Sign-out and clearing ----------------------------------------------------

// Call before signing out. Returns how many notes exist only on this phone.
// If any do, the gate opens again (sign-out must not go ahead); if none, it
// stays closed until the next startSync().
export async function prepareSignOut(): Promise<number> {
  const waiting = await closeGateAndCount();
  if (waiting > 0) gateClosed = false;
  else signOutChosen = true;
  return waiting;
}

// Did the user tap Sign out (true), or did the app sign them out (false)?
export function wasSignOutChosen(): boolean {
  return signOutChosen;
}

export class NotesWaitingError extends Error {
  constructor(count: number) {
    super(`${count} note(s) exist only on this phone, so it cannot be cleared.`);
    this.name = 'NotesWaitingError';
  }
}

// Disconnect and delete the local rows, so the next user starts empty.
// Refuses while any note exists only on this phone. The gate stays closed
// either way: this only runs when nobody is signed in, and startSync()
// reopens it.
//
// keepHeld: true keeps the rejected notes the server holds, so the same user
// still sees them after signing in again. Returns true when some were kept.
export async function clearLocalData({ keepHeld }: { keepHeld: boolean }): Promise<boolean> {
  const waiting = await closeGateAndCount();
  if (waiting > 0) throw new NotesWaitingError(waiting);
  // clearLocal: false leaves the local-only table (held_notes) alone.
  await db.disconnectAndClear({ clearLocal: !keepHeld });
  const row = await db.get<{ n: number }>('SELECT count(*) AS n FROM held_notes');
  return row.n > 0;
}
