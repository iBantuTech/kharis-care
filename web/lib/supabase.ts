// The only file that makes a Supabase connection and touches the browser's
// storage (Task 19b). The steps of signing in and out are in sign-in.ts; this
// file gives them the server and the browser.
//
// Only the public (publishable) key. What protects the data is the database,
// which reads the person's sign-in. Never a service or secret key here.
//
// Nothing here logs. A failed answer is turned into a word, never passed on:
// it could quote a token or an email. Tested in web/tests/supabase.test.ts.

import { createClient, type SupabaseClient } from '@supabase/supabase-js';

import {
  createSignIn,
  type Left,
  type Lock,
  type Page,
  type Server,
  type Session,
  type SignIn,
  type Store,
} from './sign-in.ts';

type Fetch = typeof fetch;

// --- The server -------------------------------------------------------------------------

// The server's clear "this sign-in is over". Anything else that goes wrong at a
// renewal (too many requests, a Wi-Fi login page) is "no answer". The same list
// as mobile/src/lib/session-rules.ts; a test compares them.
export const CLEAR_REFUSALS: readonly string[] = [
  'refresh_token_not_found',
  'refresh_token_already_used',
  'session_not_found',
  'session_expired',
  'user_not_found',
  'user_banned',
];

type LibrarySession = {
  access_token: string;
  refresh_token: string;
  expires_in: number;
  user: { id: string };
};

function toSession(session: LibrarySession): Session {
  return {
    accessToken: session.access_token,
    refreshToken: session.refresh_token,
    livesMs: session.expires_in * 1000,
    userId: session.user.id,
  };
}

export function createServer(url: string, key: string, send: Fetch): Server<SupabaseClient> {
  // For one question about a sign-in, then thrown away. It keeps nothing, so
  // it also remembers no earlier failure.
  async function ask<T>(
    stop: AbortSignal,
    question: (auth: SupabaseClient['auth'], lastStatus: () => number) => Promise<T>,
  ): Promise<T> {
    let status = 0;
    const { auth } = createClient(url, key, {
      auth: {
        persistSession: false,
        autoRefreshToken: false,
        detectSessionInUrl: false,
        // The package warns in the console when two share a name.
        storageKey: `once-${crypto.randomUUID()}`,
      },
      global: {
        fetch: async (input, init) => {
          status = 0;
          const response = await send(input, { ...init, signal: stop });
          status = response.status;
          return response;
        },
      },
    });
    try {
      return await question(auth, () => status);
    } finally {
      await auth.dispose();
    }
  }

  return {
    signIn: (email, password, stop) =>
      ask(stop, async (auth) => {
        const { data, error } = await auth.signInWithPassword({ email, password });
        if (data.session) return { kind: 'session', session: toSession(data.session) };
        if (error?.code === 'invalid_credentials') return { kind: 'wrong' };
        if (error?.status === 429) return { kind: 'too_many' };
        if (error?.name === 'AuthRetryableFetchError') return { kind: 'no_connection' };
        return { kind: 'unknown' };
      }),

    renew: (refreshToken, stop) =>
      ask(stop, async (auth, lastStatus) => {
        const { data, error } = await auth.refreshSession({ refresh_token: refreshToken });
        if (data.session) return { kind: 'session', session: toSession(data.session) };
        const status = lastStatus();
        // For session_not_found the package gives an error without the code. It
        // gives the same error for a good answer without a session in it, which
        // is not a refusal: hence the server's own status.
        const known =
          error?.name === 'AuthSessionMissingError' || CLEAR_REFUSALS.includes(error?.code ?? '');
        return { kind: known && status >= 400 && status < 500 ? 'refused' : 'no_answer' };
      }),

    // local: this one session. Without it, the person's phone is signed out too.
    end: (accessToken, stop) =>
      ask(stop, async (auth) => {
        await auth.admin.signOut(accessToken, 'local');
      }),

    connect: (accessToken) =>
      createClient(url, key, {
        // Every call carries exactly this sign-in, and never none.
        accessToken: async () => accessToken,
        // One view = one call: nothing is ever sent again by itself.
        db: { retry: false },
        global: { fetch: send },
      }),
  };
}

// --- The browser ---------------------------------------------------------------------------

