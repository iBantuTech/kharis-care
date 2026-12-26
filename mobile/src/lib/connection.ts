// Connects the keeper (connection-keeper.ts) to the real phone: the screen,
// Supabase, PowerSync and the error report (Task 14b).
//
// The keeper decides; this file only passes things on. One keeper for the
// whole app, also when "Try again" draws the app afresh.
//
//   onConnection()     _layout.tsx says what to do on "we are back" and when
//                      the server has ended the sign-in
//   startConnection()  someone is signed in, or a sign-out did not go ahead
//   stopConnection()   before a sign-out begins
//
// Never import this file from supabase.ts, database.ts or connector.ts: they
// would import each other in a circle. Nothing here logs anything.

import type { SyncStatus } from '@powersync/react-native';
import { useSyncExternalStore } from 'react';
import { AppState, type AppStateStatus } from 'react-native';

import { askHealth, type ConnectionState, createConnectionKeeper } from './connection-keeper';
import { setSessionQuestion } from './powersync/connector';
import { db, reconnectSync } from './powersync/database';
import { reportSignInNotRenewed } from './sentry';
import { readStoredSignIn, setServerThere, supabase, watchRenewals } from './supabase';

export type ConnectionHandlers = {
  // Supabase answers and the sign-in is good. Once per outage.
  onBack: () => void;
  // The server has ended this sign-in. The keeper has stopped. code: short,
  // never a server text.
  onRefused: (code: string) => void;
};

let handlers: ConnectionHandlers | null = null;

const keeper = createConnectionKeeper({
  // supabase.ts has checked already that both values are there.
  checkHealth: (signal) =>
    askHealth(
      (input, init) => fetch(input, init),
      process.env.EXPO_PUBLIC_SUPABASE_URL ?? '',
      process.env.EXPO_PUBLIC_SUPABASE_PUBLISHABLE_KEY ?? '',
      signal,
    ),
  readStoredSession: readStoredSignIn,
  askForSession: () => supabase.auth.getSession(),
  setServerThere,
  startAutoRenewal: () => supabase.auth.startAutoRefresh(),
  stopAutoRenewal: () => supabase.auth.stopAutoRefresh(),
  reconnectSync,
  onBack: () => handlers?.onBack(),
  onRefused: (code) => handlers?.onRefused(code),
  reportNotRenewed: reportSignInNotRenewed,
});

// Uploads and sync ask the keeper before they ask for the session. Handed over,
// because connector.ts cannot import this file.
setSessionQuestion(keeper.mayAskForSession);

// --- What the phone tells the keeper ---------------------------------------------

// Not known yet (undefined) also changes nothing: the first change follows.
function screenIs(state: string | null | undefined): void {
  if (state === 'active') keeper.setOnScreen(true);
  else if (state === 'background') keeper.setOnScreen(false);
  // Others ('inactive' on an iPhone: a question or the app switcher is over
  // the app for a moment) change nothing.
}

function screenChanged(state: AppStateStatus): void {
  screenIs(state);
  // The keeper connects sync only once per outage. If that one try failed,
  // this is the next. It does nothing when it is not needed.
  if (state === 'active') reconnectSync();
}

function syncIs({ connected, connecting }: SyncStatus): void {
  keeper.syncChanged({ connected, connecting });
}

let listening = false;

// --- For the rest of the app --------------------------------------------------------

// Call before startConnection(). A later call replaces the earlier handlers.
export function onConnection(next: ConnectionHandlers): void {
  handlers = next;
}

// Call as soon as a sign-in is known, before anything that needs the session:
// until the keeper runs, a renewal waits. Calling it twice is harmless.
export function startConnection(): void {
  // How things are now: the listeners below only hear later changes.
  screenIs(AppState.currentState);
  syncIs(db.currentStatus);
  keeper.start();
  if (listening) return;
  listening = true;
  AppState.addEventListener('change', screenChanged);
  db.registerListener({ statusChanged: syncIs });
  watchRenewals(keeper.renewalResult);
}

export const stopConnection = keeper.stop;

// After "Sign in again" has stored a new session.
export const sessionReplaced = keeper.sessionReplaced;

// Ask this before anything that needs the session (getSession(), rpc(),
// from()). false: do not ask now, it could wait for hours.
export const mayAskForSession = keeper.mayAskForSession;

// For the screens: 'ok', 'no_connection' or 'not_renewed'.
export function useConnectionState(): ConnectionState {
  return useSyncExternalStore(keeper.watch, keeper.state);
}
