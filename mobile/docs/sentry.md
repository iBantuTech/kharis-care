# Sentry: error and crash alerts for the mobile app (Task 12)

Status: working on Android (development build), proven on the Samsung SM-G960U1 on 13 Dec 2026. The web app uses the same Sentry organisation and the same dashboard settings: see [web/docs/sentry.md](../../web/docs/sentry.md) for the web-specific parts.

Fake data only, in tests and in this document.

## 1. What it is and why

When the app hits an error or crashes, Sentry (an error-tracking service) receives a short report and emails the owner, usually within one to three minutes. The purpose is support: we hear about a problem before a carer has to tell us, and the report says which user, agency, screen and app version it happened on, so we can help quickly.

The rule is **IDs only**. A report may say *who* (the Supabase user id and the agency id, both uuids) and *where* (screen, app version, device model, Android version, the line of code). It never carries a name, email, phone number, token, IP address, note text, form input, or any client, care or pay data.

| Item | Value |
|---|---|
| Sentry organisation | `ibantu-technologies`, EU region (data stored in Germany) |
| Projects | `kharis-care-mobile` (React Native), `kharis-care-web` (Next.js) |
| SDK | `@sentry/react-native` ~8.28.1 (the version Expo SDK 58 pins; newer exist, see section 8) |
| Code | [src/lib/sentry.ts](../src/lib/sentry.ts) (set-up and reports) and [src/lib/sentry-scrub.ts](../src/lib/sentry-scrub.ts) (what may leave the phone, and the masks; its own file since Task 17, tested in `tests/sentry-scrub.test.ts`), wired in [src/app/_layout.tsx](../src/app/_layout.tsx) (which also holds the error boundary, section 2) |
| DSN (address the app sends to) | `EXPO_PUBLIC_SENTRY_DSN` in the gitignored `mobile/.env.local`; the name only is in `.env.example` |
| Release name | `tech.ibantu.khariscare@<version>+<build>`, for example `@1.0.0+1` |
| Environment | `development` in development builds, `production` in release builds |

## 2. What is sent, and what is never sent

Scrubbing happens twice.

**Layer 1, on the phone ([src/lib/sentry-scrub.ts](../src/lib/sentry-scrub.ts)).** Every JavaScript error report is rebuilt from an allowlist before it leaves the phone. Anything not on the list is dropped:

- the error type, the masked message, the stack frames (file, function, line);
- tags `app` (`mobile`), `screen` (the route pattern, such as `/`), `agency_id`;
- user: the **id only**;
- device: model, maker, brand, emulator or not. **Not** the device name, which on many phones is the owner's name;
- OS name and version; app version and build;
- breadcrumbs (the trail of events before the error): screen changes, app going to foreground or background, network on or off. **Not** console lines, taps, typing or network calls.

Masks applied to every message, in order:

1. Web addresses lose their query part and fragment (tokens often travel there).
2. `Failing row contains ...` becomes `[row]` (Postgres can quote a whole row, note text included). `Key (...)=(...)` becomes `[key]`.
3. `Bearer <anything>` becomes `Bearer [token]`; anything that looks like a JWT (`eyJ...`) becomes `[token]`.
4. `access_token=`, `refresh_token=`, `apikey=`, `authorization=`, `password=` keep the name and lose the value: `[filtered]`.
5. Email addresses become `[email]`; National Insurance style numbers become `[ni]`.
6. Since Task 17, for the visit screens: links for the maps app become `[map link]`; values named latitude, longitude or accuracy become `[filtered]`; numbers with four or more decimals become `[position]`; dates become `[date]` (one could be a date of birth); UK postcodes become `[postcode]`.
7. Any other run of 32 or more letters and digits (looks like a key) becomes `[token]`; uuids are kept, because they are our ids.

Texts are cut at 300 characters. At most 30 breadcrumbs.

Also switched off: screenshots, view hierarchy, session tracking (release health; its reports would carry the IP address), performance tracing, session replay, logs, failed-request capture, client reports. `sendDefaultPii: false` also tells Sentry never to work out the IP address (`infer_ip: never` in every event).

**Layer 2, on Sentry's servers** (section 3). Applies to every event, including the ones layer 1 cannot see.

**Native crashes bypass layer 1.** A crash in Android's own code (not JavaScript) is written by Sentry's Android library, not by our JavaScript, so `beforeSend` never sees it. It still carries our user id and agency id (they are copied to the native side) and it is scrubbed by layer 2. Native crash reporting is on by the owner's decision (13 Dec 2026), because hearing about crashes matters more than the small extra risk.

