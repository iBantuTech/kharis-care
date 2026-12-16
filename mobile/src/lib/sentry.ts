// Error reporting to Sentry (Task 12, Spec 16 layer 1).
//
// This file is the whole answer to "what does the phone send to Sentry?".
// Other files only call initSentry(), setSentryIdentity(),
// clearSentryIdentity(), setSentryScreen() and reportRejectedNote().
//
// The rule: IDS ONLY. A Sentry event may carry the Supabase user id, the
// agency id, the app version, the device model and OS, the screen's route
// pattern, and the error's type, masked message and stack frames. Never a
// name, email, token, IP address, note text, form input, or any client,
// care or pay data.
//
// Scrubbing happens twice:
//   1. Here, before anything leaves the phone: beforeSend rebuilds every
//      event from an allowlist, and beforeBreadcrumb drops all breadcrumbs
//      except screen changes, app lifecycle and network on/off.
//   2. In Sentry's organisation settings (server-side data scrubbing,
//      advanced rules with the same patterns, IP addresses never stored).
//
// Native Android crashes do NOT pass through beforeSend (the SDK only
// filters events made in JavaScript). They still carry our ids, because
// the scope is copied to the native side, and layer 2 scrubs them.
//
// Never block care: if the DSN is missing or not an EU host, Sentry stays
// off and the app runs normally. This file never logs to the console.

import type { Breadcrumb, ErrorEvent, StackFrame } from '@sentry/react-native';
import * as Sentry from '@sentry/react-native';

// The organisation lives in Sentry's EU region; refuse any other host.
const EU_DSN = /^https:\/\/[^@\s]+@[a-z0-9.-]+\.ingest\.de\.sentry\.io\/\d+$/i;

const MAX_TEXT = 300;
const MAX_BREADCRUMBS = 30;

// Tags that may leave the phone. `event.origin` and `event.environment`
// are set by the SDK and say whether an error came from JavaScript or
// native code.
const ALLOWED_TAGS = new Set(['app', 'screen', 'agency_id', 'event.origin', 'event.environment']);

// Breadcrumb categories that may leave the phone. None of them carries
// record content. Everything else (console, fetch, xhr, touch, input) is
// dropped.
const ALLOWED_BREADCRUMBS = new Set(['navigation', 'app.lifecycle', 'ui.lifecycle', 'network.event']);
const ALLOWED_BREADCRUMB_DATA = ['from', 'to', 'state', 'screen', 'action'];

const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;

