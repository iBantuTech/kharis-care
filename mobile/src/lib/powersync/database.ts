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
// When the app itself signs someone out, clearLocalData() still clears the
// synced notes and keeps the rejected ones.
// Check-ins and check-outs follow exactly the same rules (Task 17). One still
// waiting for its location counts as waiting too.
// So do task answers and visit notes (Task 18c). A note's draft is not a
// record: it never blocks anything, but the user's own sign-out asks before
// it is deleted (the owner's decision, 2026-12-22).
//
// The save gate (after review, 2026-12-12): saveNote(), saveTap(),
// saveAnswer() and saveVisitNote() are the only ways to add a record. Before the upload queue is counted for sign-out
// or clearing, the gate is closed and any save in progress is allowed to
// finish, so nothing can be saved between the count and the sign-out or the
// clear.

import { PowerSyncDatabase, SyncStreamConnectionMethod } from '@powersync/react-native';

import { getInstallId } from '@/lib/install-id';
import { eventExtras, extrasMetadata } from '@/lib/visits/location-reason';
import type { EventKind, Fix } from '@/lib/visits/visit-rules';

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

// True from the moment a clearing counts what it keeps until the next
// startSync(): a draft that landed after that count would belong to nobody
// the phone knows (CodeRabbit, 2026-12-24).
let draftsSealed = false;

// Draft writes the note box has queued but that may not have reached
// saveDraft yet. The clearing waits for them before it seals, so the
// carer's last words land and are counted (CodeRabbit, 2026-12-24).
const pendingDraftWrites = new Set<Promise<void>>();

export function trackDraftWrite(write: Promise<void>): void {
  pendingDraftWrites.add(write);
  void write.finally(() => pendingDraftWrites.delete(write)).catch(() => {});
}

function waitForSavesInProgress(): Promise<void> {
  if (savesInProgress === 0) return Promise.resolve();
  return new Promise((resolve) => onSavesSettled.push(resolve));
}

export class SavingClosedError extends Error {
  constructor() {
    super('Nothing can be added while signing out.');
    this.name = 'SavingClosedError';
  }
}

// Runs one save, unless the gate is closed.
async function saveThroughGate<T>(save: () => Promise<T>): Promise<T> {
  if (gateClosed) throw new SavingClosedError();
  return countSave(save);
}

