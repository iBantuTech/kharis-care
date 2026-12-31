// What the whole page shows: the sign-in form, "checking", a problem, or the
// app (Task 19b). Nothing of the app is drawn before the server has said who
// this is and that they may be here.
//
// One for the whole page. React may draw twice; the check is still made once.
// It is never repeated by itself: only by "Try again".
//
// No React here. components/session-gate.tsx draws it. Tested in
// web/tests/session.test.ts.

import type { ManagerApi, Me } from './manager-api.ts';
import type { SignIn } from './sign-in.ts';

export type SessionState =
  // Before the browser has looked for a sign-in. Also what the server draws.
  | { kind: 'opening' }
  | { kind: 'sign_in' }
  | { kind: 'checking' }
  // Could not check. Not let in, and not signed out.
  | { kind: 'problem'; words: string }
  | { kind: 'ready'; me: Me }
  // The sign-in has ended; the page is on its way out. Nothing is drawn again.
  | { kind: 'gone' };

export type Session = {
  state(): SessionState;
  // For React: called after every change. Returns "stop".
  listen(listener: () => void): () => void;
  open(): void;
  // After the form has signed somebody in, and for "Try again".
  check(): void;
  end(): void;
};

// identify: who the error reports are about (ids only), or null for nobody.
export function createSession(
  signIn: Pick<SignIn<unknown>, 'signedIn'>,
  api: Pick<ManagerApi, 'whoAmI'>,
  identify: (me: Me | null) => void,
): Session {
  let state: SessionState = { kind: 'opening' };
  const listeners = new Set<() => void>();
  const stop = new AbortController();

  function become(next: SessionState): void {
    // Nothing comes after the end.
    if (state.kind === 'gone') return;
    state = next;
    for (const listener of listeners) listener();
  }

  async function check(): Promise<void> {
    // Not while one is running, and not after a yes or after the end.
    if (['checking', 'ready', 'gone'].includes(state.kind)) return;
    become({ kind: 'checking' });
    const result = await api.whoAmI(stop.signal);
    // null: this tab is leaving.
    if (result === null) return become({ kind: 'gone' });
    if (result.kind !== 'data') return become({ kind: 'problem', words: result.words });
    if (state.kind === 'gone') return;
    identify(result.data);
    become({ kind: 'ready', me: result.data });
  }

  return {
    state: () => state,
    listen(listener) {
      listeners.add(listener);
      return () => void listeners.delete(listener);
    },
    open() {
      if (state.kind !== 'opening') return;
      if (signIn.signedIn()) void check();
      else become({ kind: 'sign_in' });
    },
    check: () => void check(),
    end() {
      stop.abort();
      become({ kind: 'gone' });
      identify(null);
    },
  };
}
