// Watches the person's activity and the 30 minutes in this tab (Task 19b).
// The rules are in idle.ts, the shared time in sign-in.ts; this file listens.
//
// Counts: a key, a click, a touch, a scroll. Moving the mouse does not: a
// nudged table must not keep a sign-in open.
//
// The browser's window is passed in, so that the tests need none. Tested in
// web/tests/activity.test.ts.

import type { SignIn } from './sign-in.ts';

const ACTIVITY = ['keydown', 'pointerdown', 'touchstart', 'click', 'scroll', 'submit'];

// Times are compared, not counted, so a late look does no harm.
export const LOOK_EVERY_MS = 5000;

type Watched = Pick<SignIn<unknown>, 'watch' | 'activity'>;

// warn(true) in the last minute, warn(false) when somebody was active again, in
// this tab or another. Returns "stop".
export function watchActivity(
  signIn: Watched,
  page: EventTarget,
  warn: (on: boolean) => void,
  everyMs = LOOK_EVERY_MS,
): () => void {
  // Ends the sign-in by itself when it is over.
  const look = () => {
    const state = signIn.watch();
    warn(state === 'warn');
    return state;
  };

  const active = (event: Event) => {
    signIn.activity();
    if (look() !== 'over') return;
    // The click that wakes a laptop after an hour ends the sign-in and does
    // nothing else: no button is pressed and no form is sent.
    event.preventDefault();
    event.stopImmediatePropagation();
  };

  // capture: before anything on the page hears it.
  const how = { capture: true, passive: false };
  for (const name of ACTIVITY) page.addEventListener(name, active, how);
  // Another tab was active, or signed out.
  page.addEventListener('storage', look);
  page.addEventListener('focus', look);
  const timer = setInterval(look, everyMs);
  look();

  return () => {
    clearInterval(timer);
    for (const name of ACTIVITY) page.removeEventListener(name, active, how);
    page.removeEventListener('storage', look);
    page.removeEventListener('focus', look);
  };
}
