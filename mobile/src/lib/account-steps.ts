// The steps behind three buttons (Task 14b): "Sign in", "Sign in again" and
// "Sign out". The screens only ask the questions and show the words.
//
// Everything they need is passed in (app-session.ts), so npm test can run
// them. No token and no password is kept, and nothing is logged.
// Tested in mobile/tests/account-steps.test.ts.

import type { StoredSession } from './session-rules.ts';

// The longest a sign-in may take. React Native sets no limit of its own.
export const SIGN_IN_LIMIT_MS = 30_000;
// The longest it may take to make a new sign-in the app's own.
const TAKE_OVER_LIMIT_MS = 15_000;
// After a sign-in that worked, the next screen should come at once. If it has
// not come by then, the flow is told once more; and at the end, the carer.
const NEXT_SCREEN_MS = 5_000;
const NO_SCREEN_MS = 20_000;

export type SignInProblem =
  | 'wrong' // The email or the password.
  | 'no_connection'
  | 'server' // It answered, but it is down or waking up.
  | 'other';

// error: what supabase-js gave back.
export function sortSignInError(error: unknown): SignInProblem {
  const { code, status, name } = (error ?? {}) as Record<string, unknown>;
  if (code === 'invalid_credentials') return 'wrong';
  if (typeof status === 'number' && status >= 500) return 'server';
  if (status === 0 || name === 'AuthRetryableFetchError') return 'no_connection';
  return 'other';
}

const sleep = (ms: number) => new Promise<void>((resolve) => setTimeout(resolve, ms));

// giveUp: stops the sign-in, so that it cannot succeed after the carer was told
// that it did not work.
async function within<T>(work: Promise<T>, late: T, giveUp: () => void): Promise<T> {
  let timer: ReturnType<typeof setTimeout> | undefined;
  const limit = new Promise<T>((resolve) => {
    timer = setTimeout(() => {
      giveUp();
      resolve(late);
    }, SIGN_IN_LIMIT_MS);
  });
  try {
    return await Promise.race([work, limit]);
  } finally {
    clearTimeout(timer);
  }
}

// --- Sign in --------------------------------------------------------------------

type SignInReply = { userId: string | null; error: unknown };

export function createSignIn(parts: {
  // The next three: see createTakeOver().
  begin: () => number;
  signIn: (attempt: number, email: string, password: string) => Promise<SignInReply>;
  giveUp: (attempt: number) => void;
  // Is the sign-in screen still there?
  stillSignInScreen: () => boolean;
  // Tells the flow. Normally Supabase's own message has done that already.
  signedIn: (userId: string) => void;
}) {
  // Gives back what went wrong. When it worked, the next screen replaces the
  // sign-in screen long before this ends, so the answer is never seen.
  return async (email: string, password: string): Promise<SignInProblem> => {
    const attempt = parts.begin();
    const { userId, error } = await within<SignInReply>(
      parts.signIn(attempt, email, password).catch(() => ({ userId: null, error: null })),
      { userId: null, error: { status: 0 } },
      () => parts.giveUp(attempt),
    );
    if (error || userId === null) return sortSignInError(error);
    await sleep(NEXT_SCREEN_MS);
    if (parts.stillSignInScreen()) parts.signedIn(userId);
    await sleep(NO_SCREEN_MS);
    return 'other';
  };
}

// --- Sign in again ----------------------------------------------------------------

// The library stores a new sign-in as soon as the server answers. If that
// answer came after a sign-out, or after the time limit, the session would be
// on the phone after all, perhaps in place of the next person's. So that answer
// can be refused.
//
// Both ways of signing in share the one in supabase.ts, so there is one newest
// attempt on the phone. Only that one can store a session.
//
// On the phone fetch() answers as soon as the headers are there. The body can
// still hang, so it is read here, while the attempt can still be stopped.
async function wholeAnswer(reply: Response): Promise<Response> {
  const { status, statusText, headers } = reply;
  return new Response((await reply.text()) || null, { status, statusText, headers });
}

