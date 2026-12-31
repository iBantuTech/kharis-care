// The manager's sign-in, step by step (Task 19b): one browser = one account.
//
// Every tab shares one sign-in and one 30 minutes. What is stored, and nothing
// else:
//   CURRENT           the random name of the current sign-in
//   ENTRY + name      its two tokens, when the first one expires, the user id
//   LAST + name       the time of the last activity
// Every sign-in gets a new name. A tab remembers the name it started with and
// compares it: when the store changes, when the tab is looked at again, before
// every call and before an answer is shown. The NAME, not the person: the same
// person may have signed out and in again.
//
// One tab at a time renews, stores a new sign-in or cleans up (the lock).
// Signing out never waits for the lock: it takes the name away first, and then
// nothing stored under the old name can be used any more.
//
// The Supabase package only talks to the server; it stores nothing and renews
// nothing by itself. Why: it would not ask again for a minute after a failed
// renewal, it can send a call without the person's sign-in, and its own lock
// between tabs is going away.
//
// No network, browser or log here: those come from supabase.ts, so that the
// tests can put two tabs on one store. Never put a token, an email or an id in
// an error or a log. Tested in web/tests/sign-in.test.ts.

import { afterActivity, type Clocks, idleState, newest, restored, savedForm } from './idle.ts';

export const CURRENT = 'kharis.sign-in';
export const ENTRY = 'kharis.sign-in.entry.';
export const LAST = 'kharis.sign-in.last.';
const TRY_OUT = 'kharis.sign-in.try';

export const LIMITS_MS = { signIn: 30_000, renew: 15_000, signOut: 3_000 };

// Renewed this long before it runs out, so that it does not end during a call.
const MARGIN_MS = 60_000;

// Activity is written at most once a second: scrolling gives hundreds a second.
const WRITE_EVERY_MS = 1000;

// --- What this file needs from outside ------------------------------------------------

export type Session = {
  accessToken: string;
  refreshToken: string;
  // How long the access token lives from now. Not the server's time: the
  // laptop's clock may be wrong.
  livesMs: number;
  userId: string;
};

export type SignInProblem = 'wrong' | 'too_many' | 'no_connection' | 'unknown';

export type Server<C> = {
  signIn(
    email: string,
    password: string,
    stop: AbortSignal,
  ): Promise<{ kind: 'session'; session: Session } | { kind: SignInProblem }>;
  // refused: a clear no. Everything that is not a clear yes or no: no_answer.
  renew(
    refreshToken: string,
    stop: AbortSignal,
  ): Promise<{ kind: 'session'; session: Session } | { kind: 'refused' } | { kind: 'no_answer' }>;
  // Ends this one session. The person's phone stays signed in.
  end(accessToken: string, stop: AbortSignal): Promise<void>;
  // A connection that can only ever send this sign-in.
  connect(accessToken: string): C;
};

// The browser's storage. Every one of these may throw.
export type Store = {
  get(key: string): string | null;
  set(key: string, value: string): void;
  remove(key: string): void;
  keys(): string[];
};

// null: the lock did not come in time, and the work was not started.
export type Lock = <T>(work: () => Promise<T>) => Promise<T | null>;

// Why this tab goes to the start address. new_sign_in: somebody signed in in
// another tab, so there is nothing to explain.
export type Left =
  | 'signed_out'
  | 'idle'
  | 'ended'
  | 'access_changed'
  | 'not_active'
  | 'not_for_carers'
  | 'dashboard_off'
  | 'new_sign_in';

// The reasons that come from an answer of the server.
export type TurnAway = Exclude<Left, 'signed_out' | 'idle' | 'new_sign_in'>;

export type Page = {
  // Resolves when the tab is looked at: at once, or later.
  seen(): Promise<void>;
  // At once: nothing of the old sign-in may stay on the screen.
  blank(): void;
  // Loads the start address. adding: a visit was being added.
  leave(why: Left, adding: boolean): void;
};