const LOCK_NAME = 'kharis.sign-in';
const LOCK_LIMIT_MS = 20_000;

// One tab at a time, for all tabs of this browser. The browser frees it when a
// tab closes or crashes.
export function browserLock(locks: LockManager, limitMs = LOCK_LIMIT_MS): Lock {
  return async (work) => {
    let started = false;
    try {
      return await locks.request(LOCK_NAME, { signal: AbortSignal.timeout(limitMs) }, () => {
        started = true;
        return work();
      });
    } catch (error) {
      if (started) throw error;
      return null;
    }
  };
}

// Asked for each time: a browser that refuses storage throws already here.
const browserStore: Store = {
  get: (key) => window.localStorage.getItem(key),
  set: (key, value) => window.localStorage.setItem(key, value),
  remove: (key) => window.localStorage.removeItem(key),
  keys: () => Object.keys(window.localStorage),
};

// Why the last sign-in ended travels in the address, as a code. No name, no id.
export function startAddress(why: Left, adding: boolean): string {
  if (why === 'new_sign_in') return '/';
  return `/?left=${why}${adding ? '&adding=1' : ''}`;
}

const whenBlank = new Set<() => void>();

// Called at once when the sign-in ends, so that late answers are thrown away.
// Returns "stop listening".
export function onBlank(listener: () => void): () => void {
  whenBlank.add(listener);
  return () => void whenBlank.delete(listener);
}

const browserPage: Page = {
  seen: () =>
    new Promise((resolve) => {
      if (!document.hidden) return resolve();
      const look = () => {
        if (document.hidden) return;
        document.removeEventListener('visibilitychange', look);
        resolve();
      };
      document.addEventListener('visibilitychange', look);
    }),
  blank: () => {
    // Directly, not through React: it must be gone now.
    document.body.hidden = true;
    for (const listener of whenBlank) listener();
  },
  leave: (why, adding) => window.location.replace(startAddress(why, adding)),
};

function required(name: string, value: string | undefined): string {
  // Names the missing variable only, never a value.
  if (!value) throw new Error(`Missing ${name}. Add it to web/.env.local and build again.`);
  return value;
}

type TabWindow = EventTarget & { location: { reload(): void } };
type TabDocument = EventTarget & { hidden: boolean; body: { hidden: boolean } };

// When somebody comes back to this tab, the 30 minutes are looked at in the
// same moment, not at the next look of activity.ts. For as long as the page is
// open. The window and the document are passed in, for the tests.
export function watchTab(
  signIn: Pick<SignIn<unknown>, 'check' | 'watch'>,
  tab: TabWindow,
  page: TabDocument,
): void {
  // Another tab signed out or in. Only a hint to look at the store ourselves.
  tab.addEventListener('storage', () => signIn.check());
  page.addEventListener('visibilitychange', () => {
    if (!page.hidden) signIn.watch();
  });
  // Back can bring a whole frozen page back, with what was on it.
  tab.addEventListener('pageshow', (event) => {
    if (!(event as PageTransitionEvent).persisted) return;
    page.body.hidden = true;
    tab.location.reload();
  });
}

let one: SignIn<SupabaseClient> | null = null;

// The sign-in of this tab. Only in the browser, after the page has opened.
export function browserSignIn(): SignIn<SupabaseClient> {
  if (one) return one;
  if (typeof window === 'undefined') throw new Error('The sign-in lives in the browser only.');
  // These exact names: Next replaces them at build time.
  const signIn = createSignIn({
    server: createServer(
      required('NEXT_PUBLIC_SUPABASE_URL', process.env.NEXT_PUBLIC_SUPABASE_URL),
      required(
        'NEXT_PUBLIC_SUPABASE_PUBLISHABLE_KEY',
        process.env.NEXT_PUBLIC_SUPABASE_PUBLISHABLE_KEY,
      ),
      (input, init) => fetch(input, init),
    ),
    store: browserStore,
    lock: navigator.locks ? browserLock(navigator.locks) : null,
    page: browserPage,
    now: () => ({ wall: Date.now(), steady: performance.now() }),
    newName: () => crypto.randomUUID(),
  });

  watchTab(signIn, window, document);

  one = signIn;
  return signIn;
}
