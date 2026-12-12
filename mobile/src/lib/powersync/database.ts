// The phone's local database, and starting and stopping sync.
//
// The database works offline from the first moment; sync runs on top of it
// while the user is signed in.
//
// Rule (the user's decision, 2026-12-12): notes that have not uploaded are
// never deleted from the phone. Sign-out is disabled while any are waiting,
// and clearLocalData() refuses too, so no other path can wipe them.

import { PowerSyncDatabase, SyncStreamConnectionMethod } from '@powersync/react-native';

import { SupabaseConnector } from './connector';
import { AppSchema } from './schema';

export const db = new PowerSyncDatabase({
  schema: AppSchema,
  database: { dbFilename: 'kharis-care.db' },
});

const connector = new SupabaseConnector();

// Connect after sign-in (or at start-up when a saved session exists).
// From then on PowerSync downloads and uploads by itself, and reconnects
// after the phone comes back online.
//
// WebSocket, not the default HTTP stream (decided 2026-12-12): on the demo
// phone (Samsung S9, Android 10) the HTTP sync stream never got an answer
// (timed out after 30 s; nothing reached PowerSync's logs) while the
// phone's browser reached the same server. WebSocket worked first time.
// Re-check HTTP on newer phones before the real app.
export async function startSync(): Promise<void> {
  await db.connect(connector, { connectionMethod: SyncStreamConnectionMethod.WEB_SOCKET });
}

// Stop syncing. Keeps all local data, including waiting notes.
export async function stopSync(): Promise<void> {
  await db.disconnect();
}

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

export class NotesWaitingError extends Error {
  constructor(count: number) {
    super(`${count} note(s) have not uploaded yet. They must upload before this phone is cleared.`);
    this.name = 'NotesWaitingError';
  }
}

// Disconnect and delete the local rows, so the next user starts empty.
// Refuses while any note is waiting to upload.
export async function clearLocalData(): Promise<void> {
  const waiting = await waitingUploadCount();
  if (waiting > 0) throw new NotesWaitingError(waiting);
  await db.disconnectAndClear();
}
