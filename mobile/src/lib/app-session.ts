// The one sign-in flow of the app (sign-in-flow.ts), connected to the real
// phone: Supabase, the connection keeper, the local database and the error
// report (Task 14b).
//
// It is shared by every copy of the root screen: "Try again" after an error
// draws the app afresh, but the flow simply goes on.
//
// Nothing here logs anything.

import { useSyncExternalStore } from 'react';

import { createSignIn, createSignInAgain, createSignOut } from './account-steps';
import { onConnection, sessionReplaced, startConnection, stopConnection } from './connection';
import {
  checkMembership,
  clearIdentity,
  IdentityError,
  readSavedIdentity,
  resolveIdentity,
  sendBeforeSignOut,
} from './identity';
import {
  clearLocalData,
  prepareSignOut,
  startSync,
  stopSync,
  wasSignOutChosen,
} from './powersync/database';
import { clearSentryIdentity, setSentryIdentity } from './sentry';
import { createSignInFlow, type SessionView } from './sign-in-flow';
import {
  beginSignIn,
  giveUpSignIn,
  readStoredSignIn,
  signInElsewhere,
  signInWithEmail,
  signOutFinished,
  signOutOnThisPhone,
  stopSignIns,
  supabase,
} from './supabase';

const flow = createSignInFlow({
  readStoredSignIn,
  readSavedIdentity,
  resolveIdentity,
  checkMembership,
  notActiveMessage: new IdentityError('not_active').message,
  sendBeforeSignOut,
  clearIdentity,
  startSync,
  stopSync,
  clearLocalData,
  wasSignOutChosen,
  startConnection,
  stopConnection,
  signOutOnThisPhone,
  stopSignIns,
  // Ids only (uuids): never the email or a name.
  setReportIdentity: (identity) =>
    identity
      ? setSentryIdentity(identity.userId, identity.agencyId)
      : clearSentryIdentity(),
});

let started = false;

// Once, after initSentry(). Calling it again does nothing.
export function startSession(): void {
  if (started) return;
  started = true;
  // Before the keeper can start: it does not repeat a message nobody heard.
  onConnection({ onBack: flow.back, onRefused: flow.refused });
  // Supabase warns not to call Supabase from inside its event handler, so each
  // event is handed on just after. INITIAL_SESSION is not used: with an expired
  // sign-in it only comes when the signal is back. TOKEN_REFRESHED and the rest
  // need nothing: PowerSync asks for the fresh token itself.
  supabase.auth.onAuthStateChange((event, session) => {
    setTimeout(() => {
      if (event === 'SIGNED_OUT') flow.signedOut();
      else if (event === 'SIGNED_IN' && session) flow.signedIn(session.user.id);
    }, 0);
  });
  flow.open();
}

// The three buttons with steps of their own (account-steps.ts).

// The sign-in screen.
export const signIn = createSignIn({
  begin: beginSignIn,
  signIn: async (attempt, email, password) => {
    const { data, error } = await signInWithEmail(attempt, email, password);
    return { userId: data.user?.id ?? null, error };
  },
  giveUp: giveUpSignIn,
  stillSignInScreen: () => flow.view().screen === 'sign_in',
  signedIn: flow.signedIn,
});

// While the app is open and the sign-in could not be renewed.
export const signInAgain = createSignInAgain({
  signOutFinished,
  begin: beginSignIn,
  signInElsewhere,
  giveUp: giveUpSignIn,
  readStoredSignIn,
  sessionReplaced,
});

// Ask the carer everything first: components/use-sign-out.ts.
export const signOut = createSignOut({
  stopConnection,
  startConnection,
  prepareSignOut,
  signOutOnThisPhone,
  readStoredSignIn,
  startSync,
  signedOut: flow.signedOut,
});

// The two buttons of the "not ready" screen.
export const tryAgain = flow.tryAgain;
export const leave = flow.leave;

// Which screen to show.
export function useSessionView(): SessionView {
  return useSyncExternalStore(flow.watch, flow.view);
}