export type Parts<C> = {
  server: Server<C>;
  store: Store;
  // null: this browser has none.
  lock: Lock | null;
  page: Page;
  now: () => Clocks;
  newName: () => string;
};

// --- What it gives ----------------------------------------------------------------------

export type Ready<C> =
  | { kind: 'ready'; connection: C; userId: string }
  | { kind: 'not_sent'; why: 'no_connection' | 'sign_in_ended' };

export type SignInResult = { kind: 'signed_in' | 'left' | 'unusable' | SignInProblem };

export type SignIn<C> = {
  // Was there a usable sign-in when the page opened, or has there been one since?
  signedIn(): boolean;
  // left: this page is on its way to the start address; show nothing more.
  // unusable: this browser cannot store a sign-in, or has no lock.
  signIn(email: string, password: string): Promise<SignInResult>;
  // Before every call: waits until the tab is looked at, renews if needed.
  ready(): Promise<Ready<C>>;
  // Is this tab's sign-in still the current one? If not, the tab clears itself.
  // Call it when the store changes and right before an answer is shown.
  check(): boolean;
  // Every few seconds, and when the tab is looked at. Ends the sign-in at the
  // limit.
  watch(): 'active' | 'warn' | 'over';
  // A key, click, touch or scroll.
  activity(): void;
  signOut(): Promise<void>;
  // The server said that this person may not go on.
  turnAway(why: TurnAway): Promise<void>;
  // Runs the sending of a visit, so that the sign-in page can say "check the
  // list first" when the sign-in ends in the middle of it.
  whileAdding<T>(work: () => Promise<T>): Promise<T>;
};

// --- The steps ----------------------------------------------------------------------------

type Entry = { accessToken: string; refreshToken: string; expiresAt: number; userId: string };

function parseEntry(text: string | null): Entry | null {
  if (text === null) return null;
  try {
    const { accessToken, refreshToken, expiresAt, userId } = JSON.parse(text);
    const texts = [accessToken, refreshToken, userId];
    if (!texts.every((one) => typeof one === 'string' && one !== '')) return null;
    if (!Number.isFinite(expiresAt)) return null;
    return { accessToken, refreshToken, expiresAt, userId };
  } catch {
    return null;
  }
}

// The work's answer, or `late` when it takes too long or breaks.
async function within<T>(
  limitMs: number,
  work: (stop: AbortSignal) => Promise<T>,
  late: T,
): Promise<T> {
  const stop = new AbortController();
  let timer: ReturnType<typeof setTimeout> | undefined;
  const limit = new Promise<T>((resolve) => {
    timer = setTimeout(() => resolve(late), limitMs);
  });
  try {
    return await Promise.race([work(stop.signal), limit]);
  } catch {
    return late;
  } finally {
    clearTimeout(timer);
    stop.abort();
  }
}