**Errors while the screen is being drawn.** React Native sends these straight past Sentry's normal catcher, so without help they would be missed (CodeRabbit found this; fixed in review). The root screen is wrapped in Sentry's error boundary (`Sentry.withErrorBoundary` in [src/app/_layout.tsx](../src/app/_layout.tsx)). It reports the error and shows "Something went wrong. Everything already saved is still on this phone." with a **Try again** button that draws the app again. `Sentry.wrap` around it only adds Sentry's touch and profiling helpers; it is not an error boundary in this SDK version. The fallback also hides the splash screen, in case the very first screen throws at start-up (not tested on the phone; it cannot easily be recreated). The sign-in queue is shared by every copy of the root screen, so the copy drawn by **Try again** waits for any work the crashed copy left running (tested 14 Dec 2026: the notes came back and a new note uploaded).

**Rejected notes (Task 13b, 16 Dec 2026).** The app also reports two kinds of rejected note, as a fixed text: "Rejected note: invalid_record" (probably a bug in the app) and "Rejected note: not_sent" (the only copy of a note is on one phone). Same rule as everything else: ids only, never the note's text or id. Each reason is its own Sentry issue, so one cannot hide the other's first email. See [held-notes.md](held-notes.md), section 6.

**Rejected check-ins and check-outs (Task 17)** are reported the same way: "Rejected visit event: invalid_record" and "Rejected visit event: not_sent". Never the visit, the time or the place.

**Never block care.** If the DSN is missing, or its host is not the EU one, Sentry simply stays off and the app works normally. Apart from the fallback screen above (which replaces a blank or frozen screen), Sentry never shows anything to the user, and the code never logs to the console.

When the identity is set: at sign-in, once the user id and agency id are known. At sign-out both are cleared, even when unsent notes stay on the phone. If setting up after sign-in fails (the sync cannot start), both are cleared straight away, not later when the sign-out event arrives.

## 3. Dashboard settings (to rebuild them if needed)

All of these are in Sentry's web dashboard. The free plan allows them all.

**Organisation → Settings → Security & Privacy:**

- Require Data Scrubber: **on**. Require Using Default Scrubbers: **on**. Prevent Storing of IP Addresses: **on**.
- Global Sensitive Fields: `authorization`, `apikey`, `access_token`, `refresh_token`, `password`, `note`, `text`, `body`, `full_name`, `email`, `phone`, `label`, `draft` (the last two for Task 18c: a task's label and a note's draft; **to add by the owner**).
- Advanced Data Scrubbing rules (dataset "Errors, Transactions, Attachments"):

| # | Method | What | Where | Why |
|---|---|---|---|---|
| 1 | Mask | Email addresses | `$string` | |
| 2 | Mask | IP addresses | `$string` | |
| 3 | Replace with `[token]` | `eyJ[A-Za-z0-9_-]{5,}\.[A-Za-z0-9_-]{5,}\.[A-Za-z0-9_-]*` | `$string` | JWTs |
| 4 | Replace with `[filtered]` | `(?i)(access_token\|refresh_token\|apikey\|authorization\|password)[=:]\s*\S+` | `$string` | token and password values (`password` added after code review) |
| 5 | Replace with `[ni]` | `\b[A-Za-z]{2}\s?\d{2}\s?\d{2}\s?\d{2}\s?[A-Da-d]\b` | `$string` | NI numbers |
| 6 | Replace with `[row]` | `Failing row contains \(.*\)` | `$string` | Postgres row text |
| 7 | Mask | Credit card numbers | `$string` | added by the owner |
| 8 | Replace with `Bearer [token]` | `(?i)\bBearer\s+\S+` | `$string` | tokens not in JWT form |
| 9 | Replace with `?[query]` | `\?[^\s"']+` | `$string` | any query part of a web address, with or without `=` (widened after the second review) |
| 10 | Replace with `[key]` | `Key \([^)]*\)=\(.*\)` | `$string` | Postgres `Key (...)=(...)` details |
| 11 | Replace with `[url-with-fragment]` | `(?i)\bhttps?://[^\s"'#]*#[^\s"']*` | `$string` | web addresses with a `#fragment` (added after the third review; the whole address is replaced) |
| 12 | Remove | Anything | `$user.geo.**` | see below |
| 13 | Replace with `[token]` | `[A-Za-z0-9_]{32,}` | `$error.value \|\| $message` | long key-like values (added after the third review); never touches uuids, because their parts are at most 12 characters |
| 14 | Replace with `[filtered]` | `(?i)\b(p_body\|p_note\|p_label)\s*[=:].*` | `$string` | a note's words or a task's label after a door argument (Task 18c; **to add by the owner**). Quoted keys such as `"body"` are covered by the Global Sensitive Fields |

