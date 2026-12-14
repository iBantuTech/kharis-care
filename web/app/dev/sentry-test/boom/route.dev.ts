// DEVELOPMENT ONLY (Task 12): a server route that fails on purpose, to
// prove that server errors reach Sentry (instrumentation.ts,
// onRequestError) through the server-side scrubbing.
//
// The .dev.ts ending means only the development server builds this route
// (see next.config.ts); a production build never contains it.

export function POST(): never {
  throw new Error('Kharis test error (web, server)');
}
