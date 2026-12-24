// What may leave the phone in a Sentry report (Task 12; its own file since
// Task 17, so that mobile/tests/sentry-scrub.test.ts can test it).
//
// cleanEvent() rebuilds every event from an allowlist and masks every text.
// cleanBreadcrumb() drops every breadcrumb except the few allowed ones.
// sentry.ts hands both to Sentry and explains the rule: IDS ONLY.
//
// Names, addresses and free text cannot be recognised by a pattern. What
// keeps them out is that the app never puts them in an error, a tag or a log.
//
// Pure: only Sentry's types are imported, never its code.

import type { Breadcrumb, ErrorEvent, StackFrame } from '@sentry/react-native';

// Texts are cut at this length.
export const MAX_TEXT = 300;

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
// Sentry's organisation settings and with the web app's copy. (The five visit
// masks are only here so far: see mobile/docs/sentry.md.)
const MASKS: [RegExp, string | ((match: string, ...groups: string[]) => string)][] = [
  // URLs lose their query string and fragment (tokens often travel there).
  [/\b(?:https?|wss?):\/\/[^\s"'<>]+/gi, (url) => url.split(/[?#]/)[0]],
  // Task 18c: a note's words, a task's label or a draft, if an error ever
  // quotes the request (the app itself never puts them in an error). Only a
  // quoted key, a door argument (p_body, p_note, p_label) or "key=": so our
  // own titles such as "Rejected visit note: not_sent" stay readable. Words on
  // their own cannot be recognised by any pattern. The same keys are a rule
  // in Sentry's dashboard (mobile/docs/sentry.md), for native crashes.
  [
    /(["'])(p_body|p_note|p_label|body|note|label|draft)\1(\s*:\s*)("(?:[^"\\]|\\.)*"|'(?:[^'\\]|\\.)*'|[^\s,;&}]+)/gi,
    (_m, quote: string, name: string, sep: string) => `${quote}${name}${quote}${sep}[filtered]`,
  ],
  [/\b(p_body|p_note|p_label)(\s*[=:]\s*)[^\n]*/gi, (_m, name: string, sep: string) => `${name}${sep}[filtered]`],
  [/\b(body|note|label|draft)=[^\s&]+/gi, (_m, name: string) => `${name}=[filtered]`],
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
  // Visit screens (Task 17). These values must never be put in an error in
  // the first place; the masks are the second line.
  // A link for the maps app holds the client's position or address.
  [/\b(?:geo|maps):[^"'<>]*/gi, '[map link]'],
  [
    /\b(latitude|longitude|lat|lng|accuracy_m|accuracy)(["']?\s*[=:]\s*["']?)-?\d[\d.]*/gi,
    (_m, name: string, sep: string) => `${name}${sep}[filtered]`,
  ],
  // Four or more decimals: a position to about 10 metres or better.
  [/-?\b\d{1,3}\.\d{4,}\b/g, '[position]'],
  // A date on its own or at the start of a time: it could be a date of birth.
  [/\b\d{4}-\d{2}-\d{2}(?=\b|T)/g, '[date]'],
  // UK postcodes.
  [/\b[A-Z]{1,2}\d[A-Z\d]?\s?\d[A-Z]{2}\b/g, '[postcode]'],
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

export function cleanBreadcrumb(crumb: Breadcrumb): Breadcrumb | null {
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
export function cleanEvent(event: ErrorEvent): ErrorEvent {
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
