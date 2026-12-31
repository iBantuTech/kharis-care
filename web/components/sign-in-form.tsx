'use client';

// The sign-in form (Task 19b). It is drawn only in the browser, so it can never
// be sent by the browser itself with the password in the address.
//
// The password is read once, at the press of the button. It is never kept in
// React, and the field is emptied after a failure.

import { type FormEvent, useRef, useState } from 'react';

import type { SignIn, SignInProblem } from '@/lib/sign-in';
import { MESSAGES } from '@/lib/words';

import { Button, FIELD, Notice, Problem } from './ui';

const PROBLEMS: Record<SignInProblem | 'unusable', string> = {
  wrong: MESSAGES.wrongEmailOrPassword,
  too_many: MESSAGES.tooManyTries,
  no_connection: MESSAGES.signInNoConnection,
  unusable: MESSAGES.browserUnusable,
  unknown: MESSAGES.readFailed,
};

type Props = {
  signIn: Pick<SignIn<unknown>, 'signIn'>;
  // Why the last sign-in ended, or null.
  why: string | null;
  onSignedIn: () => void;
};

export function SignInForm({ signIn, why, onSignedIn }: Props) {
  const password = useRef<HTMLInputElement>(null);
  // Set in the click itself: React draws the button "off" a moment later.
  const running = useRef(false);
  const [busy, setBusy] = useState(false);
  const [problem, setProblem] = useState<string | null>(null);

  async function send(event: FormEvent<HTMLFormElement>) {
    event.preventDefault();
    if (running.current) return;
    running.current = true;
    const typed = new FormData(event.currentTarget);
    setBusy(true);
    setProblem(null);
    const { kind } = await signIn.signIn(
      String(typed.get('email')).trim(),
      String(typed.get('password')),
    );
    // The page is on its way to the start address.
    if (kind === 'left') return;
    if (kind === 'signed_in') return onSignedIn();
    running.current = false;
    setBusy(false);
    setProblem(PROBLEMS[kind]);
    if (password.current) {
      password.current.value = '';
      password.current.focus();
    }
  }

  return (
    <main className="mx-auto w-full max-w-md p-6">
      <h1 className="text-2xl font-semibold">Kharis Care</h1>
      <div className="mt-4">{why && !problem && <Notice>{why}</Notice>}</div>
      <form onSubmit={send} className="mt-6 space-y-4">
        <label className="block">
          Email
          <input className={FIELD} name="email" type="email" autoComplete="username" required />
        </label>
        <label className="block">
          Password
          <input
            ref={password}
            className={FIELD}
            name="password"
            type="password"
            autoComplete="current-password"
            required
          />
        </label>
        <Problem>{problem}</Problem>
        <Button type="submit" disabled={busy}>
          {busy ? 'Signing in...' : 'Sign in'}
        </Button>
      </form>
    </main>
  );
}
