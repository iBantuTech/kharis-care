// The sign-in screen, shown when nobody is signed in.
//
// It only signs in with Supabase. Checking the membership and starting sync
// happen in lib/sign-in-flow.ts, which hears the sign-in through Supabase's
// sign-in event and then replaces this screen. Nothing here is logged.
//
// Not decided yet (the user, 2026-12-12): the logo, which will appear on
// this screen, and the background. Plain placeholder styling until then.

import { KeyboardAvoidingView, ScrollView, StyleSheet, Text, View } from 'react-native';
import { SafeAreaView } from 'react-native-safe-area-context';

import { signIn } from '@/lib/app-session';

import { SIGN_IN_WORDS, SignInForm } from './sign-in-form';
import { Notice, useColors } from './ui';

// notice: a message from the app, for example "This account is not active".
export function SignIn({ notice }: { notice?: string | null }) {
  const colors = useColors();
  return (
    <SafeAreaView style={[styles.flex, { backgroundColor: colors.background }]}>
      {/* "padding" on both platforms: the app is drawn edge-to-edge on
          Android, so Android no longer shrinks the screen for the keyboard.
          The scroll view keeps the focused field and the button reachable. */}
      <KeyboardAvoidingView style={styles.flex} behavior="padding">
        <ScrollView
          style={styles.flex}
          contentContainerStyle={styles.scrollContent}
          keyboardShouldPersistTaps="handled">
          <View style={styles.content}>
            {/* The logo goes here once it is decided. */}
            <Text style={[styles.title, { color: colors.text }]}>Kharis Care</Text>
            <Text style={[styles.subtitle, { color: colors.muted }]}>
              Sign in with your work email.
            </Text>
            {notice ? (
              // Read out when it appears.
              <View accessibilityRole="alert">
                <Notice text={notice} />
              </View>
            ) : null}
            <SignInForm
              // When it works, the next screen replaces this one, and
              // "Signing in…" stays until then.
              onSubmit={async (email, password) => SIGN_IN_WORDS[await signIn(email, password)]}
            />
          </View>
        </ScrollView>
      </KeyboardAvoidingView>
    </SafeAreaView>
  );
}

const styles = StyleSheet.create({
  flex: { flex: 1 },
  scrollContent: { flexGrow: 1, justifyContent: 'center', paddingVertical: 24 },
  content: {
    paddingHorizontal: 24,
    gap: 8,
    width: '100%',
    maxWidth: 480,
    alignSelf: 'center',
  },
  title: { fontSize: 32, fontWeight: '700' },
  subtitle: { fontSize: 18, marginBottom: 16 },
});
