// ===========================================================================
// UPLOAD POLICY FOR sync_probe ONLY (Task 9, decision C, approved 2026-12-12).
//
// - Success, or a duplicate id (Postgres 23505): the note is done.
// - Temporary problem (no response, any 5xx, 401, 408, 429): throw, so
//   PowerSync keeps the queue and retries after a short wait.
// - Any other server refusal: the note is DROPPED and only the error code
//   is logged.
//
// Real care records must NEVER be dropped silently. They will need a visible
// rejected-records queue (open item). Do not copy this policy to them.
//
// Never log a token, a session, or a row's contents here: codes only.
// ===========================================================================

import {
  type CommonPowerSyncDatabase,
  type CrudEntry,
  type PowerSyncBackendConnector,
  type PowerSyncCredentials,
  UpdateType,
} from '@powersync/react-native';

import { supabase } from '@/lib/supabase';

const TABLE = 'sync_probe';

// The only columns the phone may write. created_at is set by the server
// and the authenticated role has no grant for it.
const WRITABLE_COLUMNS = [
  'agency_id',
  'membership_id',
  'note',
  'corrects',
  'device_created_at',
] as const;

const DUPLICATE_KEY = '23505';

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

// status 0 means no response at all (supabase-js reports a failed fetch so).
function isTemporary(status: number): boolean {
  return status === 0 || status >= 500 || status === 401 || status === 408 || status === 429;
}

// --- Development-only test helper (Task 10, T2a) -------------------------
// The "lost answer" switch. It is used up by the FIRST batch uploaded after
// it is turned on, whatever happens, so it can never carry over to a later
// note. If all of that batch's notes were stored by the server, the batch
// is kept in PowerSync's queue as if the answer never arrived, so it is
// sent again; the repeat must come back as 23505 and count as done (state
// "used"). If the upload was not a new store (a note already on the server,
// or a dropped note), nothing is simulated (state "skipped"); this says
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

function logDropped(reason: string): void {
  console.warn(`sync_probe upload dropped: ${reason}`);
}

// What happened to one note: stored now, already on the server (23505),
// or dropped under the probe policy. Temporary problems throw instead.
type UploadOutcome = 'stored' | 'duplicate' | 'dropped';

async function uploadEntry(entry: CrudEntry): Promise<UploadOutcome> {
  if (entry.table !== TABLE || entry.op !== UpdateType.PUT) {
    // The probe app only ever inserts into sync_probe.
    logDropped('unsupported');
    return 'dropped';
  }

  const row: Record<string, unknown> = { id: entry.id };
  for (const name of WRITABLE_COLUMNS) {
    row[name] = entry.opData?.[name] ?? null;
  }

  // A plain insert, never an upsert: the table is append-only.
  const { error, status } = await supabase.from(TABLE).insert(row);

  if (!error) return 'stored';
  if (error.code === DUPLICATE_KEY) {
    // Already on the server: done.
    if (__DEV__) console.log('DEV sync_probe: 23505, already on the server, counted as done');
    return 'duplicate';
  }
  if (isTemporary(status)) {
    // Thrown errors make PowerSync retry; the queue is kept.
    throw new Error(`sync_probe upload will retry: HTTP ${status}`);
  }
  logDropped(error.code || `HTTP ${status}`);
  return 'dropped';
}

export class SupabaseConnector implements PowerSyncBackendConnector {
  async fetchCredentials(): Promise<PowerSyncCredentials | null> {
    const { data, error } = await supabase.auth.getSession();
    if (error) {
      // Temporary (for example offline): PowerSync tries again later.
      throw new Error(`Could not read the session: ${error.code ?? 'unknown'}`);
    }
    const session = data.session;
    if (!session) return null; // Not signed in: nothing syncs.

    return {
      endpoint: readPowerSyncUrl(),
      token: session.access_token,
      expiresAt: session.expires_at ? new Date(session.expires_at * 1000) : undefined,
    };
  }

  async uploadData(database: CommonPowerSyncDatabase): Promise<void> {
    let transaction = await database.getNextCrudTransaction();
    while (transaction) {
      let allStored = true;
      for (const entry of transaction.crud) {
        // Throws on a temporary problem: the whole transaction stays queued
        // and is retried. Entries that already got through come back as
        // 23505 on the retry, which counts as done, so no duplicates.
        const outcome = await uploadEntry(entry);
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
          'DEV sync_probe: upload was not a new store (already on the server, or dropped); nothing simulated; lost-answer switch turned off',
        );
      }
      await transaction.complete();
      transaction = await database.getNextCrudTransaction();
    }
  }
}
