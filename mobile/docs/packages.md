# Packages: versions, pins and how to update (Task 15)

Status: updated and checked on the real phone on 17 Dec 2026. This page says which package versions the apps run, which are pinned on purpose and why, and how to update safely next time.

Rule for every update: stay inside the current Expo SDK (58), take only what Expo's own tool names, and never move a pinned package without the owner's decision.

## 1. Versions before and after (17 Dec 2026)

**Mobile** (`mobile/package.json`), all chosen by `npx expo install`:

| Package | Before | After |
|---|---|---|
| `expo` | ~58.1.1 | ~58.1.4 |
| `react-native` | 0.88.1 | 0.88.2 |
| `expo-router` | ~58.0.34 | ~58.1.1 |
| `@expo/ui` | ~58.1.0 | ~58.2.0 |
| `expo-dev-client` | ~58.0.22 | ~58.0.23 |
| `expo-secure-store` | ~58.0.3 | ~58.0.4 |
| `expo-status-bar` | ~58.0.5 | ~58.0.6 |
| `react-native-screens` | ~4.30.1 | ~4.31.0 |
| `react-native-worklets` | 0.13.0 | 0.13.3 |

Expo's tool also added `"expo-status-bar"` to the plugins list in `mobile/app.json`. This is a build-time helper that can set the status bar's style. With no options, as here, it changes nothing. It is the place to set the status bar style later (week-3 styling).

**Added in Task 17 (19 Dec 2026):** `expo-location` ~58.0.24, chosen by `npx expo install`. The app uses its newer half, `expo-location/next`, which is a beta: read its change list before every update. Why, and what it may do: [visit-screens.md](visit-screens.md), section 9. `npm audit` did not change.

**Web** (`web/package.json`):

| Package | Before | After |
|---|---|---|
| `next` | 16.5.0 | 16.5.3 |
| `eslint-config-next` | 16.5.0 | 16.5.3 (released with Next.js; kept in step) |
| `fastq` (indirect, not in `package.json`) | 1.20.3 | 1.20.5 |

## 2. The hold list

| Package | Held at | Why |
|---|---|---|
| `@op-engineering/op-sqlite` | 18.2.5 | Version 19 does not fit PowerSync 2.4.1 |
| `@powersync/react-native` | 2.4.1 | Any change means running the full sync tests again ([sync-tests.md](sync-tests.md)) |
| `@sentry/react-native` | ~8.28.1 | The version Expo SDK 58 pins. Newer exist (8.40.0 on 17 Dec) |
| `@supabase/supabase-js` | 2.120.0 | Held in both apps; a change needs its own check |
| `react`, `react-dom` (mobile) | 19.3.0 | Expo SDK 58 pins this; npm offers 19.3.1 |
| `@sentry/nextjs` (web) | 11.27.0 | Held unless a security finding needs a change |
| `tailwindcss`, `@tailwindcss/turbopack` (web) | 4.3.3 | Owner decision, 17 Dec 2026: patch 4.3.5 skipped |
| Styling libraries | none | No NativeWind or other styling library until week 3 (owner decision, 17 Dec 2026) |

**Exact pins on web.** `web/package.json` uses exact versions (`"16.5.3"`, no `^`). A plain `npm install next@x` writes `^x`, so always add `--save-exact`.

## 3. How to check for updates

From `C:\dev\kharis-care\mobile`, one at a time:

1. `npx expo install --check`. It lists what Expo wants changed. Answer **No** when it asks to fix them.
2. `npm outdated` and `npm audit` (read only), to see what is merely newer and whether any new finding appeared.
3. Choose the updates with the owner. Leave the hold list alone.
4. `npx expo install <the packages the check named>`. This changes `package.json`, `package-lock.json` and sometimes `app.json`; check the diff.
5. `npx expo-doctor` (read only). On 17 Dec: 20 of 20 checks passed.

Web, from `C:\dev\kharis-care\web`: `npm outdated`, `npm audit`, then `npm install --save-exact <package>@<version>` for the approved ones only.