Rules 8 to 10, 11 and 13 were added after code review (14 Dec 2026): native crashes skip the phone's masks, so the dashboard repeats them. Rule 12 was added during testing. Sentry's servers look up a **city** from the connection address when an event arrives and keep it in `user.geo` even with IP storage off. Next to a user id, a carer's city is location data. With rule 12 the city, region and country arrive empty (checked in the event JSON).

In an event's `_meta`, `organization:N` is Sentry's internal number for a rule, not its place in this list (the geo rule shows as `organization:7`).

**Each project → Settings → Alerts:**

- One alert rule per project: all environments; WHEN a new issue is created OR a resolved issue comes back (regression); IF any event; THEN email Jim-Frank; at most once every 30 minutes per issue. (The rule's name still mentions "Suggested Assignees"; that action was removed, the name is cosmetic.)
- Digests: minimum **and** maximum delivery interval **1 minute** (the defaults, 5 and 30 minutes, could hold a crash email back by up to half an hour).
- Spike Protection: **on** for both projects (protects the monthly quota if something floods errors).

An email only comes for a **new** issue or a regression. Pressing the same test button twice adds an event to the same issue and sends no second email; that is the anti-flood protection working. To get an email for an issue again, resolve it in Sentry first. **This matters for "Rejected note" issues,** and since Task 18c also "Rejected task answer" and "Rejected visit note" (each with the reason code only): resolve them once handled, because while one is open, the same reason from another carer sends no email.

## 4. Plan and quota

- **Developer plan (free).** About 5,000 errors a month, one user, email alerts. No card on file, no billing details. Do not change the plan in this phase.
- A **Business trial** runs until **19 Dec 2026** and then ends by itself (no card, nothing to cancel). After that date, send one test error to confirm alerts still arrive on the plain Developer plan.
- Spike protection and the 30-minute throttle keep a loop of errors from using up the month.

## 5. EU check

- Both DSNs point to `ingest.de.sentry.io` (Sentry's EU region). Checked when the projects were made.
- The code refuses any other host: the DSN must match `https://<key>@<something>.ingest.de.sentry.io/<number>`, or Sentry stays off. So a pasted US DSN cannot send anything.
- This is about **where the data is stored**, not where the person using the dashboard sits. Signing in from Zimbabwe to do support works normally. Whether staff outside the UK may view these reports is a data-protection question for the adviser (general information only, not advice).

## 6. How to test

**Development build only.** The five buttons sit at the bottom of the "My notes" screen in the developer tools panel, which exists only in development builds (`__DEV__`). Their code is in [src/components/dev-tools.tsx](../src/components/dev-tools.tsx).

| Button | What should happen |
|---|---|
| Send a test error | Issue "Kharis test error (mobile)". The panel shows the event id |
| Send a test error with fake personal data | Issue whose title reads `email [email], jwt [token], Bearer [token], [filtered] link https://example.test/callback NI [ni], [row]` |
| Throw an unhandled error | Issue "Kharis test error (mobile, unhandled)", level fatal, `handled: no`. In a development build the red error screen stays up; close the app to escape. In a release build the app would close |
| Crash while drawing | Issue "React ErrorBoundary Error: Kharis test error (mobile, render)", mechanism `auto.function.react.error_boundary`, `handled: yes`. In a development build the red error box shows first; dismiss it and the fallback screen appears. **Try again** draws the app again |
| Native crash (closes the app) | The app closes. In a development build Sentry's test crash says "only works in release mode" and no issue appeared; see section 8 |

Running Metro on this laptop (7.8 GB of memory): stop Gradle (`.\gradlew.bat --stop` in `mobile\android`) and Docker Desktop first, then `npx expo start --dev-client --localhost --max-workers 2 --clear`. Without that the bundler ran out of memory.

**Reading the raw event.** Open the issue, click **JSON** next to the event id, and search (Ctrl+F) for `test.local`, `eyJ`, `fakebearer`, `fake-value`, `fake-123`, `QQ 12`, `fake note`, `FAKE-CONSOLE-MARKER`: each must be **0 hits**. There must be no `ip_address`; `sdk.settings.infer_ip` must be `never`; `user` must hold only `id` (and an empty `geo`); `_meta` shows where Sentry's server rules acted (for example `organization:3` for rule 4, `organization:7` for the geo rule 12).

**Offline.** An error made with no network is kept on the phone and sent when the network returns, without restarting the app (tested: airplane mode, button, reconnect, the event arrived). The SDK keeps up to 30 unsent reports.

**Results on 13 Dec 2026** (development build, SM-G960U1): all four JavaScript paths reported; the fake-data event had 0 hits for every word above; no IP; ids present; first email about 1 minute after the error, with two errors batched in one digest; the offline error arrived after reconnecting. The city finding led to rule 12, then re-checked clean.

**Results on 14 Dec 2026** (after the review fixes): **Crash while drawing** showed the fallback screen and made issue MOBILE-4; the email arrived about 10 to 20 seconds after the error; user id only, `agency_id` present, geo emptied, breadcrumbs only app lifecycle and navigation.

## 7. If the DSN leaks or must change

The DSN is not a password: it can only **send** reports, it cannot read anything, and it is inside every app bundle by design. A leaked DSN can at worst send junk that uses up the quota. To replace it:

1. Sentry → Settings → Projects → `kharis-care-mobile` → **Client Keys (DSN)** → generate a new key.
2. Put the new DSN in `mobile/.env.local` (never in chat or in git). Check the host is `ingest.de.sentry.io`.
3. Restart Metro with `--clear`; for a release build, rebuild the app and ship it.
4. Once phones run the new build, **disable** the old key on the same page.

## 8. Known limits and deferred items

- **Native crash proof** needs a release build. The test buttons exist only in development builds, so this needs its own small task (a release build with a safe trigger).
- **Readable stack traces in release builds** need source maps uploaded to Sentry, which needs an auth token (a secret). Not in this task. The Sentry Expo config plugin (which adds the upload step to the build) was **removed** from `app.json` for the same reason; it comes back with the source-maps task.
- **iOS**: not built yet; it needs a Mac or EAS Build, plus the config plugin above.
- **Off on purpose:** release health (sessions), performance tracing, session replay, logs. Any of them needs a new decision, because each sends more data.
- **Email subject** shows the issue number and title, not the level; the level (`error`, `fatal`) is in the body.
- **npm audit**: 6 moderate findings in `mobile`, all build-time tools that never ship in the app: the 3 already accepted (`minimatch` via Expo) and 3 new ones (`glob` via `@sentry/bundler-plugins`, pulled in by the Sentry SDK). Accepted on 13 Dec 2026. **Never run `npm audit fix --force`**: it would downgrade Sentry and Expo. `@sentry/cli`'s install script was not run (only needed for source maps).
- **Package updates waiting** (for a planner task): `@sentry/react-native` is at the Expo pin ~8.28.1 (8.39.0 exists), and Expo reports other patch updates. Re-check with `npx expo install --check` first.
- **Masks are copied** in [web/lib/sentry-scrub.ts](../../web/lib/sentry-scrub.ts). A change to one must be made in the other, and in the dashboard rules (section 3). **Open:** the five visit masks of Task 17 (section 2, mask 6) are only on the phone so far. The web app and the dashboard do not have them, and a native crash passes only the dashboard rules.
- **While the fallback screen shows, nothing listens for sign-in changes.** A sign-out in that window is picked up only after **Try again**, and reports in that window still carry the ids of the person on that phone. Accepted: fixing it needs a listener outside React. Such a sign-out also delays the local clean-up (stop sync, clear local data and the cached identity): **Try again**, or the next app start, finds no session and takes the normal sign-out path. As at any sign-out, sync stops, but if notes are still waiting to upload, the clean-up stops there: the notes and the cached identity stay on the phone (the owner's decision of 12 Dec 2026), and only the same user can sign in again. No access risk: the notes screens are hidden, and PowerSync gets no credentials without a session.
- **Words on their own cannot be masked** (Task 18c). A note's words or a task's label with no key in front cannot be recognised by any rule, on the phone or in the dashboard. What keeps them out is that the app never puts them in an error, a tag or a log. The phone's mask for `body`, `note`, `label`, `draft` and the door arguments (section 2) is not copied to the web app yet: the web shows no notes or tasks so far. Copy it with the first web screen that does.
- **The long-key mask is copied only in part** (rule 13). It covers the error text and the message, not every field: Sentry's own long ids (event and trace ids, native build ids) are deliberately not scanned, so native crash handling keeps working. A key with a hyphen in it splits into shorter pieces and still escapes the dashboard rule.
