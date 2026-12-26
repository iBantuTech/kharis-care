// Error reporting to Sentry (Task 12, Spec 16 layer 1).
//
// This file is the whole answer to "what does the phone send to Sentry?".
// Other files only call initSentry(), setSentryIdentity(),
// clearSentryIdentity(), setSentryScreen(), reportRejectedNote(),
// reportRejectedVisitEvent(), reportRejectedTaskAnswer(),
// reportRejectedVisitNote() and reportSignInNotRenewed().
//
// The rule: IDS ONLY. A Sentry event may carry the Supabase user id, the
// agency id, the app version, the device model and OS, the screen's route
// pattern, and the error's type, masked message and stack frames. Never a
// name, email, token, IP address, location, note text, form input, or any
// client, care or pay data.
//
// Scrubbing happens twice:
//   1. Here, before anything leaves the phone: beforeSend rebuilds every
//      event from an allowlist, and beforeBreadcrumb drops all breadcrumbs
//      except screen changes, app lifecycle and network on/off. Both live
//      in sentry-scrub.ts, with the masks.
//   2. In Sentry's organisation settings (server-side data scrubbing,
//      advanced rules with the same patterns, IP addresses never stored).
//
// Native Android crashes do NOT pass through beforeSend (the SDK only
// filters events made in JavaScript). They still carry our ids, because
// the scope is copied to the native side, and layer 2 scrubs them.
//
// Never block care: if the DSN is missing or not an EU host, Sentry stays
// off and the app runs normally. This file never logs to the console.

import * as Sentry from '@sentry/react-native';

import { cleanBreadcrumb, cleanEvent, MAX_TEXT, maskText } from './sentry-scrub.ts';

// The organisation lives in Sentry's EU region; refuse any other host.
const EU_DSN = /^https:\/\/[^@\s]+@[a-z0-9.-]+\.ingest\.de\.sentry\.io\/\d+$/i;

const MAX_BREADCRUMBS = 30;

let started = false;

// Called once, as early as possible (top of app/_layout.tsx).
export function initSentry(): void {
  if (started) return; // Fast refresh in development re-runs modules.
  started = true;

  const dsn = process.env.EXPO_PUBLIC_SENTRY_DSN;
  if (!dsn || !EU_DSN.test(dsn)) return; // Sentry stays off; the app runs normally.

  Sentry.init({
    dsn,
    environment: __DEV__ ? 'development' : 'production',
    // release: set by the SDK from the app's native version.
    initialScope: { tags: { app: 'mobile' } },

    // No automatic personal data. In this SDK it also tells Sentry's
    // server never to infer the IP address (infer_ip: 'never').
    // (The React Native SDK does not take the newer dataCollection option.)
    sendDefaultPii: false,

    // Nothing that can capture what is on screen.
    attachScreenshot: false,
    attachViewHierarchy: false,

    // Off in this task: logs, tracing (no tracesSampleRate), replay (no
    // replay options), release health (sessions would also carry the IP),
    // failed-request capture, client reports.
    enableLogs: false,
    enableAutoSessionTracking: false,
    enableCaptureFailedRequests: false,
    sendClientReports: false,
    spotlight: false,
    // The SDK would otherwise rewrite real fetch error messages in the app.
    enhanceFetchErrorMessages: false,

    // Native crashes are reported (the owner's decision, 2026-12-13), and
    // the user and agency ids are copied to the native side for them.
    enableNativeCrashHandling: true,
    enableNdkScopeSync: true,

    maxBreadcrumbs: MAX_BREADCRUMBS,
    maxValueLength: MAX_TEXT,

    beforeBreadcrumb: (crumb) => cleanBreadcrumb(crumb),
    beforeSend: (event) => cleanEvent(event),
  });
}

// At sign-in, once the identity is known. Ids only: never email or name.
export function setSentryIdentity(userId: string, agencyId: string): void {
  Sentry.setUser({ id: userId });
  Sentry.setTag('agency_id', agencyId);
}

// At sign-out.
export function clearSentryIdentity(): void {
  Sentry.setUser(null);
  Sentry.setTag('agency_id', undefined);
}

// A note (Task 13b), a check-in or check-out (Task 17), or a task answer or
// visit note (Task 18c) was rejected in a way that needs a look from us:
// 'invalid_record' points at a bug in the app, 'not_sent' means the only copy
// is on one phone. A fixed text and the reason
// code: never the record's content, its id or a location. The author's ids
// come with the call, because a deactivated user's records are sent before
// setSentryIdentity() has run.
type RejectedReason = 'invalid_record' | 'not_sent';
type Author = { userId: string; agencyId?: string };

function reportRejected(
  what: 'note' | 'visit event' | 'task answer' | 'visit note',
  reason: RejectedReason,
  author: Author,
): void {
  try {
    // Each kind and reason is its own Sentry issue, so one cannot hide the
    // other's email.
    Sentry.captureMessage(`Rejected ${what}: ${reason}`, {
      level: 'error',
      fingerprint: [`rejected-${what.replace(' ', '-')}`, reason],
      user: { id: author.userId },
      tags: author.agencyId ? { agency_id: author.agencyId } : undefined,
    });
  } catch {
    // Reporting must never get in the way of keeping the record.
  }
}

export function reportRejectedNote(reason: RejectedReason, author: Author): void {
  reportRejected('note', reason, author);
}

export function reportRejectedVisitEvent(reason: RejectedReason, author: Author): void {
  reportRejected('visit event', reason, author);
}

// Task 18c. Ids and the reason code only: never the label, the answer, the
// note's words or the visit.
export function reportRejectedTaskAnswer(reason: RejectedReason, author: Author): void {
  reportRejected('task answer', reason, author);
}

export function reportRejectedVisitNote(reason: RejectedReason, author: Author): void {
  reportRejected('visit note', reason, author);
}

// Task 14b: Supabase answers, but the sign-in cannot be renewed. The short
// error code and the HTTP status only (renewal-filter.ts lets nothing else
// through): never a token or a server text. Once per run of the app.
export function reportSignInNotRenewed(failure: {
  code: string | null;
  status: number | null;
}): void {
  const code = failure.code ?? 'no code';
  const status = failure.status ?? 'no answer';
  try {
    Sentry.captureMessage(`Sign-in not renewed: ${code}, ${status}`, {
      level: 'error',
      fingerprint: ['sign-in-not-renewed', code],
    });
  } catch {
    // Reporting must never get in the way.
  }
}

let lastScreen: string | null = null;

// The route PATTERN (for example "/[id]"), never the real values in it.
export function setSentryScreen(routePattern: string): void {
  const screen = maskText(routePattern) ?? 'unknown';
  if (screen === lastScreen) return;
  lastScreen = screen;
  Sentry.setTag('screen', screen);
  Sentry.addBreadcrumb({ category: 'navigation', message: screen, level: 'info' });
}
