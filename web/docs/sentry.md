# Sentry: error alerts for the web app (Task 12)

Status: working in development, proven on 13 and 14 Dec 2026; the production build was checked. Updated in Task 19b (Dec 2026): who is signed in, failed calls, more masks. The mobile doc holds everything shared by both apps (dashboard settings and scrubbing rules, alert rule, plan and quota, EU check, how to read an event's JSON): [mobile/docs/sentry.md](../../mobile/docs/sentry.md). This page covers only what is different on the web.

Fake data only, in tests and in this document.

| Item | Value |
|---|---|
| Sentry project | `kharis-care-web` (Next.js), organisation `ibantu-technologies`, EU region |
| SDK | `@sentry/nextjs` 11.27.0, with Next.js 16.5.3 (since 17 Dec 2026; see [mobile/docs/packages.md](../../mobile/docs/packages.md)) |
| DSN | `NEXT_PUBLIC_SENTRY_DSN` in the gitignored `web/.env.local`; the name only is in `.env.example`. The browser and the server use the same DSN |
| Release name | `kharis-care-web@<version from web/package.json>`, for example `@0.1.0` |
| Environment | `development` under `next dev`, `production` in a production build |

## 1. The files

| File | What it does |
|---|---|
| [lib/sentry-scrub.ts](../lib/sentry-scrub.ts) | All the rules: the EU host check, the text masks, the allowlist that rebuilds every event, the breadcrumb filter. Imports types only, so it is safe in the browser, Node and the edge runtime. Starts nothing |
| [instrumentation-client.ts](../instrumentation-client.ts) | Starts Sentry in the **browser**, before the page becomes usable. Sets the `screen` tag on the first page and on every page change (`onRouterTransitionStart`), with `[id]` in place of every id |
| [lib/report.ts](../lib/report.ts) | Tells Sentry who is signed in (ids only; cleared at sign-out), and that a call failed in a way we do not know (section 2) |
| [instrumentation.ts](../instrumentation.ts) | Starts Sentry on the **server** (`register`, Node and edge) and sends every failed server request to Sentry (`onRequestError`). Keeps no session counts: `ProcessSession` is removed, and the HTTP part (which keeps each request's errors apart) is added back on Node with sessions off. The edge runtime has no HTTP part |
| [app/global-error.tsx](../app/global-error.tsx) | The last-resort error screen. When a page crashes while drawing, Next.js catches the error itself to show this screen; this file tells Sentry once. Shows "Something went wrong on this page. ..." with **Try again** and **Back to the start**, never the error text and nothing of the page |
| [next.config.ts](../next.config.ts) | Only the development server treats `.dev.tsx` and `.dev.ts` files as pages and routes (section 4) |
| [lib/page-policy.ts](../lib/page-policy.ts) | The policy sent with every page. It lets a page talk to the Sentry address of the DSN, only when that is an EU one |

The masks in `lib/sentry-scrub.ts` are a **copy** of the mobile ones in `mobile/src/lib/sentry-scrub.ts` (the two apps are separate packages with no shared code folder). A change to one must be made in the other, and in the dashboard rules. A web test compares the two.

## 2. What the web sends

The same rule as mobile: **IDs only**. What differs:

- **Who is signed in:** the user id and the `agency_id` tag, after the check who this is. Never a name or an email.
- **Failed calls:** `Call failed: list_visits (PGRST301)`: our own name for the call and a short code. Only when we do not know why it failed; a refusal, no network and a server that is too slow are not reported. Never an argument, an answer or the server's text.
- **Page address** without its query part or fragment, and with `[id]` in place of every id (which visit somebody looked at does not belong in a report), and the HTTP method for server events. Never headers, cookies, request bodies or query parameters.
- **Server events** carry the OS and the runtime (for example Node 24.18), and the route (`transaction`, such as `POST /dev/sentry-test/boom`). Never the server's machine name.
- **No browser name or version.** Sentry normally works these out from a request header; the allowlist drops all headers, so they are missing. Kept that way on purpose.
- **Breadcrumbs:** page changes only (`from` and `to`, without query). Never console lines, clicks (they can carry on-screen text), or fetch and xhr calls (their addresses can carry tokens).
- **Tags:** `app` (`web`), `screen` (the page path), `agency_id`, and on the server `runtime`.

Switched off: `dataCollection` is all off (user info, cookies, headers, bodies, query parameters, GraphQL data, local variables). Performance tracing (no `tracesSampleRate`; the SDK's tracing integration is also removed), browser sessions (release health), server session counts (`ProcessSession` and per-request sessions; found by CodeRabbit in review), console capture, session replay, the tunnel, client reports. The Sentry build wrapper (`withSentryConfig`) is not used, because it brings source-map upload; that is why the code names the release itself.

## 3. Same as mobile

Dashboard scrubbing and alert settings, digests at 1 minute, spike protection, the Developer plan and its quota, the EU host check (the code refuses any DSN that is not on `ingest.de.sentry.io`), and the "never block the user" rule (no valid DSN means Sentry stays off and the site works normally). See the mobile doc, sections 3 to 5.

**Replacing a leaked DSN:** as in the mobile doc, section 7, but on the `kharis-care-web` project's Client Keys page, with the new value in `web/.env.local`, then restart `npm run dev` or rebuild.

## 4. The dev-only test page

`app/dev/sentry-test/page.dev.tsx` and `app/dev/sentry-test/boom/route.dev.ts`. Because of their `.dev` ending, only the development server builds them (`next.config.ts`); a production build never contains them.

Start `npm run dev` in `web`, open `http://localhost:3000/dev/sentry-test`, sign in as a fake manager (every page is behind the sign-in since Task 19b) and press:

| Button | What should happen |
|---|---|
| Send a test error | Issue "Kharis test error (web)". The page shows the event id |
| Send a test error with fake personal data | Issue whose title reads `email [email], jwt [token], Bearer [token], [filtered] link https://example.test/callback NI [ni], [row]` |
| Throw an unhandled error | Issue "Kharis test error (web, unhandled)", `handled: no` |
| Cause a server error | The page says "Server answered 500". Issue "Kharis test error (web, server)", mechanism `auto.function.nextjs.on_request_error` |
| Crash the page (press last) | Next.js's red overlay appears in development; close it to see "Something went wrong on this page." Issue "Kharis test error (web, page crash)" |

**Checking the production build.** Run `npm run build` in `web`. The route list must show only the real pages: `/`, `/_not-found`, `/add-visit` and `/visit/[id]`, and a line for the proxy. Then search the `.next` folder, leaving out `.next/dev` and `.next/cache` (leftovers of the development server): `sentry-test`, `Kharis test error`, `FAKE-CONSOLE-MARKER`, `test.person@test.local` must give **0 files**, while `ingest.de.sentry.io` and `kharis-care-web@` must be found (they show the real setup is in the build). `.next` is ignored by git.

**A test report from the production build:** step W36 in [manager-screens.md](manager-screens.md). The test page does not exist there, so the error is thrown from the browser's console.

## 5. Results (13 and 14 Dec 2026)

- All five buttons reported; five issues in `kharis-care-web`.
- One digest email "5 new alerts" arrived at 11:51 PM for errors made between 11:48:36 and 11:49:11 PM: about 2 to 3 minutes.
- Fake-data event: 0 hits for every test word; Sentry's server rule 4 also acted (`organization:3` in `_meta`); location emptied by the geo rule (rule 12); one breadcrumb (a page change).
- Server event: request holds only the address and `POST`; no headers, cookies, machine name, user or IP.
- Page-crash event: reported with `handled: no`; tags `app`, `screen`, `environment`, `release` only.
- Production build: the test page and route are absent (0 files for every marker); the real setup is present.
- After the review fix (14 Dec 2026, afternoon): the production build was clean (`/` and `/_not-found`) and `sessions: false` was found in the Node server code. The server error still reported, to WEB-5, with the address and `POST` only. The issue had been resolved, so it came back as a regression and emailed within about a minute. A regression sends two emails: the alert rule's, and Sentry's own "Error has regressed" workflow notice (it can be turned off under the account's Notifications → Workflow).

## 6. Open items

- **A real report from the production build,** with the page policy on: not yet seen in Sentry (step W36). In a trial on the laptop, with Sentry's answer imitated, one clean report was sent.
- **The dashboard rules** still lack the masks for the visit screens, and rule 14: see the mobile doc, sections 3 and 8. The web app does not depend on them: everything it sends passes the masks in the code.
- **Readable stack traces** in production need source maps uploaded to Sentry, which needs an auth token. Deferred with the mobile source-maps task.
- Same deferred items as mobile: no release health, tracing or replay without a new decision.
