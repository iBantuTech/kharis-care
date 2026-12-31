# Kharis Care: the web app

The manager screens: today's visits, one visit, adding a visit. Built with Next.js, React and Tailwind.

| Read this | For |
|---|---|
| [docs/manager-screens.md](docs/manager-screens.md) | What it does, **the rules for all web code**, the known limits, the checklist and the demo script |
| [docs/sentry.md](docs/sentry.md) | Error reports |
| [../backend/docs/manager-reads.md](../backend/docs/manager-reads.md) | The functions of the database that give the data, and what is logged |
| [../mobile/docs/packages.md](../mobile/docs/packages.md) | Which package versions we hold, and why |

Fake data only. The repository is public: no keys, passwords or real names, anywhere.

## Settings

Copy `.env.example` to `.env.local` (gitignored) and fill in the three values from the dashboards. Only the **public** (publishable) Supabase key, never a secret or service key.

## Commands

From `C:\dev\kharis-care\web`, one at a time:

| Command | What it does |
|---|---|
| `npm ci` | Installs exactly the packages of `package-lock.json` |
| `npm run dev` | Development server, with the Sentry test page |
| `npm run build` | The production build. Needed again after every change, of `.env.local` too |
| `npm start` | Runs the production build. For tests by hand and the demo |
| `npm test` | All tests, with Node's own test runner (Node 24) |
| `npm run lint` | The lint rules |
| `npx next typegen`, then `npx tsc --noEmit` | The type check. The first one is needed once in a fresh copy |

Both servers answer on `http://localhost:3000`, on this laptop only.

GitHub runs the type check, lint, tests and build on every pull request: [../backend/docs/ci.md](../backend/docs/ci.md), section 9.