// Counts a save while it runs, so closing the gate waits for it.
async function countSave<T>(save: () => Promise<T>): Promise<T> {
  savesInProgress++;
  try {
    return await save();
  } finally {
    savesInProgress--;
    if (savesInProgress === 0) {
      const waiters = onSavesSettled;
      onSavesSettled = [];
      waiters.forEach((resolve) => resolve());
    }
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
  await saveThroughGate(() =>
    db.execute(
      `INSERT INTO sync_probe (id, agency_id, membership_id, note, corrects, device_created_at)
       VALUES (uuid(), ?, ?, ?, ?, ?)`,
      [input.agencyId, input.membershipId, input.note, input.corrects ?? null, new Date().toISOString()],
    ),
  );
}

// --- Check-ins and check-outs (Task 17) -------------------------------------
//
// Two steps, because the location takes up to 20 seconds and an event can
// never be changed once it exists:
//   1. saveTap() at the tap: a row in pending_events, with the final id and
//      time. From here on nothing is lost.
//   2. finishTap() when the wait is over: the row becomes the event, once.
// A tap whose wait was cut off (the app was closed) is finished without a
// location by finishLeftoverTaps().

// Taps whose location is being looked for right now, in this run of the app.
const waitingTaps = new Set<string>();

// Saves the tap and returns the id of each kind, in order. Returns null when
// this visit already has one of these kinds on this phone (a double tap):
// nothing is saved then. Two kinds ("Check in now" at a check-out) are saved
// in one step: both or neither (CodeRabbit, 2026-12-20).
// again: the carer was asked and wants to send another one (the owner's
// decision, 2026-12-20). The server keeps the first that arrives and holds the
// other for a manager. Even then not while the last tap is still being
// finished: that would be a double tap.
export async function saveTap(input: {
  userId: string;
  agencyId: string;
  membershipId: string;
  visitId: string;
  kinds: EventKind[];
  tappedAt: number;
  again: boolean;
}): Promise<string[] | null> {
  return saveThroughGate(() =>
    db.writeTransaction(async (tx) => {
      for (const kind of input.kinds) {
        const { unfinished, finished } = await tx.get<{ unfinished: number; finished: number }>(
          `SELECT (SELECT count(*) FROM pending_events WHERE visit_id = ?1 AND kind = ?2 AND user_id = ?3)
                    AS unfinished,
                  (SELECT count(*) FROM held_events WHERE visit_id = ?1 AND kind = ?2 AND user_id = ?3)
                + (SELECT count(*) FROM visit_events WHERE visit_id = ?1 AND kind = ?2) AS finished`,
          [input.visitId, kind, input.userId],
        );
        if (unfinished > 0 || (finished > 0 && !input.again)) return null;
      }
      const ids: string[] = [];
      for (const kind of input.kinds) {
        const { id } = await tx.get<{ id: string }>('SELECT uuid() AS id');
        // Before the row exists, so finishLeftoverTaps() never takes it.
        waitingTaps.add(id);
        ids.push(id);
        await tx.execute(
          `INSERT INTO pending_events
             (id, user_id, agency_id, membership_id, visit_id, kind, occurred_at)
           VALUES (?, ?, ?, ?, ?, ?, ?)`,
          [
            id,
            input.userId,
            input.agencyId,
            input.membershipId,
            input.visitId,
            kind,
            new Date(input.tappedAt).toISOString(),
          ],
        );
      }
      return ids;
    }),
  );
}

// Turns a saved tap into its event: both changes happen, or neither. PowerSync
// then queues the event for upload. Doing it twice is harmless: the second
// time there is no saved tap any more. Not through the gate: the tap is
// already counted as waiting, before and after.
// fix: null means "location unavailable".
// ids: the taps of one tap ("Check in now" saves two), finished in one step,
// so they get the same location or none is finished yet (CodeRabbit,
// 2026-12-21).
// extras: the three extra facts, packed (location-reason.ts). They go into the
// row's _metadata, which PowerSync carries with the upload; the connector
// sends them. Never a column, never shown. null: sent empty.
export async function finishTap(
  ids: readonly string[],
  fix: Fix | null,
  extras: string | null,
): Promise<void> {
  try {
    await db.writeTransaction(async (tx) => {
      for (const id of ids) {
        const tap = await tx.getOptional<{ id: string }>(
          'SELECT id FROM pending_events WHERE id = ?',
          [id],
        );
        if (!tap) continue;
        await tx.execute(
          `INSERT INTO visit_events
             (id, agency_id, visit_id, membership_id, kind, occurred_at,
              latitude, longitude, accuracy_m, location_unavailable, _metadata)
           SELECT id, agency_id, visit_id, membership_id, kind, occurred_at, ?, ?, ?, ?, ?
             FROM pending_events WHERE id = ?`,
          [
            // As exact as the server keeps them.
            fix ? fix.latitude.toFixed(6) : null,
            fix ? fix.longitude.toFixed(6) : null,
            fix && fix.accuracy !== null ? fix.accuracy.toFixed(2) : null,
            fix ? 0 : 1,
            extras,
            id,
          ],
        );
        await tx.execute('DELETE FROM pending_events WHERE id = ?', [id]);
      }
    });
  } finally {
    for (const id of ids) waitingTaps.delete(id);
  }
}

// The install id (lib/install-id.ts), made with SQLite's uuid() the first
// time. null when it cannot be read: the event is then sent without it.
export function installId(): Promise<string | null> {
  return getInstallId(async () => (await db.get<{ id: string }>('SELECT uuid() AS id')).id);
}

// Finishes the taps of an earlier run of the app, without a location: where
// the phone is now says nothing about where it was then. Taps still waiting
// for their location in this run are left alone. Their extras say the app was
// closed during the wait (reason 'other').
export async function finishLeftoverTaps(): Promise<void> {
  const taps = await db.getAll<{ id: string }>('SELECT id FROM pending_events');
  const left = taps.filter(({ id }) => !waitingTaps.has(id));
  if (left.length === 0) return;
  const extras = extrasMetadata(await installId(), eventExtras(null, 'app_closed'));
  for (const { id } of left) {
    if (!waitingTaps.has(id)) await finishTap([id], null, extras);
  }
}

async function pendingTapCount(): Promise<number> {
  const row = await db.get<{ n: number }>('SELECT count(*) AS n FROM pending_events');
  return row.n;
}

// --- Task answers and visit notes (Task 18c) --------------------------------
//
// Each is saved once and never changed; a change is a new record that
// corrects the old one (`corrects`). PowerSync queues them for upload in the
// order they were saved, check-ins included, so an original always goes
// before its correction. See mobile/docs/tasks-and-notes.md.

// Saves one answer and returns its id. reason: only for 'not_done'.
export async function saveAnswer(input: {
  agencyId: string;
  membershipId: string;
  visitId: string;
  visitTaskId: string;
  outcome: 'done' | 'not_done';
  reason: string | null;
  corrects: string | null;
  answeredAt: number;
}): Promise<string> {
  return saveThroughGate(() =>
    db.writeTransaction(async (tx) => {
      const { id } = await tx.get<{ id: string }>('SELECT uuid() AS id');
      await tx.execute(
        `INSERT INTO visit_task_results
           (id, agency_id, visit_id, visit_task_id, membership_id, outcome, reason, corrects,
            occurred_at)
         VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)`,
        [
          id,
          input.agencyId,
          input.visitId,
          input.visitTaskId,
          input.membershipId,
          input.outcome,
          input.outcome === 'not_done' ? input.reason : null,
          input.corrects,
          new Date(input.answeredAt).toISOString(),
        ],
      );
      return id;
    }),
  );
}

// Saves one note and returns its id. The box's draft is deleted in the same
// step: the draft and the note never both exist, and neither is ever lost.
// draftId: the draft row the box itself wrote or restored; a newer draft of
// the same visit opened again is left alone; null deletes nothing
// (CodeRabbit, 2026-12-24).
// body: already checked and trimmed (note-rules.ts).
export async function saveVisitNote(input: {
  userId: string;
  agencyId: string;
  membershipId: string;
  visitId: string;
  body: string;
  corrects: string | null;
  writtenAt: number;
  draftId: string | null;
}): Promise<string> {
  return saveThroughGate(() =>
    db.writeTransaction(async (tx) => {
      const { id } = await tx.get<{ id: string }>('SELECT uuid() AS id');
      await tx.execute(
        `INSERT INTO visit_notes
           (id, agency_id, visit_id, membership_id, body, corrects, occurred_at)
         VALUES (?, ?, ?, ?, ?, ?, ?)`,
        [
          id,
          input.agencyId,
          input.visitId,
          input.membershipId,
          input.body,
          input.corrects,
          new Date(input.writtenAt).toISOString(),
        ],
      );
      if (input.draftId !== null) {
        await tx.execute('DELETE FROM note_drafts WHERE id = ? AND user_id = ?', [
          input.draftId,
          input.userId,
        ]);
      }
      return id;
    }),
  );
}

// --- Drafts of notes (Task 18c, G1 condition C3) -----------------------------
// What is being typed, saved as it is typed. One per user and visit.

// Replaces the user's draft for this visit. Empty words remove it.
// Returns the id of the row written, or null when none was (empty words, or
// skipped). Each save writes a new id, so a box deletes only its own row.
// Skipped only once the user chose "Delete and sign out": their drafts go
// anyway. When the app signs someone out, the last save still lands (drafts
// are kept hidden for that user), and closing the gate waits for a save
// already under way (CodeRabbit, 2026-12-24). Skipped too once the clearing
// has counted what it keeps (draftsSealed).
export async function saveDraft(input: {
  userId: string;
  visitId: string;
  corrects: string | null;
  body: string;
}): Promise<string | null> {
  if (signOutChosen || draftsSealed) return null;
  return countSave(() =>
    db.writeTransaction(async (tx) => {
      await tx.execute('DELETE FROM note_drafts WHERE user_id = ? AND visit_id = ?', [
        input.userId,
        input.visitId,
      ]);
      if (input.body === '') return null;
      const { id } = await tx.get<{ id: string }>('SELECT uuid() AS id');
      await tx.execute(
        `INSERT INTO note_drafts (id, user_id, visit_id, corrects, body, updated_at)
         VALUES (?, ?, ?, ?, ?, ?)`,
        [id, input.userId, input.visitId, input.corrects, input.body, new Date().toISOString()],
      );
      return id;
    }),
  );
}

// "Delete this unsaved note?" answered yes. Deletes only the draft row the
// box itself wrote or restored (draftId), never a newer one written by the
// same visit opened again; null deletes nothing (CodeRabbit, 2026-12-24).
export async function deleteDraft(input: {
  userId: string;
  draftId: string | null;
}): Promise<void> {
  if (input.draftId === null) return;
  await db.execute('DELETE FROM note_drafts WHERE id = ? AND user_id = ?', [
    input.draftId,
    input.userId,
  ]);
}

// How many drafts are on this phone, any user's.
export async function draftCount(): Promise<number> {
  const row = await db.get<{ n: number }>('SELECT count(*) AS n FROM note_drafts');
  return row.n;
}

// --- Last seen near the client (Task 17) ------------------------------------
// A time only, on this phone only. Nothing uploads it (Phase 2 will use it).

export async function saveLastSeenNear(input: {
  visitId: string;
  userId: string;
  seenAt: number;
}): Promise<void> {
  if (gateClosed) return;
  await db.writeTransaction(async (tx) => {
    await tx.execute('DELETE FROM last_seen_near WHERE id = ?', [input.visitId]);
    await tx.execute('INSERT INTO last_seen_near (id, user_id, seen_at) VALUES (?, ?, ?)', [
      input.visitId,
      input.userId,
      new Date(input.seenAt).toISOString(),
    ]);
  });
}

// Removes the marks of visits that have left the list.
export async function keepLastSeenNearFor(visitIds: readonly string[]): Promise<void> {
  await db.execute(
    'DELETE FROM last_seen_near WHERE id NOT IN (SELECT value FROM json_each(?))',
    [JSON.stringify(visitIds)],
  );
}

// Closes the gate and lets saves in progress finish. Count after this.
async function closeGate(): Promise<void> {
  gateClosed = true;
  await waitForSavesInProgress();
}

// --- Sync -------------------------------------------------------------------

// 'on' from startSync() until sync is stopped, the user's sign-out goes ahead
// or the phone is cleared. 'starting': startSync() is still at work.
let sync: 'off' | 'starting' | 'on' = 'off';

// Connect after sign-in (or at start-up when a saved session exists).
// From then on PowerSync downloads and uploads by itself, and reconnects
// after the phone comes back online. Opens the save gate for this user.
// Only call it once it is known who the user is (identity.ts).
//
// It does not wait for the connection: with a weak signal that can take long,
// and the app must open at once (Task 14b). The sync status shows how it goes.
//
// WebSocket, not the default HTTP stream (decided 2026-12-12): on the demo
// phone (Samsung S9, Android 10) the HTTP sync stream never got an answer
// (timed out after 30 s; nothing reached PowerSync's logs) while the
// phone's browser reached the same server. WebSocket worked first time.
// Re-check HTTP on newer phones before the real app.
export async function startSync(): Promise<void> {
  sync = 'starting';
  gateClosed = false;
  signOutChosen = false;
  draftsSealed = false;
  // Never in the way of syncing: tried again at the next start.
  await finishLeftoverTaps().catch(() => {});
  // Stopped meanwhile, or another startSync() has connected already.
  if (sync !== 'starting') return;
  sync = 'on';
  connect();
}

// Connect again now, instead of at PowerSync's next try: Supabase answers again
// (connection-keeper.ts, Task 14b). Changes nothing else: not the save gate,
// not the sign-out choice, not the drafts.
//
// Does nothing unless startSync() has run and sync was not stopped since.
// Before that, the phone can still hold the previous carer's data.
// Does nothing either while sync is connected or connecting, or while a record
// is being sent: connecting again ends the old connection first, and that
// waits for the record. PowerSync's own next try, 5 seconds later, does it then.
export function reconnectSync(): void {
  if (sync !== 'on') return;
  const { connected, connecting, dataFlowStatus } = db.currentStatus;
  if (connected || connecting || dataFlowStatus.uploading) return;
  connect();
}

function connect(): void {
  connector.allowUploads();
  db.connect(connector, { connectionMethod: SyncStreamConnectionMethod.WEB_SOCKET }).catch(() => {
    // Not an outage: PowerSync tries those again by itself. reconnectSync()
    // and the next startSync() try again.
  });
}

// Before every disconnect: that waits for the upload, so the upload stops
// first. What was not finished stays in the queue.
function switchSyncOff(): void {
  sync = 'off';
  connector.stopUploads();
}

// Stop syncing. Keeps all local data, including waiting notes.
export async function stopSync(): Promise<void> {
  switchSyncOff();
  await db.disconnect();
}

// --- The upload queue -------------------------------------------------------

// How many records are still waiting to upload. The taps are counted first: one
// that becomes an event in between is then counted twice, never missed.
export async function waitingUploadCount(): Promise<number> {
  const taps = await pendingTapCount();
  const stats = await db.getUploadQueueStats();
  return taps + stats.count;
}

// The ids of the notes still in PowerSync's upload queue, and of the
// rejected ones. ONE query on purpose: a refused note is copied to held_notes
// before it leaves the queue, so it is always in at least one of the two and
// can never look uploaded. ps_crud is PowerSync's own queue table; only this
// file reads it.
export async function unfiledNoteIds(): Promise<{ queued: Set<string>; rejected: Set<string> }> {
  const rows = await db.getAll<{ id: string | null; rejected: number }>(
    `SELECT json_extract(data, '$.id') AS id, 0 AS rejected
       FROM ps_crud WHERE json_extract(data, '$.type') = 'sync_probe'
     UNION ALL
     SELECT id, 1 AS rejected FROM held_notes`,
  );
  return splitIds(rows);
}

// The same for check-ins and check-outs. A tap still waiting for its location
// counts as queued.
export async function unfiledEventIds(): Promise<{ queued: Set<string>; rejected: Set<string> }> {
  const rows = await db.getAll<{ id: string | null; rejected: number }>(
    `SELECT id, 0 AS rejected FROM pending_events
     UNION ALL
     SELECT json_extract(data, '$.id') AS id, 0 AS rejected
       FROM ps_crud WHERE json_extract(data, '$.type') = 'visit_events'
     UNION ALL
     SELECT id, 1 AS rejected FROM held_events`,
  );
  return splitIds(rows);
}

// The same for task answers or visit notes (Task 18c).
const RECORD_TABLES = {
  visit_task_results: 'held_task_results',
  visit_notes: 'held_visit_notes',
} as const;

export async function unfiledRecordIds(
  kind: keyof typeof RECORD_TABLES,
): Promise<{ queued: Set<string>; rejected: Set<string> }> {
  const rows = await db.getAll<{ id: string | null; rejected: number }>(
    `SELECT json_extract(data, '$.id') AS id, 0 AS rejected
       FROM ps_crud WHERE json_extract(data, '$.type') = ?
     UNION ALL
     SELECT id, 1 AS rejected FROM ${RECORD_TABLES[kind]}`,
    [kind],
  );
  return splitIds(rows);
}

function splitIds(rows: { id: string | null; rejected: number }[]): {
  queued: Set<string>;
  rejected: Set<string>;
} {
  const queued = new Set<string>();
  const rejected = new Set<string>();
  for (const row of rows) {
    if (row.id) (row.rejected ? rejected : queued).add(row.id);
  }
  return { queued, rejected };
}

// The longest the app waits for sendWaitingRecords() (the owner's decision,
// 2026-12-16). React Native sets no network time limit of its own.
const SEND_LIMIT_MS = 30_000;

// Sends the waiting records once, without starting sync (Task 13b). For a
// deactivated user who opens the app again with unsent records: the server's
// upload doors still take them and holds them for a decision. Throws when
// something could not be sent in time; those notes stay in the queue.
// After the limit the request in progress is cancelled, and this returns
// only once the upload has stopped. If the server already had that note,
// sending it again later is harmless.
// Only call it while sync is not running.
export async function sendWaitingRecords(): Promise<void> {
  await finishLeftoverTaps();
  if ((await waitingUploadCount()) === 0) return;
  const limit = new AbortController();
  const timer = setTimeout(() => limit.abort(), SEND_LIMIT_MS);
  try {
    await connector.uploadData(db, limit.signal);
  } finally {
    clearTimeout(timer);
  }
}

// --- Rejected records ----------------------------------------------------------

// How many rejected records the server does not have.
async function notSentCount(): Promise<number> {
  const row = await db.get<{ n: number }>(
    `SELECT (SELECT count(*) FROM held_notes WHERE state = 'not_sent')
          + (SELECT count(*) FROM held_events WHERE state = 'not_sent')
          + (SELECT count(*) FROM held_task_results WHERE state = 'not_sent')
          + (SELECT count(*) FROM held_visit_notes WHERE state = 'not_sent') AS n`,
  );
  return row.n;
}

// How many records exist only on this phone: waiting to upload, or not sent.
// The queue is counted first: one moving from one to the other is then
// counted twice, never missed.
export async function onlyOnPhoneCount(): Promise<number> {
  return (await waitingUploadCount()) + (await notSentCount());
}

// Whose records and drafts are these? For when the copy of the identity is
// damaged (identity.ts). ONE query, for the same reason as above. A record
// without a clear owner counts as someone else's.
export async function whoseRecords(person: {
  userId: string;
  membershipId: string;
}): Promise<'theirs' | 'someone_elses' | 'none'> {
  const row = await db.get<{ theirs: number; everyones: number }>(
    `SELECT coalesce(sum(owner IS wanted), 0) AS theirs, count(*) AS everyones FROM (
       SELECT json_extract(data, '$.data.membership_id') AS owner, ?1 AS wanted FROM ps_crud
       UNION ALL SELECT user_id, ?2 FROM pending_events
       UNION ALL SELECT user_id, ?2 FROM held_notes
       UNION ALL SELECT user_id, ?2 FROM held_events
       UNION ALL SELECT user_id, ?2 FROM held_task_results
       UNION ALL SELECT user_id, ?2 FROM held_visit_notes
       UNION ALL SELECT user_id, ?2 FROM note_drafts
     )`,
    [person.membershipId, person.userId],
  );
  if (row.everyones === 0) return 'none';
  return row.theirs === row.everyones ? 'theirs' : 'someone_elses';
}

// When someone accepts a held record, the server's copy arrives through sync
// with the same id (and created_at or received_at, which only the server
// sets). The rejected copy is then no longer needed.
export async function removeAcceptedCopies(): Promise<void> {
  await db.execute(
    'DELETE FROM held_notes WHERE id IN (SELECT id FROM sync_probe WHERE created_at IS NOT NULL)',
  );
  await db.execute(
    'DELETE FROM held_events WHERE id IN (SELECT id FROM visit_events WHERE received_at IS NOT NULL)',
  );
  await db.execute(
    `DELETE FROM held_task_results
      WHERE id IN (SELECT id FROM visit_task_results WHERE received_at IS NOT NULL)`,
  );
  await db.execute(
    `DELETE FROM held_visit_notes
      WHERE id IN (SELECT id FROM visit_notes WHERE received_at IS NOT NULL)`,
  );
}

// --- Sign-out and clearing ----------------------------------------------------

// Call before signing out. Returns how many things stop it: records that exist
// only on this phone, and (unless discardDrafts) drafts of notes. If any do,
// the gate opens again (sign-out must not go ahead); if none, it stays closed
// until the next startSync().
// discardDrafts: the user chose "Delete and sign out" (Task 18c). The drafts
// are then removed with everything else when the phone is cleared.
export async function prepareSignOut(
  options: { discardDrafts?: boolean } = {},
): Promise<number> {
  await closeGate();
  const waiting = await onlyOnPhoneCount();
  const drafts = options.discardDrafts ? 0 : await draftCount();
  const blocking = waiting + drafts;
  if (blocking > 0) {
    gateClosed = false;
  } else {
    signOutChosen = true;
    sync = 'off'; // Nothing may connect again during the sign-out.
  }
  return blocking;
}

// Did the user tap Sign out (true), or did the app sign them out (false)?
export function wasSignOutChosen(): boolean {
  return signOutChosen;
}

export class RecordsWaitingError extends Error {
  constructor(count: number) {
    super(`${count} record(s) exist only on this phone, so it cannot be cleared.`);
    this.name = 'RecordsWaitingError';
  }
}

// Disconnect and delete the local rows, so the next user starts empty.
// The gate stays closed either way: this only runs when nobody is signed in,
// and startSync() reopens it.
//
// keepHeld: true keeps every rejected record, 'not_sent' ones included, and
// every draft of a note, so the same user still sees them after signing in
// again; the synced data is cleared. Returns true when some were kept (then
// a different user's sign-in clears them first: identity.ts). The "last seen near" times are
// cleared every time.
//
// Refuses, and clears nothing, when a record would be lost: while any waits in
// the upload queue, or (keepHeld: false) while any was not sent.
export async function clearLocalData({ keepHeld }: { keepHeld: boolean }): Promise<boolean> {
  switchSyncOff();
  await closeGate();
  // First, even when the rest must stay: these times are never the only copy
  // of anything (CodeRabbit, 2026-12-21).
  await db.execute('DELETE FROM last_seen_near');
  const wouldBeLost = keepHeld ? await waitingUploadCount() : await onlyOnPhoneCount();
  if (wouldBeLost > 0) throw new RecordsWaitingError(wouldBeLost);
  // clearLocal: false leaves the tables that are only on this phone alone.
  await db.disconnectAndClear({ clearLocal: !keepHeld });
  // Draft writes the note box queued before this point land first.
  await Promise.allSettled([...pendingDraftWrites]);
  // No draft may land after the count below: seal, then let a draft save
  // already under way finish, so it is counted.
  draftsSealed = true;
  await waitForSavesInProgress();
  const row = await db.get<{ n: number }>(
    `SELECT (SELECT count(*) FROM held_notes) + (SELECT count(*) FROM held_events)
          + (SELECT count(*) FROM held_task_results) + (SELECT count(*) FROM held_visit_notes)
          + (SELECT count(*) FROM note_drafts) AS n`,
  );
  return row.n > 0;
}
