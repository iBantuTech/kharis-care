// ===========================================================================
// UPLOADING (Task 13b; the owner's rule, 2026-12-14): a record a carer made
// is never dropped, and a refused record never looks uploaded.
//
// Two kinds of record, each with its own upload door on the server: notes
// (submit_probe_note) and, since Task 17, check-ins and check-outs
// (submit_visit_event). What an answer means is decided in upload-result.ts.
// Then, for each result:
//
// - done: the record is filed. Finished.
// - retry: throw, so PowerSync keeps the queue and sends again after a wait.
// - held, not_sent: save a copy in held_notes or held_events (this phone
//   only) FIRST, then let the record leave the queue. If the app dies in
//   between, it is sent again and the copy is simply written again.
//
// Never log a token, a session, a server message, a note's text, a visit or
// a location here: the result, the error code, the HTTP status and the error
// type only. See mobile/docs/held-notes.md and mobile/docs/visit-screens.md.
// ===========================================================================

import {
  type CommonPowerSyncDatabase,
  type CrudEntry,
  type PowerSyncBackendConnector,
  type PowerSyncCredentials,
  UpdateType,
} from '@powersync/react-native';

import { reportRejectedNote, reportRejectedVisitEvent } from '@/lib/sentry';
import { supabase } from '@/lib/supabase';

import { classifyUpload, type HeldReason } from './upload-result';

function readPowerSyncUrl(): string {
  const url = process.env.EXPO_PUBLIC_POWERSYNC_URL;
  if (!url) {
    // Names the missing variable only, never a value.
    throw new Error('Missing EXPO_PUBLIC_POWERSYNC_URL. Add it to mobile/.env.local and restart Metro.');
  }
  if (!url.startsWith('https://')) {
    // It must be the PowerSync instance URL, not the database host.
    throw new Error(
      'EXPO_PUBLIC_POWERSYNC_URL must be the PowerSync instance URL and start with https://. ' +
        'Fix it in mobile/.env.local and restart Metro.',
    );
  }
  return url;
}

// Safe words for a log line. A failed request has no code, and its message
// starts with the error type ("TypeError: ..."): only that word is kept.
function describeProblem(
  error: { name?: string; code?: string; message?: string } | null,
  status: number | undefined,
): string {
  const type = /^[A-Za-z]{0,40}Error\b/.exec(error?.message ?? '')?.[0] ?? error?.name ?? 'none';
  return `code ${error?.code || 'none'}, HTTP ${status ?? 'none'}, type ${type}`;
}

// --- Development-only test helper (Task 10, T2a) -------------------------
// The "lost answer" switch. It is used up by the FIRST batch uploaded after
// it is turned on, whatever happens, so it can never carry over to a later
// note. If all of that batch's notes were stored by the server, the batch
// is kept in PowerSync's queue as if the answer never arrived, so it is
// sent again; the repeat must come back as "duplicate" and count as done
// (state "used"). If the upload was not a new store (a note already on the
// server, or a rejected note), nothing is simulated (state "skipped"); this says
// nothing about whether the note exists, and the Metro lines show which
// case it was. States: off, on, used, skipped.
// The dev panel arms it only while nothing is waiting to upload, and
// cancels it when it closes (sign-out). Has no effect in a production
// build: __DEV__ is false there and the bundler removes the code.
export type DevLostAnswerState = 'off' | 'on' | 'used' | 'skipped';

let devLostAnswer: DevLostAnswerState = 'off';
const devLostAnswerListeners = new Set<(state: DevLostAnswerState) => void>();

function setDevLostAnswer(next: DevLostAnswerState): void {
  devLostAnswer = next;
  devLostAnswerListeners.forEach((listener) => listener(next));
}

export function devArmLostAnswer(): void {
  if (__DEV__) setDevLostAnswer('on');
}

export function devCancelLostAnswer(): void {
  if (__DEV__ && devLostAnswer !== 'off') setDevLostAnswer('off');
}

// Calls the listener now and on every change; returns the "stop" function.
export function devWatchLostAnswer(listener: (state: DevLostAnswerState) => void): () => void {
  if (!__DEV__) return () => {};
  devLostAnswerListeners.add(listener);
  listener(devLostAnswer);
  return () => {
    devLostAnswerListeners.delete(listener);
  };
}

