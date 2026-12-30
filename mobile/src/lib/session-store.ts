// Where the sign-in session lives on this phone, and how it is removed when
// the carer signs out (Task 14b).
//
// The phone's secure store is not safe for large values (some iOS releases
// refused values above about 2 KB), so a session is kept in pieces:
//   <name>.a.0, <name>.a.1, ... or <name>.b.0, <name>.b.1, ...
//   <name>.count    which set is in use and how many pieces: "a:3"
// A save writes the set NOT in use, then switches the count record in one
// write, then deletes the old set. So a phone that dies halfway has the whole
// old session or the whole new one, never a mix. Until Task 14b the pieces
// were <name>.0, <name>.1, ... with "3" as the count: still read here, and
// replaced at the next save.
//
// The secure store and the library's sign-out are passed in, so npm test can
// run this file. Never log here, and never put a value in an error.
// Tested in mobile/tests/session-store.test.ts.

import { EXPIRY_MARGIN_MS, readStoredSession, type StoredSession } from './session-rules.ts';

// The part of expo-secure-store that is used.
export type SecureStore = {
  getItemAsync: (key: string) => Promise<string | null>;
  setItemAsync: (key: string, value: string) => Promise<void>;
  deleteItemAsync: (key: string) => Promise<void>;
};

// Characters per piece. The session is plain ASCII in practice, so this stays
// under the 2 KB that older iOS releases accepted.
const PIECE_SIZE = 1_800;
// The secure store cannot list its keys, so a removal looks for this many
// pieces of each set. A session needs 2 or 3.
const MAX_PIECES = 10;

// A sign-out never takes longer than this, whatever hangs.
const SIGN_OUT_LIMIT_MS = 10_000;
// The library's share of it: the rest is for the check afterwards.
const LIBRARY_LIMIT_MS = 6_000;
// The longest the app waits to learn who is signed in.
const READ_LIMIT_MS = 5_000;

// The name supabase-js gives the session. Written out so that an upgrade that
// changes the library's own name signs nobody out. Must stay the same.
export function sessionStoreKey(supabaseUrl: string): string {
  return `sb-${new URL(supabaseUrl.trim()).hostname.split('.')[0]}-auth-token`;
}

// --- The names of the pieces --------------------------------------------------

// 'old': the format from before Task 14b.
type PieceSet = 'a' | 'b' | 'old';
const SETS: readonly PieceSet[] = ['a', 'b', 'old'];

const countKey = (key: string) => `${key}.count`;
const pieceKey = (key: string, set: PieceSet, index: number) =>
  set === 'old' ? `${key}.${index}` : `${key}.${set}.${index}`;

type CountRecord = { set: PieceSet; count: number };

// null: not a record this app wrote.
function readCount(raw: string): CountRecord | null {
  const match = /^(?:([ab]):)?(\d{1,2})$/.exec(raw);
  const count = Number(match?.[2]);
  if (!match || !(count >= 1 && count <= MAX_PIECES)) return null;
  return { set: (match[1] as 'a' | 'b' | undefined) ?? 'old', count };
}

// --- Time limits ----------------------------------------------------------------

// The work's result, or `late` when it takes too long. The work itself cannot
// be stopped; see Job.
function within<T, L>(work: Promise<T>, limitMs: number, late: L): Promise<T | L> {
  return new Promise((resolve, reject) => {
    const timer = setTimeout(() => resolve(late), limitMs);
    work.then(resolve, reject).finally(() => clearTimeout(timer));
  });
}

// One sign-out. Once it is over, none of its steps may touch the store.
type Job = { over: boolean };

export type SessionStore = {
  // For createClient: { auth: { storage } }.
  storage: {
    getItem: (key: string) => Promise<string | null>;
    setItem: (key: string, value: string) => Promise<void>;
    removeItem: (key: string) => Promise<void>;
  };
  // Whose session is stored, and until when. Never a token. 'unreadable' when
  // a piece is missing, the count is damaged, or the store does not answer.
  read: () => Promise<StoredSession>;
  // Signs out on this phone. true: the session is gone, count and pieces.
  // false: it may still be there; the carer can try again. Call it only once
  // nothing can stop the sign-out any more.
  // librarySignOut: the library's own sign-out, for this phone only.
  signOut: (librarySignOut: () => Promise<unknown>) => Promise<boolean>;
  // Call before every new sign-in. Waits for a running sign-out (10 seconds
  // at most), so its clean-up can never meet the new session.
  signOutFinished: () => Promise<void>;
};

