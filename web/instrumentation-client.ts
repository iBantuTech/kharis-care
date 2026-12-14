// Error reporting to Sentry from the BROWSER (Task 12, Spec 16 layer 1).
//
// Next.js runs this file in the browser before the page becomes
// interactive, so errors are caught from the start. What may be sent is
// decided in lib/sentry-scrub.ts; this file only switches Sentry on.
//
// Never block the user: if the DSN is missing or not an EU host, Sentry
// stays off and the site runs normally. This file never logs.
//
// Not here yet: the user id and agency id. The web app has no sign-in
// yet; identity helpers arrive with it.

import * as Sentry from '@sentry/nextjs';

import { cleanBreadcrumb, cleanEvent, EU_DSN, MAX_BREADCRUMBS, MAX_TEXT, maskText } from '@/lib/sentry-scrub';
import { version } from '@/package.json';

// Integrations we never want: tracing (performance) and browser sessions
// (release health). Console lines never become breadcrumbs either.
const UNWANTED_INTEGRATIONS = new Set(['BrowserTracing', 'BrowserSession', 'Console']);

const dsn = process.env.NEXT_PUBLIC_SENTRY_DSN;

if (dsn && EU_DSN.test(dsn)) {
  Sentry.init({
    dsn,
    environment: process.env.NODE_ENV === 'production' ? 'production' : 'development',
    // No Sentry build wrapper (it would bring source-map upload), so we
    // name the release ourselves.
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

    // No tracing (no tracesSampleRate), no session replay (no replay
    // integration), no tunnel, no client reports.
    integrations: (defaults) => defaults.filter((integration) => !UNWANTED_INTEGRATIONS.has(integration.name)),
    sendClientReports: false,

    maxBreadcrumbs: MAX_BREADCRUMBS,
    maxValueLength: MAX_TEXT,

    beforeBreadcrumb: (crumb) => cleanBreadcrumb(crumb),
    beforeSend: (event) => cleanEvent(event),
  });
  setScreen(window.location.pathname); // The first page; later ones below.
}

// The screen tag is the page's path, with no query part, masked.
function setScreen(url: string): void {
  const path = url.split(/[?#]/)[0];
  Sentry.setTag('screen', maskText(path) ?? 'unknown');
}

// Next.js calls this at the start of every page change.
export function onRouterTransitionStart(url: string): void {
  setScreen(url);
}
