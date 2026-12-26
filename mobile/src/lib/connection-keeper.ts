// Is the server back? (Task 14b)
//
// While someone is signed in and the app is on screen, the keeper finds out
// whether Supabase can be reached, has the sign-in renewed when it can, and
// says when the app should sync again. So a carer who comes back into signal
// needs no restart.
//
// The library waits 60 seconds after a failed renewal. So while the token has
// expired, nothing may ask the library for the session until Supabase has
// answered: ask mayAskForSession() first.
//
// It never signs anyone out and never clears anything. Only a clear refusal
// by the server is passed on (onRefused). Everything it needs is passed in, so
// npm test can run it. Never log here.
// Tested in mobile/tests/connection-keeper.test.ts.

import type { RenewalResult } from './renewal-filter.ts';
import {
  EXPIRY_MARGIN_MS,
  isSupabaseHealthy,
  nextCheckWait,
  renewalIsStuck,
  type StoredSession,
} from './session-rules.ts';

// The longest wait for one health answer: weak mobile data can be slow.
const HEALTH_LIMIT_MS = 10_000;
// The longest wait for one round of renewal. The library needs up to 30
// seconds, and one last request can take 15 more.
const ROUND_LIMIT_MS = 60_000;
// Supabase answers, but the sign-in is not renewed for this long: say so. It
// also covers the library's own 60-second wait, when nothing is really tried.
const OVERDUE_MS = 120_000;

// 'ok' does not promise that sync is connected: the sync status says that.
export type ConnectionState =
  | 'ok'
  // Supabase was asked and did not answer.
  | 'no_connection'
  // Supabase answers, but the sign-in cannot be renewed: offer "Sign in again".
  | 'not_renewed';

export type SyncStatus = { connected: boolean; connecting: boolean };

// The last failed renewal, for the error report. Never a server text.
export type RenewalFailure = { code: string | null; status: number | null };

export type KeeperParts = {
  // Asks once whether Supabase is there (askHealth). May throw.
  checkHealth: (signal: AbortSignal) => Promise<boolean>;
  readStoredSession: () => Promise<StoredSession>;
  // supabase.auth.getSession(): the library renews an expired session.
  askForSession: () => Promise<unknown>;
  // The renewal filter's setServerThere: until true, a renewal waits.
  setServerThere: (there: boolean) => unknown;
  startAutoRenewal: () => unknown;
  stopAutoRenewal: () => unknown;
  // Connects sync again. It must not touch the save gate or the drafts.
  reconnectSync: () => unknown;
  // Supabase answers and the sign-in is good. Once per outage.
  onBack: () => unknown;
  // The server has ended this sign-in. The keeper has stopped.
  onRefused: (code: string) => unknown;
  // At most once per run of the app.
  reportNotRenewed: (failure: RenewalFailure) => unknown;
};

export type ConnectionKeeper = {
  // Someone is signed in. Call stop() before a sign-out begins, and start()
  // again when it is blocked or fails.
  start: () => void;
  stop: () => void;
  setOnScreen: (onScreen: boolean) => void;
  syncChanged: (status: SyncStatus) => void;
  renewalResult: (result: RenewalResult) => void;
  // After "Sign in again": there is a new session.
  sessionReplaced: () => void;
  // false: the token has expired and Supabase has not answered. Then do not
  // call getSession(), nor any request that needs it.
  mayAskForSession: () => Promise<boolean>;
  state: () => ConnectionState;
  // Calls the listener on every change. Returns the "stop" function.
  watch: (listener: (state: ConnectionState) => void) => () => void;
};

// Asks Supabase's health address. Sends the publishable key only, never the
// carer's token, and wants no saved answer.
export async function askHealth(
  send: typeof fetch,
  supabaseUrl: string,
  publishableKey: string,
  signal: AbortSignal,
): Promise<boolean> {
  const reply = await send(`${supabaseUrl.trim().replace(/\/+$/, '')}/auth/v1/health`, {
    method: 'GET',
    headers: { apikey: publishableKey, 'Cache-Control': 'no-cache' },
    cache: 'no-store',
    credentials: 'omit',
    signal,
  });
  try {
    return isSupabaseHealthy(reply.status, await reply.json());
  } catch {
    return false; // Not JSON: for example a Wi-Fi login page.
  }
}

