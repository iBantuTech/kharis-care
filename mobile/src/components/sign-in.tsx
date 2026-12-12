// The sign-in screen, shown when nobody is signed in.
//
// It only signs in with Supabase. Checking the membership and starting sync
// happen in app/_layout.tsx, which hears the sign-in through Supabase's
// sign-in event. Nothing here is logged: this screen holds the password.
//
// Not decided yet (the user, 2026-12-12): the logo, which will appear on
// this screen, and the background. Plain placeholder styling until then.

import { isAuthRetryableFetchError } from '@supabase/supabase-js';
import { useState } from 'react';
import {
  KeyboardAvoidingView,
  Pressable,
  ScrollView,
  StyleSheet,
  Text,
  TextInput,
  useColorScheme,
  View,
} from 'react-native';
import { SafeAreaView } from 'react-native-safe-area-context';

import { supabase } from '@/lib/supabase';

type Props = {
  // A message from the app, for example "This account is not active".
  notice?: string | null;
};

const MESSAGES = {
  wrong: 'That email or password is not right.',
  unreachable:
    'Could not reach the server. Check your internet connection. ' +
    'If you are online, the server may be waking up: please try again in a few minutes.',
  other: 'Sign-in did not work. Please try again.',
  missing: 'Please enter your email and password.',
};

export function SignIn({ notice }: Props) {
  const dark = useColorScheme() === 'dark';
  const colors = dark ? darkColors : lightColors;

  const [email, setEmail] = useState('');
  const [password, setPassword] = useState('');
  const [showPassword, setShowPassword] = useState(false);
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState<string | null>(null);

  async function handleSignIn() {
    if (busy) return;
    // Logins are stored in lower case; some keyboards capitalise the first
    // letter anyway. The password is never changed or trimmed.
    const trimmedEmail = email.trim().toLowerCase();
    if (!trimmedEmail || !password) {
      setError(MESSAGES.missing);
      return;
    }
    setBusy(true);
    setError(null);
    try {
      const { error: authError } = await supabase.auth.signInWithPassword({
        email: trimmedEmail,
        password,
      });
      if (!authError) {
        // Success: keep "Signing in…" until _layout.tsx replaces this
        // screen with the loading screen.
        setPassword('');
        return;
      }
      setBusy(false);
      if (authError.code === 'invalid_credentials') {
        setError(MESSAGES.wrong);
      } else if (
        isAuthRetryableFetchError(authError) ||
        authError.status === 0 ||
        (authError.status ?? 0) >= 500
      ) {
        setError(MESSAGES.unreachable);
      } else {
        setError(MESSAGES.other);
      }
    } catch {
      setBusy(false);
      setError(MESSAGES.unreachable);
    }
  }

  return (
    <SafeAreaView style={[styles.screen, { backgroundColor: colors.background }]}>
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
            <Text style={[styles.message, styles.notice]} accessibilityRole="alert">
              {notice}
            </Text>
          ) : null}

          <Text style={[styles.label, { color: colors.text }]}>Email</Text>
          <TextInput
            style={[styles.input, { color: colors.text, borderColor: colors.border }]}
            value={email}
            onChangeText={setEmail}
            keyboardType="email-address"
            autoCapitalize="none"
            autoCorrect={false}
            autoComplete="email"
            textContentType="username"
            editable={!busy}
            returnKeyType="next"
            accessibilityLabel="Email"
          />

          <Text style={[styles.label, { color: colors.text }]}>Password</Text>
          <TextInput
            style={[styles.input, { color: colors.text, borderColor: colors.border }]}
            value={password}
            onChangeText={setPassword}
            secureTextEntry={!showPassword}
            autoCapitalize="none"
            autoCorrect={false}
            autoComplete="password"
            textContentType="password"
            editable={!busy}
            returnKeyType="go"
            onSubmitEditing={handleSignIn}
            accessibilityLabel="Password"
          />
          <Pressable
            onPress={() => setShowPassword((shown) => !shown)}
            accessibilityRole="switch"
            accessibilityState={{ checked: showPassword }}
            style={styles.toggle}>
            <Text style={[styles.toggleText, { color: colors.link }]}>
              {showPassword ? 'Hide password' : 'Show password'}
            </Text>
          </Pressable>

          {error ? (
            <Text style={[styles.message, styles.error]} accessibilityRole="alert">
              {error}
            </Text>
          ) : null}

          <Pressable
            onPress={handleSignIn}
            disabled={busy}
            accessibilityRole="button"
            accessibilityState={{ disabled: busy }}
            style={({ pressed }) => [
              styles.button,
              (busy || pressed) && styles.buttonDimmed,
            ]}>
            <Text style={styles.buttonText}>{busy ? 'Signing in…' : 'Sign in'}</Text>
          </Pressable>
        </View>
        </ScrollView>
      </KeyboardAvoidingView>
    </SafeAreaView>
  );
}

const lightColors = {
  background: '#ffffff',
  text: '#111111',
  muted: '#555555',
  border: '#888888',
  link: '#1f5fbf',
};
const darkColors = {
  background: '#000000',
  text: '#f2f2f2',
  muted: '#bbbbbb',
  border: '#777777',
  link: '#8ab4ff',
};

const styles = StyleSheet.create({
  screen: { flex: 1 },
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
  label: { fontSize: 18, fontWeight: '600', marginTop: 8 },
  input: {
    minHeight: 56,
    borderWidth: 1,
    borderRadius: 8,
    paddingHorizontal: 16,
    fontSize: 18,
  },
  // A tall tap area even though the text is small.
  toggle: { minHeight: 48, justifyContent: 'center', alignSelf: 'flex-start' },
  toggleText: { fontSize: 17, fontWeight: '600' },
  message: { fontSize: 17, padding: 12, borderRadius: 8, marginTop: 8 },
  notice: { backgroundColor: '#fff4d6', color: '#5c4400' },
  error: { backgroundColor: '#fde2e2', color: '#8a1111' },
  button: {
    minHeight: 56,
    marginTop: 16,
    borderRadius: 8,
    backgroundColor: '#1f5fbf',
    alignItems: 'center',
    justifyContent: 'center',
  },
  buttonDimmed: { opacity: 0.6 },
  buttonText: { color: '#ffffff', fontSize: 20, fontWeight: '700' },
});
