// Runs on our own server before every page (Task 19b; Next calls such a file
// "proxy"). It only adds headers: what the page may do (lib/page-policy.ts).
//
// It reads no cookie, no token and no data, writes no log line, and does not
// decide who may come in: the sign-in lives in the browser, and the database
// protects the data.

import { type NextRequest, NextResponse } from 'next/server';

import { pageHeaders } from '@/lib/page-policy';

export function proxy(request: NextRequest): NextResponse {
  const headers = pageHeaders({
    nonce: btoa(crypto.randomUUID()),
    supabaseUrl: process.env.NEXT_PUBLIC_SUPABASE_URL,
    sentryDsn: process.env.NEXT_PUBLIC_SENTRY_DSN,
    development: process.env.NODE_ENV === 'development',
  });
  // Next reads the one-time code from the policy of the REQUEST.
  const forNext = new Headers(request.headers);
  forNext.set('Content-Security-Policy', headers['Content-Security-Policy']);
  const response = NextResponse.next({ request: { headers: forNext } });
  for (const [name, value] of Object.entries(headers)) response.headers.set(name, value);
  return response;
}

// Every address, except the built files: they hold no data and may be kept.
export const config = { matcher: '/((?!_next/static/|favicon\\.ico$).*)' };
