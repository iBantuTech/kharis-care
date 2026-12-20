// The root of the app: decides "signed in or not" and hands the local
// database to the screens.
//
// Supabase's sign-in events drive everything here. Supabase warns not to
// call Supabase from inside its event handler, so each event is handled
// just after (setTimeout) and one at a time (a small queue).
//
// Records that exist only on this phone are never deleted (the user's
// decision, 2026-12-12). On sign-out, clearLocalData() clears nothing while
// any wait in the upload queue; a rejected note that was not sent is kept
// while the synced notes are cleared. Either way the identity copy stays.
// Rejected notes the server holds are cleared when the user taps Sign out,
// and kept for that same user when the app signs them out (Task 13b).
//
// Error reporting (Task 12): Sentry starts before anything else, an error
// boundary reports errors thrown while drawing any screen and shows a plain
// fallback, the user and agency ids are set at sign-in and cleared at
// sign-out (or when setting up fails), and the screen tag follows the route
// pattern. What may be sent is decided in lib/sentry.ts.

import { clearSentryIdentity, initSentry, setSentryIdentity, setSentryScreen } from '@/lib/sentry';

import { PowerSyncContext } from '@powersync/react-native';
import * as Sentry from '@sentry/react-native';
import type { AuthChangeEvent, Session } from '@supabase/supabase-js';
import { DarkTheme, DefaultTheme, Stack, ThemeProvider, useSegments } from 'expo-router';
import * as SplashScreen from 'expo-splash-screen';
import { useEffect, useRef, useState } from 'react';
import { ActivityIndicator, Pressable, StyleSheet, Text, useColorScheme, View } from 'react-native';

import { CheckOutPrompt } from '@/components/check-out-prompt';
import { SignIn } from '@/components/sign-in';
import { clearIdentity, IdentityError, resolveIdentity } from '@/lib/identity';
import {
  clearLocalData,
  db,
  startSync,
  stopSync,
  wasSignOutChosen,
} from '@/lib/powersync/database';
import { supabase } from '@/lib/supabase';

initSentry();

SplashScreen.preventAutoHideAsync();

// 'preparing' shows the loading screen ("Getting things ready…" or
// "Signing out…"). At start-up the splash screen does that job instead.
type Phase = 'starting' | 'signed_out' | 'preparing' | 'signed_in';

const GENERIC_PROBLEM = 'Something went wrong while signing in. Please try again.';

// The loading screen stays up at least this long, so it never flickers.
const MIN_LOADING_MS = 500;

const sleep = (ms: number) => new Promise<void>((resolve) => setTimeout(resolve, ms));

// Shared by every copy of RootLayout (the error boundary's Try again makes
// a new copy), so a new copy's work always waits for the old copy's.
// Handles one event at a time, in order.
let queue: Promise<void> = Promise.resolve();
// The user whose identity is resolved and whose sync is running.
let activeUserId: string | null = null;

