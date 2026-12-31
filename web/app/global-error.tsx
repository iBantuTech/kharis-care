'use client'; // Error boundaries must be Client Components.

// The last-resort error screen (Task 12, Spec 16 layer 1; words Task 19b).
//
// When a page crashes while drawing in the browser, Next.js catches the
// error itself to show this screen, so Sentry's global catcher never sees
// it. This component tells Sentry, once. The event goes through the same
// scrubbing as every browser event (instrumentation-client.ts and
// lib/sentry-scrub.ts).
//
// It takes the place of the whole page, so nothing of a client stays on the
// screen. No error text either: the message could hold data. Next.js requires
// the <html> and <body> tags here, because this screen replaces the root layout.

import * as Sentry from '@sentry/nextjs';
import { useEffect } from 'react';

import { Button, PageBody, Problem } from '@/components/ui';
import { MESSAGES } from '@/lib/words';

import './globals.css';

// A full load on purpose: after a crash everything starts fresh.
function startAgain(): void {
  // eslint-disable-next-line @next/next/no-location-assign-relative-destination
  window.location.assign('/');
}

export default function GlobalError({ error, retry }: { error: unknown; retry: () => void }) {
  useEffect(() => {
    Sentry.captureException(error);
  }, [error]);

  return (
    <html lang="en">
      <body>
        <title>Kharis Care</title>
        <PageBody>
          <h1 className="mb-4 text-2xl font-semibold">Kharis Care</h1>
          <Problem>{MESSAGES.pageBroken}</Problem>
          <div className="mt-4 flex flex-wrap gap-4">
            <Button onClick={() => retry()}>Try again</Button>
            <Button look="quiet" onClick={startAgain}>
              Back to the start
            </Button>
          </div>
        </PageBody>
      </body>
    </html>
  );
}
