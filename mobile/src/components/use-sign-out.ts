// "Sign out", for every screen that has the button (Task 14b): asks the
// questions, then runs the steps (lib/account-steps.ts) and says when they did
// not work. All questions come first: once the steps begin, the session can be
// gone at once. Nothing here is logged.

import { useStatus } from '@powersync/react-native';
import { useRef, useState } from 'react';
import { Alert } from 'react-native';

import { signOut } from '@/lib/app-session';
import { draftCount } from '@/lib/powersync/database';
import { SIGN_OUT_FAILED } from '@/lib/sign-in-flow';

// true: the carer goes on.
function ask(question: string, yes: string): Promise<boolean> {
  return new Promise((resolve) => {
    Alert.alert('Sign out', question, [
      { text: 'Go back', style: 'cancel', onPress: () => resolve(false) },
      { text: yes, style: 'destructive', onPress: () => resolve(true) },
    ]);
  });
}

export function useSignOut() {
  const { connected } = useStatus();
  const [busy, setBusy] = useState(false);
  const [problem, setProblem] = useState<string | null>(null);
  // Known at once, also to a second tap before the screen is drawn again.
  const running = useRef(false);

  async function askThenSignOut(): Promise<void> {
    setProblem(null);
    if (
      !connected &&
      !(await ask('You need the internet to sign in again. Sign out anyway?', 'Sign out'))
    ) {
      return;
    }
    // A note being typed that was never saved. If this count fails, the steps
    // count again, and stop.
    const drafts = await draftCount().catch(() => 0);
    const question =
      drafts === 1
        ? 'You have a note you have not saved. Delete it and sign out?'
        : `You have ${drafts} notes you have not saved. Delete them and sign out?`;
    if (drafts > 0 && !(await ask(question, 'Delete and sign out'))) return;

    if (running.current) return;
    running.current = true;
    setBusy(true);
    const result = await signOut({ discardDrafts: drafts > 0 });
    // When it worked, the sign-in screen takes over.
    if (result === 'blocked') {
      setProblem('You cannot sign out yet. Something is still only on this phone.');
    } else if (result === 'failed') {
      setProblem(SIGN_OUT_FAILED);
    }
    running.current = false;
    setBusy(false);
  }

  return { busy, problem, signOut: () => void askThenSignOut() };
}