// Applied in this order. Keep in step with the advanced scrubbing rules in
// Sentry's organisation settings and with the web app's copy.
const MASKS: [RegExp, string | ((match: string, ...groups: string[]) => string)][] = [
  // URLs lose their query string and fragment (tokens often travel there).
  [/\b(?:https?|wss?):\/\/[^\s"'<>]+/gi, (url) => url.split(/[?#]/)[0]],
  // Postgres error text can quote a whole row, note text included.
  [/Failing row contains[\s\S]*/g, '[row]'],
  [/Key \([^)]*\)=\([\s\S]*/g, '[key]'],
  [/\bBearer\s+[A-Za-z0-9._~+/=-]+/gi, 'Bearer [token]'],
  // JWT-like strings (Supabase access tokens look like this).
  [/\beyJ[A-Za-z0-9_-]{5,}\.[A-Za-z0-9_-]{5,}\.[A-Za-z0-9_-]*/g, '[token]'],
  [
    /\b(access_token|refresh_token|api_?key|authorization|password)(["']?\s*[=:]\s*["']?)[^\s"'&,;}]+/gi,
    (_m, name: string, sep: string) => `${name}${sep}[filtered]`,
  ],
  [/[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}/g, '[email]'],
  // National Insurance style: two letters, six digits, one letter A to D.
  [/\b[A-Za-z]{2}\s?\d{2}\s?\d{2}\s?\d{2}\s?[A-Da-d]\b/g, '[ni]'],
  // Long base64 or hex runs look like keys. Uuids are our ids: keep them.
  [/[A-Za-z0-9+_-]{32,}={0,2}/g, (run) => (UUID.test(run) ? run : '[token]')],
];

export function maskText(value: unknown): string | undefined {
  if (typeof value !== 'string') return undefined;
  let text = value;
  for (const [pattern, replacement] of MASKS) {
    text =
      typeof replacement === 'string'
        ? text.replace(pattern, replacement)
        : text.replace(pattern, replacement as (substring: string, ...args: string[]) => string);
  }
  return text.length > MAX_TEXT ? `${text.slice(0, MAX_TEXT)}…` : text;
}

function stripQuery(path: string | undefined): string | undefined {
  return typeof path === 'string' ? path.split(/[?#]/)[0] : undefined;
}

function cleanFrame(frame: StackFrame): StackFrame {
  return {
    filename: stripQuery(frame.filename),
    abs_path: stripQuery(frame.abs_path),
    function: frame.function,
    module: frame.module,
    lineno: frame.lineno,
    colno: frame.colno,
    in_app: frame.in_app,
    platform: frame.platform,
    instruction_addr: frame.instruction_addr,
  };
}

function cleanBreadcrumb(crumb: Breadcrumb): Breadcrumb | null {
  if (!crumb.category || !ALLOWED_BREADCRUMBS.has(crumb.category)) return null;
  const data: Record<string, string> = {};
  for (const key of ALLOWED_BREADCRUMB_DATA) {
    const masked = maskText(crumb.data?.[key]);
    if (masked !== undefined) data[key] = masked;
  }
  return {
    type: crumb.type,
    category: crumb.category,
    level: crumb.level,
    timestamp: crumb.timestamp,
    message: maskText(crumb.message),
    data: Object.keys(data).length > 0 ? data : undefined,
  };
}

function pick<T extends object>(source: T | undefined, keys: string[]): Record<string, unknown> | undefined {
  if (!source) return undefined;
  const out: Record<string, unknown> = {};
  for (const key of keys) {
    const value = (source as Record<string, unknown>)[key];
    if (value !== undefined) out[key] = value;
  }
  return Object.keys(out).length > 0 ? out : undefined;
}

// Builds a NEW event holding only allowed fields. Anything not copied here
// (request, extra, user email or IP, device name, other contexts, local
// variables) never leaves the phone.
function cleanEvent(event: ErrorEvent): ErrorEvent {
  const tags: Record<string, string> = {};
  for (const [key, value] of Object.entries(event.tags ?? {})) {
    if (ALLOWED_TAGS.has(key) && value !== undefined && value !== null) {
      tags[key] = maskText(String(value)) ?? '';
    }
  }

  const contexts: NonNullable<ErrorEvent['contexts']> = {};
  // No device name: on many phones it is the owner's name.
  const device = pick(event.contexts?.device, ['family', 'model', 'manufacturer', 'brand', 'simulator', 'arch']);
  const os = pick(event.contexts?.os, ['name', 'version']);
  const app = pick(event.contexts?.app, ['app_version', 'app_build']);
  if (device) contexts.device = device;
  if (os) contexts.os = os;
  if (app) contexts.app = app;

  return {
    type: undefined,
    event_id: event.event_id,
    timestamp: event.timestamp,
    platform: event.platform,
    level: event.level,
    release: event.release,
    dist: event.dist,
    environment: event.environment,
    fingerprint: event.fingerprint,
    sdk: event.sdk ? { name: event.sdk.name, version: event.sdk.version } : undefined,
    // Bundle ids for readable stacks later (source maps); no personal data.
    debug_meta: event.debug_meta,
    message: maskText(event.message),
    exception: event.exception?.values
      ? {
          values: event.exception.values.map((ex) => ({
            type: ex.type,
            value: maskText(ex.value),
            mechanism: ex.mechanism ? { type: ex.mechanism.type, handled: ex.mechanism.handled } : undefined,
            stacktrace: ex.stacktrace?.frames ? { frames: ex.stacktrace.frames.map(cleanFrame) } : undefined,
          })),
        }
      : undefined,
    tags,
    contexts,
    user: event.user?.id !== undefined ? { id: String(event.user.id) } : undefined,
    breadcrumbs: (event.breadcrumbs ?? [])
      .map(cleanBreadcrumb)
      .filter((crumb): crumb is Breadcrumb => crumb !== null),
  };
}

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

// A note was rejected in a way that needs a look from us (Task 13b):
// 'invalid_record' points at a bug in the app, 'not_sent' means the only
// copy is on one phone. A fixed text and the reason code: never the note's
// text or id. The author's ids come with the call, because a deactivated
// user's notes are sent before setSentryIdentity() has run.
export function reportRejectedNote(
  reason: 'invalid_record' | 'not_sent',
  author: { userId: string; agencyId?: string },
): void {
  try {
    // Each reason is its own Sentry issue, so one cannot hide the other's email.
    Sentry.captureMessage(`Rejected note: ${reason}`, {
      level: 'error',
      fingerprint: ['rejected-note', reason],
      user: { id: author.userId },
      tags: author.agencyId ? { agency_id: author.agencyId } : undefined,
    });
  } catch {
    // Reporting must never get in the way of keeping the note.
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
