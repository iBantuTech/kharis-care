'use client';

// DEVELOPMENT ONLY (Task 12): buttons that send deliberate test errors to
// Sentry, to prove reporting and scrubbing on the web app.
//
// The .dev.tsx ending means only the development server builds this page
// (see next.config.ts); a production build never contains it.
//
// FAKE DATA ONLY. Nothing here is real.

import * as Sentry from '@sentry/nextjs';
import { useState } from 'react';

const FAKE_DATA_MESSAGE =
  'Kharis test error with fake data: email test.person@test.local, ' +
  'jwt eyJhbGciOiJub25lIn0.eyJzdWIiOiJmYWtlIn0.ZmFrZQ, Bearer fakebearer123, ' +
  'access_token=fake-value-1, link https://example.test/callback?access_token=fake-123, ' +
  'NI QQ 12 34 56 C, Failing row contains (fake note text)';

// Throws while drawing, so Next.js shows app/global-error.tsx.
function CrashWhileDrawing(): never {
  throw new Error('Kharis test error (web, page crash)');
}

export default function SentryTestPage() {
  const [info, setInfo] = useState('');
  const [crash, setCrash] = useState(false);

  function sendPlain() {
    const id = Sentry.captureException(new Error('Kharis test error (web)'));
    setInfo(`Sent. Event id ${id}`);
  }

  function sendFakeData() {
    console.log('FAKE-CONSOLE-MARKER fake note text that must not reach Sentry');
    const id = Sentry.captureException(new Error(FAKE_DATA_MESSAGE));
    setInfo(`Sent. Event id ${id}`);
  }

  function throwUnhandled() {
    setTimeout(() => {
      throw new Error('Kharis test error (web, unhandled)');
    }, 0);
    setInfo('Thrown. Check Sentry.');
  }

  async function serverError() {
    try {
      const response = await fetch('/dev/sentry-test/boom', { method: 'POST' });
      setInfo(`Server answered ${response.status}. Check Sentry.`);
    } catch {
      setInfo('No answer from the server.');
    }
  }

  return (
    <main style={{ padding: 24, display: 'flex', flexDirection: 'column', gap: 12, maxWidth: 480 }}>
      <h1>Sentry tests (development only)</h1>
      <button type="button" onClick={sendPlain}>
        Send a test error
      </button>
      <button type="button" onClick={sendFakeData}>
        Send a test error with fake personal data
      </button>
      <button type="button" onClick={throwUnhandled}>
        Throw an unhandled error
      </button>
      <button type="button" onClick={() => setCrash(true)}>
        Crash the page
      </button>
      <button type="button" onClick={serverError}>
        Cause a server error
      </button>
      {info ? <p>{info}</p> : null}
      {crash ? <CrashWhileDrawing /> : null}
    </main>
  );
}