// Waits for the work, but no longer than the signal allows. Needed because
// waiting for a new sign-in token cannot be cancelled. A request that gets
// its token later is not sent: its signal is already aborted.
async function untilAborted<T>(work: PromiseLike<T>, signal?: AbortSignal): Promise<T> {
  if (!signal) return work;
  let stop = () => {};
  const aborted = new Promise<never>((_, reject) => {
    stop = () => reject(new Error('upload stopped: time limit'));
    if (signal.aborted) stop();
    else signal.addEventListener('abort', stop);
  });
  try {
    return await Promise.race([work, aborted]);
  } finally {
    signal.removeEventListener('abort', stop);
  }
}

// Saves the phone's own copy of a rejected note. Replaces an earlier copy
// (the note was sent again).
async function keepRejectedNote(
  database: CommonPowerSyncDatabase,
  userId: string,
  entry: CrudEntry,
  state: 'held' | 'not_sent',
  reason: HeldReason | 'not_sent',
): Promise<void> {
  await database.writeTransaction(async (tx) => {
    await tx.execute('DELETE FROM held_notes WHERE id = ?', [entry.id]);
    await tx.execute(
      `INSERT INTO held_notes
         (id, user_id, note, corrects, device_created_at, state, reason_code, updated_at)
       VALUES (?, ?, ?, ?, ?, ?, ?, ?)`,
      [
        entry.id,
        userId,
        entry.opData?.note ?? null,
        entry.opData?.corrects ?? null,
        entry.opData?.device_created_at ?? null,
        state,
        reason,
        new Date().toISOString(),
      ],
    );
  });
}

// Saves the phone's own copy of a rejected check-in or check-out. The
// location is kept only when the server does not have the event: then this
// phone has the only copy.
async function keepRejectedEvent(
  database: CommonPowerSyncDatabase,
  userId: string,
  entry: CrudEntry,
  state: 'held' | 'not_sent',
  reason: HeldReason | 'not_sent',
): Promise<void> {
  const data = entry.opData ?? {};
  const location = state === 'not_sent' ? data : {};
  await database.writeTransaction(async (tx) => {
    await tx.execute('DELETE FROM held_events WHERE id = ?', [entry.id]);
    await tx.execute(
      `INSERT INTO held_events
         (id, user_id, agency_id, membership_id, visit_id, kind, occurred_at,
          latitude, longitude, accuracy_m, location_unavailable,
          state, reason_code, updated_at)
       VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`,
      [
        entry.id,
        userId,
        data.agency_id ?? null,
        data.membership_id ?? null,
        data.visit_id ?? null,
        data.kind ?? null,
        data.occurred_at ?? null,
        location.latitude ?? null,
        location.longitude ?? null,
        location.accuracy_m ?? null,
        location.location_unavailable ?? null,
        state,
        reason,
        new Date().toISOString(),
      ],
    );
  });
}

// --- The two kinds of record ----------------------------------------------

type RecordKind = {
  // Sends one record through its upload door.
  send: (entry: CrudEntry) => ReturnType<typeof supabase.rpc>;
  // Keeps this phone's copy of a rejected one.
  keepRejected: typeof keepRejectedNote;
  // Tells us about the two reasons that need a look. Ids only.
  report: typeof reportRejectedNote;
};

const RECORD_KINDS: Record<string, RecordKind | undefined> = {
  sync_probe: {
    // created_at is not sent: the server sets it.
    send: (entry) =>
      supabase.rpc('submit_probe_note', {
        p_id: entry.id,
        p_agency_id: entry.opData?.agency_id ?? null,
        p_membership_id: entry.opData?.membership_id ?? null,
        p_note: entry.opData?.note ?? null,
        p_corrects: entry.opData?.corrects ?? null,
        p_device_created_at: entry.opData?.device_created_at ?? null,
      }),
    keepRejected: keepRejectedNote,
    report: reportRejectedNote,
  },
  visit_events: {
    // received_at and late_entry are not sent: the server sets them. The
    // numbers travel as text, exactly as saved; Postgres reads them.
    send: (entry) =>
      supabase.rpc('submit_visit_event', {
        p_id: entry.id,
        p_agency_id: entry.opData?.agency_id ?? null,
        p_membership_id: entry.opData?.membership_id ?? null,
        p_visit_id: entry.opData?.visit_id ?? null,
        p_kind: entry.opData?.kind ?? null,
        p_occurred_at: entry.opData?.occurred_at ?? null,
        p_latitude: entry.opData?.latitude ?? null,
        p_longitude: entry.opData?.longitude ?? null,
        p_accuracy_m: entry.opData?.accuracy_m ?? null,
        // Saved on the phone as 0 or 1.
        p_location_unavailable: Number(entry.opData?.location_unavailable) === 1,
      }),
    keepRejected: keepRejectedEvent,
    report: reportRejectedVisitEvent,
  },
};