export function createTakeOver(send: typeof fetch) {
  let current: AbortController | null = null;
  // The newest attempt, or a higher number when it was stopped.
  let newest = 0;

  function stop(): void {
    newest += 1;
    current?.abort();
  }

  return {
    // For createClient: { global: { fetch } }. Only the requests that can end
    // in storing a session are watched.
    fetch: ((input, init) => {
      const url = typeof input === 'string' ? input : 'url' in input ? input.url : input.href;
      const watched = /\/auth\/v1\/(user|token\?grant_type=(refresh_token|password))/.test(url);
      if (!current || !watched) return send(input, init);
      const { signal } = current;
      return new Promise<Response>((resolve, reject) => {
        const stopped = () => reject(new Error('Stopped'));
        if (signal.aborted) return stopped();
        signal.addEventListener('abort', stopped);
        send(input, init)
          .then(wholeAnswer)
          .then(resolve, reject)
          .finally(() => signal.removeEventListener('abort', stopped));
      });
    }) as typeof fetch,
    // At the start of every sign-in: the older ones are over. Give the number
    // to run() and giveUp().
    begin: (): number => {
      stop();
      return newest;
    },
    // work: the library's setSession() or signInWithPassword().
    run: async <T>(
      attempt: number,
      work: () => Promise<T>,
      limitMs = TAKE_OVER_LIMIT_MS,
    ): Promise<T> => {
      if (current || attempt !== newest) throw new Error('Stopped');
      const mine = new AbortController();
      current = mine;
      const timer = setTimeout(() => mine.abort(), limitMs);
      try {
        return await work();
      } finally {
        clearTimeout(timer);
        current = null;
      }
    },
    // This attempt took too long: it stores nothing any more. A newer one is
    // left alone.
    giveUp: (attempt: number): void => {
      if (attempt === newest) stop();
    },
    // No attempt stores anything any more. Call it at every sign-out.
    stop,
  };
}

// A sign-in held in memory only (supabase.ts). The tokens stay in there.
export type OtherSignIn = SignInReply & {
  // Makes it the app's own session. Gives back an error, or null.
  takeOver: () => Promise<unknown>;
  // Ends it on the server. The app's own session is not touched.
  drop: () => void;
};

export type SignInAgainResult = 'done' | 'other_person' | 'signed_out' | SignInProblem;

export function createSignInAgain(parts: {
  signOutFinished: () => Promise<void>;
  // The next three: see createTakeOver().
  begin: () => number;
  signInElsewhere: (attempt: number, email: string, password: string) => Promise<OtherSignIn>;
  giveUp: (attempt: number) => void;
  readStoredSignIn: () => Promise<StoredSession>;
  sessionReplaced: () => void;
}) {
  // userId: whose visits are open. Only they may go on.
  return async (userId: string, email: string, password: string): Promise<SignInAgainResult> => {
    const attempt = parts.begin();
    let late = false;

    const steps = async (): Promise<SignInAgainResult> => {
      await parts.signOutFinished();
      const other = await parts.signInElsewhere(attempt, email, password);
      if (other.error || other.userId === null) return sortSignInError(other.error);
      if (other.userId !== userId) {
        other.drop();
        return 'other_person';
      }
      // They can have signed out meanwhile. And after the time limit the
      // screen has already said that it did not work.
      await parts.signOutFinished();
      const stored = await parts.readStoredSignIn();
      const theirs =
        stored.kind === 'unreadable' || (stored.kind === 'found' && stored.userId === userId);
      if (!theirs || late) {
        other.drop();
        return 'signed_out';
      }
      const error = await other.takeOver();
      if (error) return sortSignInError(error);
      parts.sessionReplaced();
      return 'done';
    };

    const result = await within(
      steps().catch(() => 'other' as const),
      'no_connection',
      () => {
        late = true;
        parts.giveUp(attempt);
      },
    );
    return result;
  };
}

// --- Sign out ------------------------------------------------------------------------

export type SignOutResult = 'signed_out' | 'blocked' | 'failed';

// Call it AFTER every question to the carer: it can remove the session at once.
export function createSignOut(parts: {
  stopConnection: () => void;
  startConnection: () => void;
  prepareSignOut: (options: { discardDrafts: boolean }) => Promise<number>;
  signOutOnThisPhone: () => Promise<boolean>;
  readStoredSignIn: () => Promise<StoredSession>;
  startSync: () => Promise<void>;
  signedOut: () => void;
}) {
  // Still signed in: sync, saving and the keeper go on.
  async function goOn(): Promise<SignOutResult> {
    await parts.startSync().catch(() => {});
    parts.startConnection();
    return 'failed';
  }

  return async (options: { discardDrafts: boolean }): Promise<SignOutResult> => {
    parts.stopConnection();
    let blocking: number;
    try {
      // Stops new records, lets any save in progress finish, then counts what
      // exists only on this phone, so nothing can slip in between.
      blocking = await parts.prepareSignOut(options);
    } catch {
      return goOn(); // Saving was stopped: startSync() allows it again.
    }
    if (blocking > 0) {
      parts.startConnection();
      return 'blocked';
    }
    if (!(await parts.signOutOnThisPhone().catch(() => false))) {
      // It can say false when the session is gone and only a piece is left.
      // Then nobody is signed in, and sync must stay off.
      const stored = await parts.readStoredSignIn();
      if (stored.kind !== 'none') return goOn();
    }
    // Supabase's own message about it can be missing.
    parts.signedOut();
    return 'signed_out';
  };
}
