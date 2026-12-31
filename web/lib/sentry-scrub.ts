// Error reporting to Sentry for the web app (Task 12, Spec 16 layer 1):
// the scrubbing rules shared by the browser and the server.
//
// This file is the whole answer to "what may the web app send to Sentry?".
// It only holds rules; it starts nothing. The browser setup
// (instrumentation-client.ts) and the server setup (instrumentation.ts)
// call these functions from Sentry's beforeSend and beforeBreadcrumb hooks.
//
// The rule: IDS ONLY. An event may carry the Supabase user id, the agency
// id, the release, the browser or server runtime and OS, the page address
// without its query part, and the error's type, masked message and stack
// frames. Never a name, email, token, IP address, cookie, header, request
// body, form input, or any client, care or pay data.
//
// Scrubbing happens twice: here (layer 1) and in Sentry's organisation
// settings (layer 2, server-side rules with the same patterns, IP
// addresses never stored, user location removed).
//
// The text masks are a COPY of mobile/src/lib/sentry-scrub.ts (mobile and web
// are separate packages with no shared code folder). A change to one must
// be made in the other, and in Sentry's advanced scrubbing rules.
// web/tests/sentry-scrub.test.ts compares the two.
//
// Names and free text cannot be recognised by a pattern. What keeps them out
// is that the app never puts an answer or an argument in an error or a log.
//
// This file imports types only, so it is safe in the browser, in Node and
// in the edge runtime.

import type { Breadcrumb, ErrorEvent, StackFrame } from '@sentry/nextjs';

// The organisation lives in Sentry's EU region; refuse any other host.
export const EU_DSN = /^https:\/\/[^@\s]+@[a-z0-9.-]+\.ingest\.de\.sentry\.io\/\d+$/i;

export const MAX_TEXT = 300;
export const MAX_BREADCRUMBS = 30;

// Tags that may leave the app. `runtime` and `runtime.name` are set by the
// SDK on server events and say whether an error came from Node or edge.
const ALLOWED_TAGS = new Set(['app', 'screen', 'agency_id', 'runtime', 'runtime.name']);

// Only page changes. Console lines, clicks (they can carry on-screen
// text), fetch and xhr calls (their addresses can carry tokens) are
// dropped.
const ALLOWED_BREADCRUMBS = new Set(['navigation']);
const ALLOWED_BREADCRUMB_DATA = ['from', 'to'];

const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;

// Applied in this order. Keep in step with the mobile copy and with the
// advanced scrubbing rules in Sentry's organisation settings.
const MASKS: [RegExp, string | ((match: string, ...groups: string[]) => string)][] = [
  // URLs lose their query string and fragment (tokens often travel there).
  [/\b(?:https?|wss?):\/\/[^\s"'<>]+/gi, (url) => url.split(/[?#]/)[0]],
  // A note's words, a task's label or a draft, if an error ever quotes the
  // request. Only a quoted key, a door argument (p_body, p_note, p_label) or
  // "key=", so that our own titles stay readable.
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
  // A link for a maps app holds the client's position or address.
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

function stripQuery(path: unknown): string | undefined {
  return typeof path === 'string' ? path.split(/[?#]/)[0] : undefined;
}

const ID_IN_ADDRESS = /[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}/gi;

// No query part or fragment, and "[id]" for every id (/visit/[id]): which visit
// somebody looked at does not belong in a report.
function withoutIds(value: unknown): string | undefined {
  return stripQuery(value)?.replace(ID_IN_ADDRESS, '[id]');
}

// A page address, masked too.
export function cleanAddress(value: unknown): string | undefined {
  return maskText(withoutIds(value));
}

// A script inside the page itself has the page's address as its file name. The
// other masks stay off here, so that the names of script files stay readable.
function cleanFrame(frame: StackFrame): StackFrame {
  return {
    filename: withoutIds(frame.filename),
    abs_path: withoutIds(frame.abs_path),
    function: frame.function,
    module: frame.module,
    lineno: frame.lineno,
    colno: frame.colno,
    in_app: frame.in_app,
    platform: frame.platform,
  };
}

export function cleanBreadcrumb(crumb: Breadcrumb): Breadcrumb | null {
  if (!crumb.category || !ALLOWED_BREADCRUMBS.has(crumb.category)) return null;
  const data: Record<string, string> = {};
  for (const key of ALLOWED_BREADCRUMB_DATA) {
    const cleaned = cleanAddress(crumb.data?.[key]);
    if (cleaned !== undefined) data[key] = cleaned;
  }
  return {
    type: crumb.type,
    category: crumb.category,
    level: crumb.level,
    timestamp: crumb.timestamp,
    message: cleanAddress(crumb.message),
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
// (request headers, cookies, bodies and query, extra, user email or IP,
// server name, local variables, other contexts) never leaves the app.
export function cleanEvent(event: ErrorEvent): ErrorEvent {
  const tags: Record<string, string> = {};
  for (const [key, value] of Object.entries(event.tags ?? {})) {
    if (ALLOWED_TAGS.has(key) && value !== undefined && value !== null) {
      const text = String(value);
      // The screen tag is a page address.
      tags[key] = (key === 'screen' ? cleanAddress(text) : maskText(text)) ?? '';
    }
  }

  const contexts: NonNullable<ErrorEvent['contexts']> = {};
  const browser = pick(event.contexts?.browser, ['name', 'version']);
  const os = pick(event.contexts?.os, ['name', 'version']);
  const runtime = pick(event.contexts?.runtime, ['name', 'version']);
  if (browser) contexts.browser = browser;
  if (os) contexts.os = os;
  if (runtime) contexts.runtime = runtime;

  const url = cleanAddress(event.request?.url);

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
    // The route or page the error happened on, masked.
    transaction: cleanAddress(event.transaction),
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
    // Page address and method only: no headers, cookies, body or query.
    request: url ? { url, method: event.request?.method } : undefined,
    tags,
    contexts,
    user: event.user?.id !== undefined ? { id: String(event.user.id) } : undefined,
    breadcrumbs: (event.breadcrumbs ?? [])
      .map(cleanBreadcrumb)
      .filter((crumb): crumb is Breadcrumb => crumb !== null),
  };
}
