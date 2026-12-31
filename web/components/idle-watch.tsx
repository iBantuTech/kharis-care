'use client';

// The warning in the last of the 30 minutes (Task 19b). Watching is done in
// lib/activity.ts.

import { useEffect, useState } from 'react';

import { watchActivity } from '@/lib/activity';
import type { SignIn } from '@/lib/sign-in';
import { MESSAGES } from '@/lib/words';

import { Button } from './ui';

export function IdleWatch({ signIn }: { signIn: Pick<SignIn<unknown>, 'watch' | 'activity'> }) {
  const [warning, setWarning] = useState(false);
  useEffect(() => watchActivity(signIn, window, setWarning), [signIn]);

  return (
    <div role="alert">
      {warning && (
        // At the bottom: "Sign out" at the top stays free. Over the page, so that
        // nothing moves under somebody's hand when it goes away.
        <div className="fixed inset-x-0 bottom-0 z-50 flex flex-wrap items-center gap-4 border-t-2 border-amber-700 bg-amber-100 p-4">
          <p>{MESSAGES.idleWarning}</p>
          {/* Any key or click will do; this is the obvious one. */}
          <Button>{MESSAGES.idleStay}</Button>
        </div>
      )}
    </div>
  );
}