export function createSignIn<C>(parts: Parts<C>, limits = LIMITS_MS): SignIn<C> {
  const { server, store, lock, page, now, newName } = parts;

  // The sign-in this tab started with.
  let mine: { name: string; last: Clocks } | null = null;
  // This page is on its way out: nothing more is stored, sent or shown.
  let left = false;
  // A password is on its way, so a session may be opened for this tab.
  let signingIn = false;
  let adding = 0;
  let connected: { token: string; connection: C } | null = null;

  // A browser that refuses to read its storage holds no sign-in for us.
  function read(key: string): string | null {
    try {
      return store.get(key);
    } catch {
      return null;
    }
  }

  const readEntry = (name: string) => parseEntry(read(ENTRY + name));

  // The name goes first: from then on no tab uses the rest.
  function forget(name: string): void {
    const gone = [ENTRY + name, LAST + name];
    if (read(CURRENT) === name) gone.unshift(CURRENT);
    for (const key of gone) {
      try {
        store.remove(key);
      } catch {
        // Then the browser refuses its storage altogether.
      }
    }
  }

  // Old sign-ins that a late renewal or a crash left behind. Only with the
  // lock: a new sign-in is stored before its name is.
  function cleanUp(): void {
    const current = read(CURRENT);
    for (const key of store.keys()) {
      const start = [ENTRY, LAST].find((one) => key.startsWith(one));
      if (start !== undefined && key.slice(start.length) !== current) store.remove(key);
    }
  }

  const usableLast = (name: string) => restored(read(LAST + name), now());

  function goAway(why: Left): void {
    left = true;
    page.blank();
    page.leave(why, adding > 0);
  }

  function check(): boolean {
    if (left) return false;
    const current = read(CURRENT);
    if (current === (mine?.name ?? null)) return mine !== null;
    // Leaving now would leave a session open on the server: see signIn().
    if (signingIn) return false;
    goAway(mine ? 'ended' : 'new_sign_in');
    return false;
  }

  // Blank, token in memory, delete, tell the server, leave.
  async function end(why: Left): Promise<void> {
    if (!check() || !mine) return;
    const wasAdding = adding > 0;
    left = true;
    page.blank();
    const entry = readEntry(mine.name);
    forget(mine.name);
    if (entry) await tellServer(entry.accessToken);
    page.leave(why, wasAdding);
  }

  const tellServer = (accessToken: string) =>
    within(limits.signOut, (stop) => server.end(accessToken, stop), undefined);

  function watch(): 'active' | 'warn' | 'over' {
    if (!check() || !mine) return 'over';
    // Another tab may have been used since: its time counts here too.
    const last = newest(mine.last, read(LAST + mine.name), now());
    const state = last ? idleState(last, now()) : 'over';
    if (last === null || state === 'over') {
      void end('idle');
      return 'over';
    }
    mine.last = last;
    return state;
  }

  function activity(): void {
    // The limit is looked at first: a late click rescues nothing.
    if (watch() === 'over' || !mine) return;
    const last = afterActivity(mine.last, now());
    if (last === null) return;
    mine.last = last;
    if (last.wall - Number(read(LAST + mine.name)) < WRITE_EVERY_MS) return;
    try {
      store.set(LAST + mine.name, savedForm(last));
    } catch {
      // The sign-in then ends 30 minutes after the last time that was stored.
    }
  }

  const entryOf = (session: Session): Entry => ({
    accessToken: session.accessToken,
    refreshToken: session.refreshToken,
    expiresAt: now().wall + session.livesMs,
    userId: session.userId,
  });

  const isFresh = (entry: Entry) => entry.expiresAt - now().wall > MARGIN_MS;

  // With the lock. Another tab may have renewed while this one waited.
  async function renew(name: string): Promise<Entry | 'no_connection' | 'sign_in_ended'> {
    if (!check()) return 'sign_in_ended';
    const entry = readEntry(name);
    if (entry && isFresh(entry)) return entry;
    const answer = entry
      ? await within(limits.renew, (stop) => server.renew(entry.refreshToken, stop), {
          kind: 'no_answer' as const,
        })
      : { kind: 'refused' as const };
    if (answer.kind === 'no_answer') return check() ? 'no_connection' : 'sign_in_ended';
    if (answer.kind === 'refused') {
      void end('ended');
      return 'sign_in_ended';
    }

    // Signed out meanwhile: nothing is stored. The sign-out told the server with
    // the old token. If that one was too old, the server keeps its session open,
    // and nobody holds a key to it (a known limit, web/docs/manager-screens.md).
    if (!check()) return 'sign_in_ended';
    const renewed = entryOf(answer.session);
    try {
      store.set(ENTRY + name, JSON.stringify(renewed));
    } catch {
      // The old one is used up and the new one cannot be kept.
      void end('ended');
      return 'sign_in_ended';
    }
    // Checking and storing are two steps. Did another tab sign out in between?
    if (!check()) {
      forget(name);
      return 'sign_in_ended';
    }
    return renewed;
  }

  async function ready(): Promise<Ready<C>> {
    const ended = { kind: 'not_sent', why: 'sign_in_ended' } as const;
    if (!check()) return ended;
    await page.seen();
    if (watch() === 'over' || !mine) return ended;

    const { name } = mine;
    let entry = readEntry(name);
    if (!entry || !isFresh(entry)) {
      const result = lock ? await lock(() => renew(name)) : null;
      if (result === 'sign_in_ended') return ended;
      if (result === null || result === 'no_connection') {
        return check() ? { kind: 'not_sent', why: 'no_connection' } : ended;
      }
      entry = result;
    }
    // The renewal took time: the 30 minutes may have ended meanwhile.
    if (watch() === 'over') return ended;
    if (connected?.token !== entry.accessToken) {
      connected = { token: entry.accessToken, connection: server.connect(entry.accessToken) };
    }
    return { kind: 'ready', connection: connected.connection, userId: entry.userId };
  }

  // With the lock. The first one stored wins.
  async function keep(session: Session): Promise<'signed_in' | 'left' | 'unusable'> {
    const current = read(CURRENT);
    if (current !== null) {
      if (readEntry(current) && usableLast(current)) return 'left';
      forget(current);
    }
    const name = newName();
    const last = now();
    try {
      cleanUp();
      store.set(ENTRY + name, JSON.stringify(entryOf(session)));
      store.set(LAST + name, savedForm(last));
      store.set(CURRENT, name);
    } catch {
      forget(name);
      return 'unusable';
    }
    mine = { name, last };
    return 'signed_in';
  }

  // Before the password is sent: could we keep a sign-in at all?
  function canStore(): boolean {
    try {
      store.set(TRY_OUT, '1');
      store.remove(TRY_OUT);
      return true;
    } catch {
      return false;
    }
  }

  async function sendPassword(oneTab: Lock, email: string, password: string) {
    const answer = await within(
      limits.signIn,
      (stop) => server.signIn(email, password, stop),
      { kind: 'no_connection' as const },
    );
    if (answer.kind !== 'session') return answer.kind;
    const { session } = answer;
    const kept = (await oneTab(() => keep(session))) ?? 'unknown';
    if (kept === 'signed_in') return kept;
    // Not kept: the server must not hold a session that nobody uses. This comes
    // before leaving, because a page that is left sends nothing more.
    if (kept === 'left') page.blank();
    await tellServer(session.accessToken);
    return kept;
  }

  async function signIn(email: string, password: string): Promise<SignInResult> {
    if (!lock || !canStore()) return { kind: 'unusable' };
    if (left || mine || signingIn) return { kind: 'left' };
    signingIn = true;
    let kind: SignInResult['kind'];
    try {
      kind = await sendPassword(lock, email, password);
    } finally {
      signingIn = false;
    }
    // Somebody else was first. This page is blank, so it always leaves, also
    // when that person has signed out again meanwhile.
    if (kind === 'left') goAway('new_sign_in');
    // Any other problem: did somebody sign in in another tab meanwhile?
    else if (kind !== 'signed_in') check();
    return { kind: left ? 'left' : kind };
  }

  // The page opens. The time of the last activity decides BEFORE any
  // connection is made.
  const stored = read(CURRENT);
  if (stored !== null) {
    const last = readEntry(stored) ? usableLast(stored) : null;
    if (last) mine = { name: stored, last };
    else forget(stored);
  }
  void lock?.(async () => cleanUp()).catch(() => {});

  return {
    signedIn: () => mine !== null && !left,
    signIn,
    ready,
    check,
    watch,
    activity,
    signOut: () => end('signed_out'),
    turnAway: end,
    async whileAdding(work) {
      adding += 1;
      try {
        return await work();
      } finally {
        adding -= 1;
      }
    },
  };
}
