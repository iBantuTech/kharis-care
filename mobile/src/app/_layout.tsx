// The root of the app: shows the screen that fits "signed in or not", and
// hands the local database to the screens.
//
// It decides nothing itself. Who is signed in, who gets signed out and what
// is cleared is decided in lib/sign-in-flow.ts, connected in
// lib/app-session.ts (Task 14b).
//
// Error reporting (Task 12): Sentry starts before anything else, an error
// boundary reports errors thrown while drawing any screen and shows a plain
// fallback, and the screen tag follows the route pattern. What may be sent is
// decided in lib/sentry.ts.

import { initSentry, setSentryScreen } from '@/lib/sentry';

import { PowerSyncContext } from '@powersync/react-native';
import * as Sentry from '@sentry/react-native';
import { DarkTheme, DefaultTheme, Stack, ThemeProvider, useSegments } from 'expo-router';
import * as SplashScreen from 'expo-splash-screen';
import { useEffect } from 'react';
import { ActivityIndicator, Pressable, StyleSheet, Text, useColorScheme, View } from 'react-native';

import { CheckOutPrompt } from '@/components/check-out-prompt';
import { SignIn } from '@/components/sign-in';
import { Button } from '@/components/ui';
import { leave, startSession, tryAgain, useSessionView } from '@/lib/app-session';
import { db } from '@/lib/powersync/database';

initSentry();
SplashScreen.preventAutoHideAsync();
startSession();

function RootLayout() {
  const colorScheme = useColorScheme();
  const segments = useSegments();
  const view = useSessionView();
  const { screen } = view;

  // The splash screen stays up until we know whether someone is signed in.
  useEffect(() => {
    if (screen !== 'starting') SplashScreen.hideAsync();
  }, [screen]);

  // The screen tag on error reports: the route PATTERN (segments such as
  // "[id]" stay as written), never real values. The other screens are not
  // routes, so they get fixed names.
  const routePattern = '/' + segments.join('/');
  useEffect(() => {
    if (screen === 'sign_in') setSentryScreen('sign-in');
    else if (screen === 'loading') setSentryScreen('loading');
    else if (screen === 'not_ready') setSentryScreen('not-ready');
    else if (screen === 'open') setSentryScreen(routePattern);
  }, [screen, routePattern]);

  if (view.screen === 'starting') return null;

  return (
    <ThemeProvider value={colorScheme === 'dark' ? DarkTheme : DefaultTheme}>
      {view.screen === 'open' ? (
        <PowerSyncContext.Provider value={db}>
          <Stack screenOptions={{ headerShown: false }} />
          <CheckOutPrompt />
        </PowerSyncContext.Provider>
      ) : view.screen === 'loading' ? (
        <Loading text={view.text} />
      ) : view.screen === 'not_ready' ? (
        <NotReady message={view.message} busy={view.busy} />
      ) : (
        <SignIn notice={view.notice} />
      )}
    </ThemeProvider>
  );
}

// "Getting things ready…" or "Signing out…". At start-up the splash screen
// does that job instead.
function Loading({ text }: { text: string }) {
  const dark = useColorScheme() === 'dark';
  return (
    <View
      style={[styles.loading, { backgroundColor: dark ? '#000000' : '#ffffff' }]}
      accessibilityLiveRegion="polite">
      <ActivityIndicator size="large" color={dark ? '#8ab4ff' : '#1f5fbf'} />
      <Text style={[styles.loadingText, { color: dark ? '#f2f2f2' : '#111111' }]}>{text}</Text>
    </View>
  );
}

// Signed in, but the app cannot open yet. It also tries again by itself when
// the connection comes back. "Sign out" is the way out for the wrong account.
function NotReady({ message, busy }: { message: string; busy: boolean }) {
  const dark = useColorScheme() === 'dark';
  return (
    <View style={[styles.loading, { backgroundColor: dark ? '#000000' : '#ffffff' }]}>
      <Text
        accessibilityRole="alert"
        style={[styles.loadingText, { color: dark ? '#f2f2f2' : '#111111' }]}>
        {message}
      </Text>
      <Button label={busy ? 'Trying…' : 'Try again'} onPress={tryAgain} disabled={busy} />
      <Button kind="secondary" label="Sign out" onPress={leave} disabled={busy} />
    </View>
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