**Before every install, check the folder in the prompt.** On 17 Dec the web install first ran in `mobile` and added Next.js there; `npm uninstall next eslint-config-next` in `mobile` took it out again.

**Never run `npm audit fix --force`.** It would put Expo back to 52 and Sentry back to 8.20.0.

## 4. What to re-run after an update

**If native packages changed** (react-native, anything with Android code), rebuild the development build. From `C:\dev\kharis-care\mobile`, Docker Desktop closed, the phone on USB:

1. Check the Ninja fix is still in place (Android Studio can replace CMake): the SDK's `cmake\3.22.1\bin\ninja.exe --version` must say 1.13.2. If not, repeat the copy from the setup notes.
2. `Remove-Item -Recurse -Force android\app\.cxx` (old native build cache).
3. `npx expo run:android --no-bundler` (16 min 32 s on 17 Dec).
4. `cd android; .\gradlew.bat --stop; cd ..`
5. `npx expo start --dev-client --localhost --max-workers 2 --clear`

**Always:**

- `npm test` in `mobile` (since Task 17). It uses Node's own test runner, so there is no test package. Node prints a "Module type" warning, which is harmless: do **not** add `"type": "module"` to `package.json`.
- `npx tsc --noEmit` and `npx expo lint` in `mobile`; `npm run build`, `npx tsc --noEmit` and `npm run lint` in `web`.
- The quick sync check on the phone, as Carer A, against hosted. Server checks are the read-only queries in the gitignored `notes/sync-tests-checks.sql`.
  - **Q1** Sign in online; earlier notes show Saved.
  - **Q2** One note online: Saved, one row on the server.
  - **Q3** Offline, two notes (Waiting to upload, sign-out blocked); back online: both Saved, once each.
  - **Q4** One note offline, force-stop, reopen offline: still there; back online: Saved once.
  - **Q5** Developer button "Add a note the server will hold": Rejected with its reason; the next note is filed.
  - **Q6** Developer button "Send a test error" (mark the Sentry issue Resolved first, or no email comes): email arrives, ids only.
  - **Q7** Search the Metro terminal for `Trying to close` and `VirtualizedList`, and count them.
- The production-bundle check: `npx expo export --platform android --no-bytecode --max-workers 2` (Metro stopped), search `dist`, then delete it. These must give **0 files**: `Developer tools`, `Upload the next note twice`, `Wait until all notes have uploaded`, `Rejected-note tests`, `Add a note the server will hold`, `Add a note the server will refuse`, `Test note added`, `DEV-invalid`, `DEV-too-large`, `Sentry tests`, `Send a test error`, `Kharis test error`, `FAKE-CONSOLE-MARKER`, `fakebearer123`, `Native crash (closes the app)`, `devLoseNextAnswer`, `devLostAnswer`, `already on the server, counted as done` (it replaces `DEV sync_probe`), `Open My notes`, `Find location without Google`, `Use Google location again`, `Location from:`, `Make renewals fail`, `Let renewals work again`, `Renewing the sign-in:`, `Rejected means a note was not` (the notes screen is for developers only since Task 17), and the old drop policy `sync_probe upload dropped`. These must be **found**: `Waiting to upload`, `No check-in recorded`, `ingest.de.sentry.io`, `Sign in again`, `No connection. Your work is saved on this phone`, `Correct this note` (a carer button since Task 18c; it was developer-only before). Add any new developer-only text to this list.
- On web, the production-build check in [web/docs/sentry.md](../../web/docs/sentry.md), section 4.

**Type definitions for the tests.** `tsconfig.json` names `node`, so the type check knows Node's test functions. `@types/node` comes with the Sentry package and is not in `package.json`. If a Sentry update ever removes it, `npx tsc --noEmit` says it cannot find `node`: add it then with `npm install --save-dev @types/node`.

**After adding or renaming a screen,** the type check can complain about an unknown route. Expo writes its list of screens when Metro starts, so start Metro once.

## 5. Accepted audit findings