function RootLayout() {
  const colorScheme = useColorScheme();
  const segments = useSegments();
  const dark = colorScheme === 'dark';
  const [phase, setPhaseState] = useState<Phase>('starting');
  const [notice, setNotice] = useState<string | null>(null);
  const [loadingText, setLoadingText] = useState('');

  // The phase as the event handlers see it (state would be stale there).
  const phaseRef = useRef<Phase>('starting');

  useEffect(() => {
    function setPhase(next: Phase) {
      phaseRef.current = next;
      setPhaseState(next);
    }

    // Runs the work behind the loading screen when `show` is true, for at
    // least MIN_LOADING_MS.
    async function withLoading(show: boolean, text: string, work: () => Promise<void>) {
      if (!show) return work();
      const started = Date.now();
      setLoadingText(text);
      setPhase('preparing');
      try {
        await work();
      } finally {
        const left = MIN_LOADING_MS - (Date.now() - started);
        if (left > 0) await sleep(left);
      }
    }

    async function handleSignedOut() {
      // The loading screen only when someone was actually signed in (not
      // after a refused identity check, and not at start-up).
      const show = phaseRef.current === 'signed_in';
      activeUserId = null;
      // Always, even when unsent notes stay on the phone.
      clearSentryIdentity();
      await withLoading(show, 'Signing out…', async () => {
        try {
          await stopSync();
          // Refuses while notes wait in the upload queue: then everything
          // and the identity copy stay, and only the same user can sign in.
          const keptHeld = await clearLocalData({ keepHeld: !wasSignOutChosen() });
          // While rejected notes stay, so does the record of whose they are.
          // A different user's sign-in clears the held ones first, and is
          // refused while any was not sent (identity.ts).
          if (!keptHeld) await clearIdentity();
        } catch {
          // Keep everything that is left. Nothing is logged here.
        }
      });
      setPhase('signed_out');
    }

    async function handleSession(session: Session | null) {
      if (!session) {
        await handleSignedOut();
        return;
      }
      const userId = session.user.id;
      if (activeUserId === userId) {
        // Already set up (a repeat event, or a new copy after Try again):
        // just show the app.
        setPhase('signed_in');
        return;
      }
      try {
        // Just signed in: show the loading screen. At start-up the splash
        // screen is still up, so no loading screen.
        await withLoading(phaseRef.current !== 'starting', 'Getting things ready…', async () => {
          const identity = await resolveIdentity(userId);
          // Ids only (uuids): never the email or a name.
          setSentryIdentity(identity.userId, identity.agencyId);
          await startSync();
        });
        activeUserId = userId;
        setNotice(null);
        setPhase('signed_in');
      } catch (e) {
        // Setting up failed: take the ids back now, not when the sign-out
        // event arrives.
        clearSentryIdentity();
        setNotice(e instanceof IdentityError ? e.message : GENERIC_PROBLEM);
        // Sign out on this phone only (works offline). This fires a
        // SIGNED_OUT event, which runs handleSignedOut through the queue.
        await supabase.auth.signOut({ scope: 'local' });
        setPhase('signed_out');
      }
    }

    function handleEvent(event: AuthChangeEvent, session: Session | null) {
      if (event === 'SIGNED_OUT') return handleSignedOut();
      if (event === 'INITIAL_SESSION' || event === 'SIGNED_IN') return handleSession(session);
      // TOKEN_REFRESHED and the rest: nothing to do. PowerSync asks for
      // the fresh token itself.
      return Promise.resolve();
    }

    const { data } = supabase.auth.onAuthStateChange((event, session) => {
      setTimeout(() => {
        queue = queue
          .then(() => handleEvent(event, session))
          .catch(() => {
            // Never let one failed event stop the queue.
          });
      }, 0);
    });

    return () => data.subscription.unsubscribe();
  }, []);

  useEffect(() => {
    if (phase !== 'starting') SplashScreen.hideAsync();
  }, [phase]);

  // The screen tag on error reports: the route PATTERN (segments such as
  // "[id]" stay as written), never real values. Sign-in and the loading
  // screen are not routes, so they get fixed names.
  const routePattern = '/' + segments.join('/');
  useEffect(() => {
    if (phase === 'signed_out') setSentryScreen('sign-in');
    else if (phase === 'preparing') setSentryScreen('loading');
    else if (phase === 'signed_in') setSentryScreen(routePattern);
  }, [phase, routePattern]);

  // The splash screen stays up until we know whether a session exists.
  if (phase === 'starting') return null;

  return (
    <ThemeProvider value={colorScheme === 'dark' ? DarkTheme : DefaultTheme}>
      {phase === 'signed_in' ? (
        <PowerSyncContext.Provider value={db}>
          <Stack screenOptions={{ headerShown: false }} />
          <CheckOutPrompt />
        </PowerSyncContext.Provider>
      ) : phase === 'preparing' ? (
        <View
          style={[styles.loading, { backgroundColor: dark ? '#000000' : '#ffffff' }]}
          accessibilityLiveRegion="polite">
          <ActivityIndicator size="large" color={dark ? '#8ab4ff' : '#1f5fbf'} />
          <Text style={[styles.loadingText, { color: dark ? '#f2f2f2' : '#111111' }]}>
            {loadingText}
          </Text>
        </View>
      ) : (
        <SignIn notice={notice} />
      )}
    </ThemeProvider>
  );
}

// Shown instead of the app when a screen throws while drawing. No error
// text: it could hold data. Try again draws the app afresh.
function ErrorFallback({ onRetry }: { onRetry: () => void }) {
  const dark = useColorScheme() === 'dark';
  // If the very first screen throws, RootLayout never hides the splash
  // screen, so the fallback does it (safe when it is already hidden).
  useEffect(() => {
    SplashScreen.hideAsync().catch(() => {});
  }, []);
  return (
    <View style={[styles.loading, { backgroundColor: dark ? '#000000' : '#ffffff' }]}>
      <Text style={[styles.loadingText, { color: dark ? '#f2f2f2' : '#111111' }]}>
        Something went wrong. Everything already saved is still on this phone.
      </Text>
      <Pressable
        accessibilityRole="button"
        onPress={onRetry}
        style={[styles.retry, { backgroundColor: dark ? '#8ab4ff' : '#1f5fbf' }]}>
        <Text style={[styles.retryText, { color: dark ? '#000000' : '#ffffff' }]}>Try again</Text>
      </Pressable>
    </View>
  );
}

// The error boundary reports errors thrown while drawing (React Native
// sends them past Sentry's global handler, so without it they would be
// missed). Sentry.wrap adds Sentry's touch and profiling helpers only.
export default Sentry.wrap(
  Sentry.withErrorBoundary(RootLayout, {
    fallback: ({ resetError }) => <ErrorFallback onRetry={resetError} />,
  }),
);

const styles = StyleSheet.create({
  loading: { flex: 1, alignItems: 'center', justifyContent: 'center', gap: 16, padding: 24 },
  loadingText: { fontSize: 20, fontWeight: '600', textAlign: 'center' },
  retry: { minHeight: 48, paddingHorizontal: 24, borderRadius: 8, alignItems: 'center', justifyContent: 'center' },
  retryText: { fontSize: 18, fontWeight: '600' },
});
