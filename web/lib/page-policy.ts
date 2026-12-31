// What a page may do in the browser, as headers (Task 19b). proxy.ts sends them
// with every page.
//
// If somebody ever got a script into a page, for example through a note, the
// browser would not run it: only our own files run, and scripts that carry the
// one-time code of this page. And a page may talk only to our own server,
// Supabase and Sentry in the EU, so data has nowhere else to go.
//
// Pure. Tested in web/tests/page-policy.test.ts.

import { EU_DSN } from './sentry-scrub.ts';

export type PolicyInput = {
  // New for every page. Next puts it on its own scripts.
  nonce: string;
  supabaseUrl: string | undefined;
  sentryDsn: string | undefined;
  // The development server needs more: it builds code from text and puts styles
  // in the page.
  development: boolean;
};

// "https://abc.supabase.co", or null when it is not a web address.
function origin(address: string | undefined): string | null {
  if (!address || !URL.canParse(address)) return null;
  const { protocol, origin: found } = new URL(address);
  return protocol === 'https:' || protocol === 'http:' ? found : null;
}

export function pageHeaders(input: PolicyInput): Record<string, string> {
  const { nonce, supabaseUrl, sentryDsn, development } = input;
  const code = `'nonce-${nonce}'`;
  const sentry = sentryDsn && EU_DSN.test(sentryDsn) ? origin(sentryDsn) : null;
  const connect = ["'self'", origin(supabaseUrl), sentry].filter((one) => one !== null);

  const policy = [
    // Everything that is not named below is closed: frames, plugins, workers.
    "default-src 'none'",
    `script-src 'self' ${code}${development ? " 'unsafe-eval'" : ''}`,
    `style-src 'self' ${development ? "'unsafe-inline'" : code}`,
    "img-src 'self' data:",
    "font-src 'self'",
    `connect-src ${connect.join(' ')}`,
    "object-src 'none'",
    "base-uri 'none'",
    // Our forms are sent by our own code, never by the browser.
    "form-action 'none'",
    "frame-ancestors 'none'",
  ];
  return {
    'Content-Security-Policy': policy.join('; '),
    // Neither the browser nor anything in between keeps a page.
    'Cache-Control': 'no-store',
    // A visit's address never travels to another site.
    'Referrer-Policy': 'no-referrer',
    'X-Content-Type-Options': 'nosniff',
  };
}
