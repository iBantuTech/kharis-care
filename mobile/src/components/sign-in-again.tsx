// "Sign in again" (Task 14b): for a carer whose sign-in could not be renewed.
// It lies over the open screen, which stays as it is behind it, with a note
// that is half typed. Only the same person can go on, and nothing on the phone
// is cleared. The steps are in lib/account-steps.ts. Nothing here is logged.

import { KeyboardAvoidingView, Modal, ScrollView, StyleSheet, Text } from 'react-native';
import { SafeAreaView } from 'react-native-safe-area-context';

import { signInAgain } from '@/lib/app-session';

import { SIGN_IN_WORDS, SignInForm } from './sign-in-form';
import { layout, ScreenHeader, useColors } from './ui';

const WORDS = {
  ...SIGN_IN_WORDS,
  other_person:
    "That is someone else's account. Nothing has changed. " +
    'Please sign in with the account that is open on this phone.',
  signed_out: 'You are no longer signed in on this phone. Please go back.',
};

// userId: whose visits are open.
export function SignInAgain({ userId, onClose }: { userId: string; onClose: () => void }) {
  const colors = useColors();

  async function submit(email: string, password: string): Promise<string | null> {
    const result = await signInAgain(userId, email, password);
    if (result !== 'done') return WORDS[result];
    onClose();
    return null;
  }

  return (
    <Modal animationType="slide" onRequestClose={onClose}>
      <SafeAreaView style={[layout.screen, { backgroundColor: colors.background }]}>
        <KeyboardAvoidingView style={styles.flex} behavior="padding">
          <ScrollView contentContainerStyle={layout.content} keyboardShouldPersistTaps="handled">
            <ScreenHeader title="Sign in again" onBack={onClose} />
            <Text style={[layout.text, { color: colors.text }]}>
              Your work is saved on this phone. Sign in again so that it can be sent.
            </Text>
            <SignInForm onSubmit={submit} />
          </ScrollView>
        </KeyboardAvoidingView>
      </SafeAreaView>
    </Modal>
  );
}

const styles = StyleSheet.create({ flex: { flex: 1 } });
