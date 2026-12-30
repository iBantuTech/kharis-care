// ===========================================================================
// UPLOADING (Task 13b; the owner's rule, 2026-12-14): a record a carer made
// is never dropped, and a refused record never looks uploaded.
//
// Four kinds of record, each with its own upload door on the server: probe
// notes (submit_probe_note), check-ins and check-outs (submit_visit_event,
// Task 17), task answers (submit_task_result) and visit notes
// (submit_visit_note, both Task 18c). What an answer means is decided in
// upload-result.ts. They are sent one at a time, in the order they were
// saved, so an original always reaches the server before its correction.
// Then, for each result:
//
// - done: the record is filed. Finished.
// - retry: throw, so PowerSync keeps the queue and sends again after a wait.
// - held, not_sent: save a copy in held_notes, held_events, held_task_results
//   or held_visit_notes (this phone only) FIRST, then let the record leave
//   the queue. If the app dies in
//   between, it is sent again and the copy is simply written again.
//
// Before each record the connection keeper is asked whether the session may be
// asked for now, and each record gets 30 seconds (Task 14b). "Not now" and "too
// long" are temporary problems: the record stays in the queue, never refused.
//
// Never log a token, a session, a server message, a note's text, a task's
// label, a visit or a location here: the result, the error code, the HTTP status and the error
// type only. See mobile/docs/held-notes.md and mobile/docs/visit-screens.md.
// ===========================================================================

import {
  type CommonPowerSyncDatabase,
  type CrudEntry,
  type PowerSyncBackendConnector,
  type PowerSyncCredentials,
  UpdateType,
} from '@powersync/react-native';

import {
  reportRejectedNote,
  reportRejectedTaskAnswer,
  reportRejectedVisitEvent,
  reportRejectedVisitNote,
} from '@/lib/sentry';
import { supabase } from '@/lib/supabase';
import { readExtras } from '@/lib/visits/location-reason';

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

// --- The session, and the time limit (Task 14b) ------------------------------

// The longest one record may take, its session included. Without a limit, a
// request cut off by a lost signal would hold up every record behind it, and
// sign-out too: PowerSync waits for the upload before it disconnects.
const LIMIT_MS = 30_000;

// May the session be asked for now? connection.ts gives the real question.
// Until then: not now.
let maySessionBeAsked: () => Promise<boolean> = async () => false;

export function setSessionQuestion(question: () => Promise<boolean>): void {
  maySessionBeAsked = question;
}

// Throws when it is not the time to ask: PowerSync then tries again later.
async function askForSession(signal: AbortSignal) {
  if (!(await untilAborted(maySessionBeAsked(), signal))) {
    throw new Error('Not now: the sign-in must be renewed first');
  }
  return untilAborted(supabase.auth.getSession(), signal);
}

// Runs the work with its own signal, which stops after LIMIT_MS or as soon as
// the caller's own signal does.
async function withLimit<T>(
  work: (signal: AbortSignal) => Promise<T>,
  callersSignal?: AbortSignal,
): Promise<T> {
  const limit = new AbortController();
  const stop = () => limit.abort();
  const timer = setTimeout(stop, LIMIT_MS);
  if (callersSignal?.aborted) stop();
  else callersSignal?.addEventListener('abort', stop);
  try {
    return await work(limit.signal);
  } finally {
    clearTimeout(timer);
    callersSignal?.removeEventListener('abort', stop);
  }
}