**Mobile: 6 moderate, all in build-time tools that never ship in the app.** Accepted on 13 Dec 2026, unchanged on 17 Dec. They are two issues counted along their chains:

- `glob` (via `@sentry/bundler-plugins`, pulled in by `@sentry/react-native`): GHSA-qxr8-q827-836c, GHSA-c6wh-w8c3-cv3g.
- `minimatch` (via `@expo/fingerprint`, pulled in by `expo`): GHSA-g3hv-75wg-m249, GHSA-c859-jr93-m5j4.

Re-check on the next Expo or Sentry upgrade. Anything new, or any high or critical finding, stops the update.

**Web: 0.**

**Also expected, not a problem:**

- npm says `@sentry/cli` (2.58.6 and 3.8.0) has install scripts it did not run. They are only needed to upload source maps, which is a later task ([sentry.md](sentry.md), section 8).
- On web, npm prints long "peer dependency" warnings: three lint plugins inside `eslint-config-next` list support only up to eslint 9, and the web app uses eslint 10. They were there before this update; lint passes.

## 6. Known warnings

- **`The package …\expo-router contains an invalid package.json configuration`** (several times at each Metro bundle). It does **not** come from expo-router or our code. `@sentry/react-native` 8.28.1 tries to load `expo-router/build/global-state/router-store`, a file expo-router (58.0.34 and 58.1.1) does not have. Sentry wraps the load in a try/catch and carries on without it; it is used only for route names in performance tracing (off) and Expo Router's per-route error boundaries (not used). The fix would be a Sentry version change, and Sentry is held. A future Sentry upgrade should check whether the warning goes.
- **`Trying to close for the second time`** (7 times on 17 Dec) and **`VirtualizedList: You have a large list that is slow to update`** (once). Both still appear after the update. Development-only. Not fixed by code in this task; see [sync-tests.md](sync-tests.md), Backend fixes item 6.
- **Kotlin "deprecated" lines and "Deprecated Gradle features … incompatible with Gradle 10"** during the Android build. They come from Expo's own native code. The build succeeds.
- **Red `[PowerSync] Sync error … WebSocket` boxes while offline.** Known development-only offline noise.

## 7. Results (17 Dec 2026)

Samsung SM-G960U1 (Galaxy S9), Android 10, new development build, hosted `kharis-care-dev`, as Carer A. Times on the phone come from screen recordings and are approximate. The phone's clock runs about 2 s ahead of the server.

| Check | Result | Evidence |
|---|---|---|
| Type check and lint, both apps; web build | PASS | Web routes `/` and `/_not-found` only; web markers as in its doc: 0 test markers, real setup present |
| Q1 Sign in online | PASS | About 7 s from tap to the notes list; every earlier note Saved |
| Q2 One note online | PASS | About 9 s from tap to Saved (6 s to upload, 3 s for the server copy). One row |
| Q3 Two notes offline | PASS | Sign-out blocked while offline. Back online: on the server after about 16 and 19 s, both Saved after about 24 s. One row each |
| Q4 Force-stop while offline | PASS | The note was still there after reopening offline. Back online: on the server after about 32 s, Saved after about 42 s (the app waited about 20 s after Wi-Fi came back before trying again; known slow reconnect). One row |
| Q5 A note the server holds | PASS | Rejected with its reason about 7 s after the tap; on the server's shelf as `invalid_record`. The next note was Saved about 5 s after its tap |
| Q6 Sentry test error | PASS | Two emails within a minute (regression notice and alert rule). User id, agency id, device, Android version, screen and release only. Still under the Business trial (ends 19 Dec); the plain free plan is checked on Mon 21 Dec |
| Q7 Console noise | Recorded | `Trying to close for the second time` 7 times, `VirtualizedList` once |
| Server checks | PASS | 5 rows for `Q%`, all Carer A's; no duplicates; no leaks |
| Production bundle | PASS | 0 files for all 20 developer-only texts and the old drop policy; the 3 control texts found |

No note was lost or duplicated.