export function createSessionStore(secureStore: SecureStore, sessionKey: string): SessionStore {
  // --- One at a time ------------------------------------------------------------
  // A call that hangs holds up the ones behind it: letting them pass would mix
  // two sessions. Whoever may not wait forever sets a limit.
  let queue: Promise<unknown> = Promise.resolve();

  function oneAtATime<T>(work: () => Promise<T>): Promise<T> {
    const result = queue.then(work);
    queue = result.catch(() => {});
    return result;
  }

  function checkRunning(job: Job | null): void {
    if (job?.over) throw new Error('This sign-out is over');
  }

  // --- The steps, always inside oneAtATime() -------------------------------------

  // The stored text. 'broken': something is there, but not a whole value.
  async function readWhole(
    key: string,
    job: Job | null = null,
  ): Promise<{ kind: 'none' | 'broken' } | { kind: 'whole'; text: string }> {
    checkRunning(job);
    const raw = await secureStore.getItemAsync(countKey(key));
    if (raw === null) return { kind: 'none' };
    const record = readCount(raw);
    if (record === null) return { kind: 'broken' };
    const pieces: string[] = [];
    for (let i = 0; i < record.count; i++) {
      checkRunning(job);
      const piece = await secureStore.getItemAsync(pieceKey(key, record.set, i));
      if (piece === null) return { kind: 'broken' };
      pieces.push(piece);
    }
    return { kind: 'whole', text: pieces.join('') };
  }

  async function readSession(job: Job | null = null): Promise<StoredSession> {
    const stored = await readWhole(sessionKey, job);
    if (stored.kind === 'whole') return readStoredSession(stored.text);
    return { kind: stored.kind === 'none' ? 'none' : 'unreadable' };
  }

  // The names of the pieces that are there, in every set. Except those of the
  // record in use, when one is given.
  async function findPieces(key: string, inUse: CountRecord | null = null): Promise<string[]> {
    const names = SETS.flatMap((set) =>
      Array.from({ length: MAX_PIECES }, (_, i) => i)
        .filter((i) => inUse === null || set !== inUse.set || i >= inUse.count)
        .map((i) => pieceKey(key, set, i)),
    );
    const values = await Promise.all(names.map((name) => secureStore.getItemAsync(name)));
    return names.filter((_, i) => values[i] !== null);
  }

  async function writeWhole(key: string, value: string): Promise<void> {
    const count = Math.max(1, Math.ceil(value.length / PIECE_SIZE));
    if (count > MAX_PIECES) throw new Error('Too large for the secure store');
    const raw = await secureStore.getItemAsync(countKey(key));
    const set = raw !== null && readCount(raw)?.set === 'a' ? 'b' : 'a';
    for (let i = 0; i < count; i++) {
      await secureStore.setItemAsync(
        pieceKey(key, set, i),
        value.slice(i * PIECE_SIZE, (i + 1) * PIECE_SIZE),
      );
    }
    // The switch: from here on the new value counts.
    await secureStore.setItemAsync(countKey(key), `${set}:${count}`);
    try {
      for (const name of await findPieces(key, { set, count })) {
        await secureStore.deleteItemAsync(name);
      }
    } catch {
      // The new value is safe. The next save or removal tidies up.
    }
  }

  // true: no count and no pieces are left. The count goes first: while it
  // cannot be deleted, the session stays whole. It looks for the pieces by
  // name, so trying again also finds what an earlier try left behind.
  async function removeWhole(key: string, job: Job | null = null): Promise<boolean> {
    try {
      checkRunning(job);
      await secureStore.deleteItemAsync(countKey(key));
      checkRunning(job);
      const pieces = await findPieces(key);
      for (const name of pieces) {
        checkRunning(job);
        // One that fails does not keep the others.
        await secureStore.deleteItemAsync(name).catch(() => {});
      }
      checkRunning(job);
      const count = await secureStore.getItemAsync(countKey(key));
      checkRunning(job);
      return count === null && (await findPieces(key)).length === 0;
    } catch {
      return false;
    }
  }

  // --- Signing out ----------------------------------------------------------------

  let running: Promise<boolean> | null = null;

  async function signOutSteps(job: Job, librarySignOut: () => Promise<unknown>): Promise<boolean> {
    const stored = await oneAtATime(() => readSession(job)).catch(
      (): StoredSession => ({ kind: 'unreadable' }),
    );
    const valid = stored.kind === 'found' && stored.expiresAt - Date.now() >= EXPIRY_MARGIN_MS;
    // Still valid: the library removes the session before its request, so it
    // also works offline. Otherwise it would first try to renew, for up to 25
    // seconds: so the session is removed here. If that fails, stop: the
    // library is not called, nobody is told "signed out", nothing is cleared.
    if (!valid && !(await oneAtATime(() => removeWhole(sessionKey, job)))) return false;
    if (job.over) return false;
    await within(
      librarySignOut().catch(() => {}),
      LIBRARY_LIMIT_MS,
      undefined,
    );
    // Always once more: a renewal already on its way could have saved it again.
    return oneAtATime(() => removeWhole(sessionKey, job));
  }

  function signOut(librarySignOut: () => Promise<unknown>): Promise<boolean> {
    // A second tap gets the answer of the first.
    if (running) return running;
    const job: Job = { over: false };
    running = within(
      signOutSteps(job, librarySignOut).catch(() => false),
      SIGN_OUT_LIMIT_MS,
      false,
    ).finally(() => {
      job.over = true;
      running = null;
    });
    return running;
  }

  return {
    storage: {
      // null also for a broken value: the library knows only "there" or "not".
      // And for a session that is not complete: the library would delete it
      // and report "signed out". read() still says "unreadable".
      getItem: (key) =>
        oneAtATime(async () => {
          const stored = await readWhole(key);
          if (stored.kind !== 'whole') return null;
          if (key === sessionKey && readStoredSession(stored.text).kind !== 'found') return null;
          return stored.text;
        }),
      setItem: (key, value) => oneAtATime(() => writeWhole(key, value)),
      removeItem: (key) =>
        oneAtATime(async () => {
          // Outside a sign-out the library only has reason to remove a session
          // that has expired. A valid one here is a newer sign-in, met by a
          // late step of an old sign-out: keep it.
          if (key === sessionKey && running === null) {
            const stored = await readSession();
            if (stored.kind === 'found' && stored.expiresAt > Date.now()) return;
          }
          if (!(await removeWhole(key))) throw new Error('The secure store did not remove a value');
        }),
    },
    read: () =>
      within(
        oneAtATime(() => readSession()).catch((): StoredSession => ({ kind: 'unreadable' })),
        READ_LIMIT_MS,
        { kind: 'unreadable' } as const,
      ),
    signOut,
    signOutFinished: async () => {
      await running;
    },
  };
}
