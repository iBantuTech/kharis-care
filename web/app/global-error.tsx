'use client'; // Error boundaries must be Client Components.

// The last-resort error screen (Task 12, Spec 16 layer 1).
//
// When a page crashes while drawing in the browser, Next.js catches the
// error itself to show this screen, so Sentry's global catcher never sees
// it. This component tells Sentry, once. The event goes through the same
// scrubbing as every browser event (instrumentation-client.ts and
// lib/sentry-scrub.ts).
//
// No error text on screen: the message could hold data. Plain styling
// until the week-2 look and feel. Next.js requires the <html> and <body>
// tags here, because this screen replaces the root layout.

import * as Sentry from '@sentry/nextjs';
import { useEffect } from 'react';

export default function GlobalError({ error, retry }: { error: unknown; retry: () => void }) {
  useEffect(() => {
    Sentry.captureException(error);
  }, [error]);

  return (
    <html lang="en">
      <body>
        <h1>Something went wrong.</h1>
        <button type="button" onClick={() => retry()}>
          Try again
        </button>
      </body>
    </html>
  );
}
