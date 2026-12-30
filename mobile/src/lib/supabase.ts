// The app's single Supabase client, and the only way to sign in and out.
//
// The session (access token, refresh token, user) is kept in the phone's
// secure storage: session-store.ts. A failed renewal of it never signs anyone
// out unless the server clearly refuses: renewal-filter.ts (Task 14b).
//
// Always use signOutOnThisPhone(), signInWithEmail() and signInElsewhere()
// from this file. Never call supabase.auth.signOut(), signInWithPassword() or
// setSession() directly: a sign-out could then remove the next person's
// session, or leave one behind.
//
// This file does not start renewing by itself: connection.ts does, and hears
// the results through watchRenewals(). Never import connection.ts here.
// Nothing in this file logs anything: no token or session may reach a log.

import { createClient } from '@supabase/supabase-js';
import * as SecureStore from 'expo-secure-store';

import { createTakeOver, type OtherSignIn, SIGN_IN_LIMIT_MS } from './account-steps.ts';
import { createRenewalFilter, isRenewal, type RenewalResult } from './renewal-filter.ts';
import type { StoredSession } from './session-rules.ts';
import { createSessionStore, sessionStoreKey } from './session-store.ts';

function requireEnv(name: string, value: string | undefined): string {
  if (!value) {
    // Names the missing variable only, never a value.
    throw new Error(`Missing ${name}. Add it to mobile/.env.local and restart Metro.`);
  }
  return value;
}

// EXPO_PUBLIC_ variables must be read with these exact literal names,
// because Expo replaces them at build time.
const supabaseUrl = requireEnv('EXPO_PUBLIC_SUPABASE_URL', process.env.EXPO_PUBLIC_SUPABASE_URL);
const supabaseKey = requireEnv(
  'EXPO_PUBLIC_SUPABASE_PUBLISHABLE_KEY',
  process.env.EXPO_PUBLIC_SUPABASE_PUBLISHABLE_KEY,
);

// --- What came of each renewal --------------------------------------------------

type RenewalListener = (result: RenewalResult) => void;

let renewalListener: RenewalListener | null = null;
// The last result nobody has heard yet.
let unheardResult: RenewalResult | null = null;

// One listener (connection.ts). It gets the last result at once when there
// was one before it started listening. Returns the "stop" function.
export function watchRenewals(listener: RenewalListener): () => void {
  renewalListener = listener;
  const missed = unheardResult;
  unheardResult = null;
  if (missed) listener(missed);
  return () => {
    if (renewalListener === listener) renewalListener = null;
  };
}

// Development builds only (Task 14b): every renewal gets a server error, so
// that "We could not renew your sign-in" can be tested. Nothing is sent. It
// lasts until the app closes. The bundler removes it from a production build.
let devRenewalsFail = false;

export function devFailRenewals(on: boolean): void {
  if (__DEV__) devRenewalsFail = on;
}

export function devAreRenewalsFailing(): boolean {
  return __DEV__ && devRenewalsFail;
}

const renewals = createRenewalFilter(
  (input, init) =>
    __DEV__ && devRenewalsFail && isRenewal(input)
      ? Promise.resolve(new Response('{}', { status: 503 }))
      : fetch(input, init),
  (result) => {
    if (renewalListener) renewalListener(result);
    else unheardResult = result;
  },
  false, // Not known yet: the app has just opened.
);

// connection.ts says whether Supabase can be reached. Until it says yes, a
// renewal waits.
export const setServerThere = renewals.setServerThere;

// So that a late answer to a sign-in can be refused.
const takeOver = createTakeOver(renewals.fetch);

// --- The client -------------------------------------------------------------------

const sessionKey = sessionStoreKey(supabaseUrl);
const sessionStore = createSessionStore(SecureStore, sessionKey);

export const supabase = createClient(supabaseUrl, supabaseKey, {
  auth: {
    storage: sessionStore.storage,
    storageKey: sessionKey,
    persistSession: true,
    // Off: otherwise the library renews while it starts, and everything else
    // waits for that. connection.ts starts it once the server answers.
    autoRefreshToken: false,
    // No web sign-in links on a phone.
    detectSessionInUrl: false,
  },
  global: { fetch: takeOver.fetch },
});

// --- Signing in and out -------------------------------------------------------------

// Whose session is stored on this phone, and until when. Works offline, and
// never returns a token. supabase.auth.getSession() cannot tell "signed out"
// from "no signal".
export function readStoredSignIn(): Promise<StoredSession> {
  return sessionStore.read();
}

// Both ways of signing in: a number from beginSignIn() first, giveUpSignIn()
// with it when it took too long. stopSignIns() ends every attempt.
export const beginSignIn = takeOver.begin;
export const giveUpSignIn = takeOver.giveUp;
export const stopSignIns = takeOver.stop;

// A new sign-in. Waits for a sign-out that is still running, 10 seconds at
// most.
export async function signInWithEmail(attempt: number, email: string, password: string) {
  await sessionStore.signOutFinished();
  return takeOver.run(
    attempt,
    () => supabase.auth.signInWithPassword({ email, password }),
    SIGN_IN_LIMIT_MS,
  );
}

// Waits for a sign-out that is still running, 10 seconds at most.
export const signOutFinished = sessionStore.signOutFinished;

// For "Sign in again": a sign-in in memory only, beside the app's own. Nothing
// stored on the phone changes until takeOver() is called, so we can first see
// who it is.
export async function signInElsewhere(
  attempt: number,
  email: string,
  password: string,
): Promise<OtherSignIn> {
  const other = createClient(supabaseUrl, supabaseKey, {
    auth: {
      storageKey: `${sessionKey}-again`,
      persistSession: false,
      autoRefreshToken: false,
      detectSessionInUrl: false,
    },
  });
  const { data, error } = await other.auth.signInWithPassword({ email, password });
  const { session } = data;
  return {
    userId: session?.user.id ?? null,
    error,
    takeOver: async () => {
      if (!session) return new Error('No session');
      // Stored by the library, in the same place as always.
      const { access_token, refresh_token } = session;
      const taken = await takeOver.run(attempt, () =>
        supabase.auth.setSession({ access_token, refresh_token }),
      );
      return taken.error;
    },
    drop: () => void other.auth.signOut({ scope: 'local' }).catch(() => {}),
  };
}

// Signs out on this phone only. Works offline, and takes 10 seconds at most.
// Call it only AFTER everything that can stop a sign-out (records waiting, the
// question about notes, the offline warning): it can remove the session at
// once. true: the session is gone. false: it did not work and can be tried
// again; nothing on the phone may be cleared then.
export function signOutOnThisPhone(): Promise<boolean> {
  takeOver.stop();
  return sessionStore.signOut(() =>
    renewals.whileSigningOut(() => supabase.auth.signOut({ scope: 'local' })),
  );
}