// What others do with a message must never stop the keeper.
function safely(call: () => unknown): void {
  try {
    void Promise.resolve(call()).catch(() => {});
  } catch {
    // Nothing to do.
  }
}

// One pass: ask, renew when needed, decide. Only the pass in `current` counts;
// one that was replaced or stopped ignores what it hears later.
type Pass = { asking: AbortController | null };

export function createConnectionKeeper(parts: KeeperParts): ConnectionKeeper {
  let started = false;
  // Counts the starts: an answer from before a stop is not for the next start.
  let starts = 0;
  let onScreen = false;
  let sync: SyncStatus = { connected: false, connecting: false };

  let current: Pass | null = null;
  let nextPass: ReturnType<typeof setTimeout> | undefined;
  let passesDone = 0;

  // Supabase answered, or sync is connected, and nothing failed since.
  let reachable = false;
  let healthFailed = false;
  let autoRenewal = false;
  // Said already in this outage.
  let backSaid = false;
  let reconnected = false;

  // --- The renewal --------------------------------------------------------------
  let needsRenewal = false;
  // Rounds that really failed, with a good health answer after each.
  let failedRounds = 0;
  // The last round failed; it counts once the next health answer is good.
  let roundToCount = false;
  // A timer, not two times compared: the phone's clock can be moved.
  let overdueTimer: ReturnType<typeof setTimeout> | undefined;
  let overdue = false;
  // The round under way hears the results. One round can report many.
  let round: { failed: boolean; renewed: boolean } | null = null;
  // A failure heard outside a round: the library's automatic renewal.
  let strayFailure = false;
  // The end time of a session the server has just given, but that looks
  // expired because the phone's clock is ahead. A failed renewal ends it.
  let trustedEnd: number | null = null;
  let lastFailure: RenewalFailure = { code: null, status: null };
  let reported = false;

  // --- What the screens see -------------------------------------------------------
  let shown: ConnectionState = 'ok';
  const listeners = new Set<(state: ConnectionState) => void>();

  function show(): void {
    const stuck = needsRenewal && (overdue || renewalIsStuck(failedRounds));
    const next: ConnectionState =
      healthFailed && !sync.connected ? 'no_connection' : stuck ? 'not_renewed' : 'ok';
    if (next === shown) return;
    shown = next;
    if (next === 'not_renewed' && !reported) {
      reported = true;
      const failure = lastFailure;
      safely(() => parts.reportNotRenewed(failure));
    }
    for (const listener of [...listeners]) safely(() => listener(next));
  }

  // --- Small steps ------------------------------------------------------------------

  const running = () => started && onScreen;

  function setReachable(yes: boolean): void {
    reachable = yes;
    safely(() => parts.setServerThere(yes));
  }

  function setAutoRenewal(on: boolean): void {
    if (autoRenewal === on) return;
    autoRenewal = on;
    safely(on ? parts.startAutoRenewal : parts.stopAutoRenewal);
  }

  function forgetOverdue(): void {
    clearTimeout(overdueTimer);
    overdueTimer = undefined;
    overdue = false;
  }

  function forgetFailures(): void {
    forgetOverdue();
    failedRounds = 0;
    roundToCount = false;
    strayFailure = false;
  }

  // Ends the pass and the wait. A renewal under way is never cut off: the
  // library finishes it by itself.
  function endPass(): void {
    clearTimeout(nextPass);
    nextPass = undefined;
    current?.asking?.abort();
    current = null;
  }

  function planPass(waitMs: number): void {
    clearTimeout(nextPass);
    nextPass = setTimeout(() => void pass(true), waitMs);
  }

  const looksValid = (stored: StoredSession) =>
    stored.kind === 'found' &&
    (stored.expiresAt - Date.now() >= EXPIRY_MARGIN_MS || stored.expiresAt === trustedEnd);

  const readStored = () =>
    parts.readStoredSession().catch((): StoredSession => ({ kind: 'unreadable' }));

  // One health question, with its time limit.
  async function isHealthy(asking: AbortController): Promise<boolean> {
    let timer: ReturnType<typeof setTimeout> | undefined;
    const late = new Promise<boolean>((resolve) => {
      timer = setTimeout(() => {
        resolve(false);
        asking.abort();
      }, HEALTH_LIMIT_MS);
      asking.signal.addEventListener('abort', () => resolve(false));
    });
    try {
      return await Promise.race([parts.checkHealth(asking.signal), late]);
    } catch {
      return false;
    } finally {
      clearTimeout(timer);
    }
  }

  // Asks the library for the session once. An answer from its 60-second wait
  // reports nothing, so it is not a failed round.
  async function renewOnce(): Promise<boolean> {
    const mine = { failed: strayFailure, renewed: false };
    strayFailure = false;
    round = mine;
    let timer: ReturnType<typeof setTimeout> | undefined;
    try {
      await Promise.race([
        parts.askForSession(),
        new Promise((resolve) => (timer = setTimeout(resolve, ROUND_LIMIT_MS))),
      ]);
    } catch {
      // Whether it worked is in the results and in the stored session.
    } finally {
      clearTimeout(timer);
      if (round === mine) round = null;
    }
    if (mine.failed && !mine.renewed) roundToCount = true;
    return mine.renewed;
  }

  // --- One pass ----------------------------------------------------------------------

  // ask: ask for Supabase's health first. false: sync has just connected, or
  // the session or a renewal has just changed.
  async function pass(ask: boolean): Promise<void> {
    if (!running()) return;
    endPass();
    const mine: Pass = { asking: ask ? new AbortController() : null };
    current = mine;
    const replaced = () => current !== mine;

    if (mine.asking) {
      const healthy = await isHealthy(mine.asking);
      if (replaced()) return;
      mine.asking = null;
      setReachable(healthy);
      healthFailed = !healthy;
      if (!healthy) {
        // An outage: what failed before it says nothing about the sign-in.
        setAutoRenewal(false);
        forgetFailures();
        trustedEnd = null;
        backSaid = false;
        reconnected = false;
        show();
        finishPass();
        return;
      }
      if (roundToCount) {
        roundToCount = false;
        failedRounds++;
      }
      show();
    }

    let stored = await readStored();
    if (replaced()) return;
    let good = looksValid(stored);
    if (!good) {
      needsRenewal = true;
      // The keeper asks by itself until it works again.
      setAutoRenewal(false);
      if (ask && !overdue && overdueTimer === undefined) {
        overdueTimer = setTimeout(() => {
          overdue = true;
          show();
        }, OVERDUE_MS);
      }
      show();
      const renewed = await renewOnce();
      if (replaced()) return;
      stored = await readStored();
      if (replaced()) return;
      if (renewed && stored.kind === 'found' && !looksValid(stored)) trustedEnd = stored.expiresAt;
      good = looksValid(stored);
    }
    if (good) sessionIsGood();
    show();
    finishPass();
  }

  function sessionIsGood(): void {
    needsRenewal = false;
    forgetFailures();
    if (!reachable) return;
    setAutoRenewal(true);
    if (!sync.connected && !sync.connecting && !reconnected) {
      reconnected = true;
      safely(parts.reconnectSync);
    }
    if (!backSaid) {
      backSaid = true;
      safely(parts.onBack);
    }
  }

  // Goes on until sync is connected and the sign-in is renewed by itself. The
  // wait starts now, after the last answer.
  function finishPass(): void {
    current = null;
    if (!running()) return;
    if (sync.connected && !needsRenewal && autoRenewal) passesDone = 0;
    else planPass(nextCheckWait(passesDone++));
  }

  // --- What the keeper is told ----------------------------------------------------------

  function pause(): void {
    endPass();
    setAutoRenewal(false);
    setReachable(false);
    trustedEnd = null;
    // Counted again from the next good answer. A message on screen stays.
    clearTimeout(overdueTimer);
    overdueTimer = undefined;
  }

  // justStarted: sync is only being connected now, so a valid sign-in gives it
  // two seconds first.
  async function resume(justStarted: boolean): Promise<void> {
    passesDone = 0;
    if (!justStarted && !sync.connected) return pass(true);
    const mine: Pass = { asking: null };
    current = mine;
    const good = looksValid(await readStored());
    if (current !== mine) return;
    current = null;
    if (!good) return pass(true);
    if (sync.connected) {
      setReachable(true);
      return pass(false);
    }
    planPass(nextCheckWait(passesDone++));
  }

  function start(): void {
    if (started) return;
    started = true;
    starts++;
    needsRenewal = false;
    forgetFailures();
    healthFailed = false;
    backSaid = false;
    reconnected = false;
    show();
    if (onScreen) void resume(true);
  }

  function stop(): void {
    if (!started) return;
    pause();
    started = false;
    needsRenewal = false;
    forgetFailures();
    healthFailed = false;
    show();
  }

  function setOnScreen(next: boolean): void {
    if (next === onScreen) return;
    onScreen = next;
    if (!started) return;
    if (next) void resume(false);
    else pause();
  }

  function syncChanged({ connected, connecting }: SyncStatus): void {
    const was = sync.connected;
    sync = { connected, connecting };
    if (was === connected) return;
    if (connected) {
      if (!running()) return;
      setReachable(true);
      healthFailed = false;
      show();
      // A renewal under way goes on; a health question is no longer needed.
      if (current === null || current.asking) void pass(false);
      return;
    }
    // A new outage, maybe a very short one: look in two seconds.
    backSaid = false;
    reconnected = false;
    // Nobody new may ask. A round under way goes on, so its end is not missed.
    reachable = false;
    if (!running()) return;
    setAutoRenewal(false);
    passesDone = 0;
    if (current === null) planPass(nextCheckWait(passesDone++));
  }

  // The refusal can be for an old session, when "Sign in again" has stored a
  // new one meanwhile. A valid session stays, so then the keeper carries on.
  async function refused(code: string): Promise<void> {
    const mine = starts;
    const stored = await readStored();
    if (!started || starts !== mine) return;
    if (stored.kind === 'found' && stored.expiresAt - Date.now() >= EXPIRY_MARGIN_MS) return;
    stop();
    safely(() => parts.onRefused(code));
  }

  function renewalResult(result: RenewalResult): void {
    if (!started) return;
    if (result.kind === 'refused') {
      void refused(result.code);
      return;
    }
    if (result.kind === 'renewed') {
      if (round) round.renewed = true;
      needsRenewal = false;
      forgetFailures();
      show();
      return;
    }
    lastFailure =
      result.kind === 'unclear'
        ? { code: result.code, status: result.status }
        : { code: null, status: null };
    trustedEnd = null;
    if (round) {
      round.failed = true;
      return;
    }
    if (!running()) return;
    strayFailure = true;
    // Follows the round the library has begun by itself.
    if (current === null) void pass(false);
  }

  return {
    start,
    stop,
    setOnScreen,
    syncChanged,
    renewalResult,
    sessionReplaced: () => {
      if (!running()) return;
      setReachable(true);
      void pass(false);
    },
    mayAskForSession: async () => {
      const stored = await readStored();
      // Nothing usable stored: the library has nothing to renew either.
      if (stored.kind !== 'found') return true;
      return stored.expiresAt - Date.now() >= EXPIRY_MARGIN_MS || reachable;
    },
    state: () => shown,
    watch: (listener) => {
      listeners.add(listener);
      return () => void listeners.delete(listener);
    },
  };
}