// Waits for the work, but no longer than the signal allows. Needed because
// waiting for a new sign-in token cannot be cancelled. A request that gets
// its token later is not sent: its signal is already aborted.
async function untilAborted<T>(work: PromiseLike<T>, signal: AbortSignal): Promise<T> {
  let stop = () => {};
  const aborted = new Promise<never>((_, reject) => {
    stop = () => reject(new Error('Stopped: time limit, or sync is stopping'));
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

// Saves the phone's own copy of a rejected task answer (Task 18c). Codes and
// ids only: an answer holds no words.
async function keepRejectedTaskResult(
  database: CommonPowerSyncDatabase,
  userId: string,
  entry: CrudEntry,
  state: 'held' | 'not_sent',
  reason: HeldReason | 'not_sent',
): Promise<void> {
  const data = entry.opData ?? {};
  await database.writeTransaction(async (tx) => {
    await tx.execute('DELETE FROM held_task_results WHERE id = ?', [entry.id]);
    await tx.execute(
      `INSERT INTO held_task_results
         (id, user_id, agency_id, membership_id, visit_id, visit_task_id, outcome, reason,
          corrects, occurred_at, state, reason_code, updated_at)
       VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`,
      [
        entry.id,
        userId,
        data.agency_id ?? null,
        data.membership_id ?? null,
        data.visit_id ?? null,
        data.visit_task_id ?? null,
        data.outcome ?? null,
        data.reason ?? null,
        data.corrects ?? null,
        data.occurred_at ?? null,
        state,
        reason,
        new Date().toISOString(),
      ],
    );
  });
}

// Saves the phone's own copy of a rejected visit note (Task 18c), with its
// words: the carer must see what was rejected, and the server may hold it
// without them.
async function keepRejectedVisitNote(
  database: CommonPowerSyncDatabase,
  userId: string,
  entry: CrudEntry,
  state: 'held' | 'not_sent',
  reason: HeldReason | 'not_sent',
): Promise<void> {
  const data = entry.opData ?? {};
  await database.writeTransaction(async (tx) => {
    await tx.execute('DELETE FROM held_visit_notes WHERE id = ?', [entry.id]);
    await tx.execute(
      `INSERT INTO held_visit_notes
         (id, user_id, agency_id, membership_id, visit_id, body, corrects, occurred_at,
          state, reason_code, updated_at)
       VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`,
      [
        entry.id,
        userId,
        data.agency_id ?? null,
        data.membership_id ?? null,
        data.visit_id ?? null,
        data.body ?? null,
        data.corrects ?? null,
        data.occurred_at ?? null,
        state,
        reason,
        new Date().toISOString(),
      ],
    );
  });
}

// --- The four kinds of record ---------------------------------------------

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
    // The three extras (Task 18c) ride as metadata; missing or broken ones are
    // sent empty and never stop the event.
    send: (entry) => {
      const extras = readExtras(entry.metadata);
      return supabase.rpc('submit_visit_event', {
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
        p_device_id: extras.device_id,
        p_location_reason: extras.location_reason,
        p_is_mock: extras.is_mock,
      });
    },
    keepRejected: keepRejectedEvent,
    report: reportRejectedVisitEvent,
  },
  visit_task_results: {
    // backend/docs/care-tasks.md: the nine values. received_at and late_entry
    // are set by the server.
    send: (entry) =>
      supabase.rpc('submit_task_result', {
        p_id: entry.id,
        p_agency_id: entry.opData?.agency_id ?? null,
        p_membership_id: entry.opData?.membership_id ?? null,
        p_visit_id: entry.opData?.visit_id ?? null,
        p_visit_task_id: entry.opData?.visit_task_id ?? null,
        p_outcome: entry.opData?.outcome ?? null,
        p_reason: entry.opData?.reason ?? null,
        p_corrects: entry.opData?.corrects ?? null,
        p_occurred_at: entry.opData?.occurred_at ?? null,
      }),
    keepRejected: keepRejectedTaskResult,
    report: reportRejectedTaskAnswer,
  },
  visit_notes: {
    // backend/docs/visit-notes.md: the seven values.
    send: (entry) =>
      supabase.rpc('submit_visit_note', {
        p_id: entry.id,
        p_agency_id: entry.opData?.agency_id ?? null,
        p_membership_id: entry.opData?.membership_id ?? null,
        p_visit_id: entry.opData?.visit_id ?? null,
        p_body: entry.opData?.body ?? null,
        p_corrects: entry.opData?.corrects ?? null,
        p_occurred_at: entry.opData?.occurred_at ?? null,
      }),
    keepRejected: keepRejectedVisitNote,
    report: reportRejectedVisitNote,
  },
};

// What happened to one record: stored now, already on the server, or rejected
// with a copy kept on this phone. Problems worth a retry throw instead.
type UploadOutcome = 'stored' | 'duplicate' | 'rejected';

async function uploadEntry(
  database: CommonPowerSyncDatabase,
  entry: CrudEntry,
  signal: AbortSignal,
): Promise<UploadOutcome> {
  const kind = RECORD_KINDS[entry.table];
  if (!kind || entry.op !== UpdateType.PUT) {
    // Cannot happen: the app only ever adds records of these four kinds. Not a
    // record, so there is nothing to keep; skipped so it cannot block the queue.
    console.warn(`${entry.table} upload: skipped an entry that is not a new record`);
    return 'rejected';
  }

  // Cut off at the time limit: this throws, and the record stays queued. If the
  // server had it already, sending it again is harmless.
  const { userId, response } = await withLimit(async (limit) => {
    // Whose record it is, for the rejected copy. Read before sending, so a
    // refused record can always be kept.
    const { data: auth } = await askForSession(limit);
    const user = auth.session?.user.id;
    if (!user) throw new Error(`${entry.table} upload will retry: no session`);
    return {
      userId: user,
      response: await untilAborted(kind.send(entry).abortSignal(limit), limit),
    };
  }, signal);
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
  // Stops the uploads PowerSync starts. db.disconnect() waits until uploadData()
  // has ended, and PowerSync gives it no signal of its own.
  private uploads = new AbortController();

  // Cuts off the record being sent and starts no further one. Everything not
  // finished stays in the queue. A record whose answer has arrived is still
  // finished. sendWaitingRecords() is not stopped by this.
  stopUploads(): void {
    this.uploads.abort();
  }

  // Before connecting. Only when stopped: a running upload keeps its signal,
  // so stopUploads() still reaches it.
  allowUploads(): void {
    if (this.uploads.signal.aborted) this.uploads = new AbortController();
  }

  // signal: PowerSync stops with it when it disconnects.
  async fetchCredentials(signal?: AbortSignal): Promise<PowerSyncCredentials | null> {
    // "Not now" and "too long" throw: temporary, PowerSync tries again. null
    // would mean "not signed in".
    const { data, error } = await withLimit(askForSession, signal);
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
  // stop after its time limit for all records together; records not sent by then
  // stay in the queue. The signal is taken once, at the start: a later
  // allowUploads() never revives an upload that was stopped.
  async uploadData(
    database: CommonPowerSyncDatabase,
    signal: AbortSignal = this.uploads.signal,
  ): Promise<void> {
    let transaction = await database.getNextCrudTransaction();
    while (transaction) {
      let allStored = true;
      for (const entry of transaction.crud) {
        // Throws on a temporary problem: the whole transaction stays queued
        // and is retried. Entries that already got through come back as
        // "duplicate" or "already_held" on the retry, so nothing doubles.
        if (signal.aborted) throw new Error('Stopped: time limit, or sync is stopping');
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
