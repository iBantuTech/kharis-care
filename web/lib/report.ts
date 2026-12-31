// What the web app tells Sentry by itself (Task 19b): who is signed in, by ids
// only, and that a call failed in a way we do not know. sentry-scrub.ts cleans
// every report once more.
//
// Reporting must never get in the way of the page: an error here goes nowhere.

import * as Sentry from '@sentry/nextjs';

import type { Me } from './manager-api';

export function identify(me: Me | null): void {
  try {
    Sentry.setUser(me && { id: me.userId });
    Sentry.setTag('agency_id', me?.agencyId);
  } catch {
    // See above.
  }
}

// call and code come from manager-api.ts: our own name for the call, and a
// short code of the server. Each pair is one issue in Sentry.
export function reportFailedCall(call: string, code: string): void {
  try {
    Sentry.captureMessage(`Call failed: ${call} (${code})`, {
      level: 'error',
      fingerprint: ['call-failed', call, code],
    });
  } catch {
    // See above.
  }
}