// What happened to one record: stored now, already on the server, or rejected
// with a copy kept on this phone. Problems worth a retry throw instead.
type UploadOutcome = 'stored' | 'duplicate' | 'rejected';

async function uploadEntry(
  database: CommonPowerSyncDatabase,
  entry: CrudEntry,
  signal?: AbortSignal,
): Promise<UploadOutcome> {
  const kind = RECORD_KINDS[entry.table];
  if (!kind || entry.op !== UpdateType.PUT) {
    // Cannot happen: the app only ever adds records of these two kinds. Not a
    // record, so there is nothing to keep; skipped so it cannot block the queue.
    console.warn(`${entry.table} upload: skipped an entry that is not a new record`);
    return 'rejected';
  }

  // Whose record it is, for the rejected copy. Read before sending, so a
  // refused record can always be kept.
  const { data: auth } = await untilAborted(supabase.auth.getSession(), signal);
  const userId = auth.session?.user.id;
  if (!userId) throw new Error(`${entry.table} upload will retry: no session`);

  const request = kind.send(entry);
  // Cancelled at the time limit: this throws, and the record stays queued.
  const response = await untilAborted(signal ? request.abortSignal(signal) : request, signal);
  const result = classifyUpload(response);
  const problem = describeProblem(response.error, response.status);

  if (result.kind === 'done') {
    if (__DEV__ && result.outcome === 'duplicate') {
      console.log(`DEV ${entry.table}: duplicate, already on the server, counted as done`);
    }
    return result.outcome;
  }
  if (result.kind === 'retry') {
    // Thrown errors make PowerSync retry; the queue is kept.
    throw new Error(`${entry.table} upload will retry: ${problem}`);
  }

  // Rejected: the copy first. If saving it fails, this throws and the record
  // stays in the queue.
  const reason = result.kind === 'held' ? result.reason : 'not_sent';
  await kind.keepRejected(database, userId, entry, result.kind, reason);
  console.warn(
    `${entry.table} upload: ${result.kind}, reason ${reason}${result.known ? '' : ' (not recognised)'}, ${problem}`,
  );
  // Every time, also when the copy was already there: the app may have died
  // before it could report. A repeat only adds an event to the same issue.
  if (reason === 'invalid_record' || reason === 'not_sent') {
    kind.report(reason, { userId, agencyId: entry.opData?.agency_id });
  }
  return 'rejected';
}

export class SupabaseConnector implements PowerSyncBackendConnector {
  async fetchCredentials(): Promise<PowerSyncCredentials | null> {
    const { data, error } = await supabase.auth.getSession();
    if (error) {
      // Temporary (for example offline): PowerSync tries again later.
      throw new Error(`Could not read the session: ${describeProblem(error, error.status)}`);
    }
    const session = data.session;
    if (!session) return null; // Not signed in: nothing syncs.

    return {
      endpoint: readPowerSyncUrl(),
      token: session.access_token,
      expiresAt: session.expires_at ? new Date(session.expires_at * 1000) : undefined,
    };
  }

  // PowerSync calls this without a signal. sendWaitingRecords() passes one, to
  // stop after its time limit; records not sent by then stay in the queue.
  async uploadData(database: CommonPowerSyncDatabase, signal?: AbortSignal): Promise<void> {
    let transaction = await database.getNextCrudTransaction();
    while (transaction) {
      let allStored = true;
      for (const entry of transaction.crud) {
        // Throws on a temporary problem: the whole transaction stays queued
        // and is retried. Entries that already got through come back as
        // "duplicate" or "already_held" on the retry, so nothing doubles.
        if (signal?.aborted) throw new Error('upload stopped: time limit');
        const outcome = await uploadEntry(database, entry, signal);
        if (outcome !== 'stored') allStored = false;
      }
      if (__DEV__ && devLostAnswer === 'on') {
        if (allStored) {
          setDevLostAnswer('used');
          console.log(
            'DEV sync_probe: batch stored by the server; pretending the answer was lost, so it stays queued',
          );
          throw new Error('DEV: simulated lost answer');
        }
        setDevLostAnswer('skipped');
        console.log(
          'DEV sync_probe: upload was not a new store (already on the server, or rejected); nothing simulated; lost-answer switch turned off',
        );
      }
      await transaction.complete();
      transaction = await database.getNextCrudTransaction();
    }
  }
}
