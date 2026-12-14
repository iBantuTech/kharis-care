// Error reporting to Sentry from the SERVER (Task 12, Spec 16 layer 1).
//
// Next.js calls register() once when a server instance starts (Node or
// edge runtime), and onRequestError() whenever a server request fails:
// server-side page rendering, route handlers, server actions. The browser
// side is instrumentation-client.ts. What may be sent is decided in
// lib/sentry-scrub.ts (the same rules for both).
//
// Never block the user: if the DSN is missing or not an EU host, Sentry
// stays off and the site runs normally. This file never logs.

import * as Sentry from '@sentry/nextjs';

import { cleanBreadcrumb, cleanEvent, EU_DSN, MAX_BREADCRUMBS, MAX_TEXT } from '@/lib/sentry-scrub';
import { version } from '@/package.json';

// Console lines never become breadcrumbs, and no session counts are kept
// (ProcessSession, and the request sessions inside Http). Tracing stays off
// because no tracesSampleRate is set.
const UNWANTED_INTEGRATIONS = new Set(['Console', 'ProcessSession', 'Http']);

export function register(): void {
  const dsn = process.env.NEXT_PUBLIC_SENTRY_DSN;
  if (!dsn || !EU_DSN.test(dsn)) return;

  Sentry.init({
    dsn,
    environment: process.env.NODE_ENV === 'production' ? 'production' : 'development',
    release: `kharis-care-web@${version}`,
    initialScope: { tags: { app: 'web' } },

    // No automatic personal data of any kind.
    dataCollection: {
      userInfo: false,
      cookies: false,
      httpHeaders: false,
      httpBodies: [],
      urlQueryParams: false,
      graphQL: { document: false, variables: false },
      stackFrameVariables: false,
    },

    integrations: (defaults) => {
      const kept = defaults.filter((integration) => !UNWANTED_INTEGRATIONS.has(integration.name));
      // Http keeps each request's errors apart; put it back on Node with
      // sessions off. (The edge runtime has no Http integration.)
      if (process.env.NEXT_RUNTIME === 'nodejs') {
        kept.push(Sentry.httpIntegration({ disableIncomingRequestSpans: true, sessions: false }));
      }
      return kept;
    },
    sendClientReports: false,

    maxBreadcrumbs: MAX_BREADCRUMBS,
    maxValueLength: MAX_TEXT,

    beforeBreadcrumb: (crumb) => cleanBreadcrumb(crumb),
    beforeSend: (event) => cleanEvent(event),
  });
}

// Every failed server request goes to Sentry, through the same scrubbing.
export const onRequestError = Sentry.captureRequestError;
