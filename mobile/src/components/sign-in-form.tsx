// The email and password boxes with their button, for the sign-in screen and
// for "Sign in again" (Task 14b). Nothing here is logged: it holds the
// password.

import { useState } from 'react';
import { Pressable, StyleSheet, Text, TextInput } from 'react-native';

import type { SignInProblem } from '@/lib/account-steps';

import { Button, Notice, useColors } from './ui';

export const SIGN_IN_WORDS: Record<SignInProblem, string> = {
  wrong: 'That email or password is not right.',
  no_connection:
    'No connection. You need the internet to sign in. After that, the app also works without it.',
  server: 'The server did not answer. Please try again in a few minutes.',
  other: 'Sign-in did not work. Please try again.',
};

// onSubmit: gives back the words to show, or null for none. The button works
// again as soon as it ends, so it must always end.
export function SignInForm({
  onSubmit,
}: {
  onSubmit: (email: string, password: string) => Promise<string | null>;
}) {
  const colors = useColors();
  const [email, setEmail] = useState('');
  const [password, setPassword] = useState('');
  const [showPassword, setShowPassword] = useState(false);
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState<string | null>(null);

  async function submit() {
    if (busy) return;
    // Logins are stored in lower case; some keyboards capitalise the first
    // letter anyway. The password is never changed or trimmed.
    const trimmedEmail = email.trim().toLowerCase();
    if (!trimmedEmail || !password) {
      setError('Please enter your email and password.');
      return;
    }
    setBusy(true);
    setError(null);
    setError(await onSubmit(trimmedEmail, password).catch(() => SIGN_IN_WORDS.other));
    setBusy(false);
  }

  const input = [styles.input, { color: colors.text, borderColor: colors.border }];
  return (
    <>
      <Text style={[styles.label, { color: colors.text }]}>Email</Text>
      <TextInput
        style={input}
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
        style={input}
        value={password}
        onChangeText={setPassword}
        secureTextEntry={!showPassword}
        autoCapitalize="none"
        autoCorrect={false}
        autoComplete="password"
        textContentType="password"
        editable={!busy}
        returnKeyType="go"
        onSubmitEditing={submit}
        accessibilityLabel="Password"
      />
      <Pressable
        onPress={() => setShowPassword((shown) => !shown)}
        accessibilityRole="switch"
        accessibilityState={{ checked: showPassword }}
        style={styles.toggle}>
        <Text style={[styles.toggleText, { color: colors.action }]}>
          {showPassword ? 'Hide password' : 'Show password'}
        </Text>
      </Pressable>

      {error ? <Notice kind="problem" text={error} /> : null}
      <Button label={busy ? 'Signing in…' : 'Sign in'} onPress={submit} disabled={busy} />
    </>
  );
}

const styles = StyleSheet.create({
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
});
