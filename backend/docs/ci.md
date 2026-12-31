# CI: the checks that run on every pull request

Two workflows: the database tests (sections 1 to 8) and, since Task 19b, the web checks (section 9). Both run on every pull request.

The database tests were built in Task 11 (Phase 0). Workflow: `.github/workflows/database-tests.yml`. Tests: `backend/supabase/tests/database/`.

## 1. What the database workflow does

On every pull request, and on every push to `main`, a fresh GitHub machine (Ubuntu 24.04):

1. checks out the code;
2. installs the Supabase CLI from `backend/package-lock.json` (`npm ci`) and prints its version;
3. starts the local Supabase stack (`npx supabase start`);
4. rebuilds the database from every migration (`npx supabase db reset`);
5. runs every pgTAP test (`npx supabase test db`);
6. stops the stack, always, even after a failure.

These are the same commands you run on your laptop. A failing test makes `test db` exit with an error, which turns the check red. A run takes about 2 to 4 minutes; the job is stopped after 20.

It needs **no secrets**: the local stack runs entirely on the GitHub machine, with fake data from the tests only. It never touches the hosted project.

## 2. The safety rules for both workflows (the repository is public)

- **Triggers:** `pull_request` and `push` to `main` only. Never `pull_request_target` (it would run with the repository's power on code from a pull request). No manual trigger.
- **Token:** `permissions: contents: read`. The run can read the code and nothing else: it cannot push, comment or change settings.
- **Checkout:** `persist-credentials: false`, so the token is not left on disk for later steps.
- **No secrets, no `.env`, no cache, no artifacts.** Nothing secret goes in, nothing leaves the run.
- **Time limit:** 20 minutes (web checks: 15).
- **Concurrency:** a new push to a pull request cancels that pull request's older run (only the latest commit matters there). Every push to `main` gets its own group, so no commit on `main` is ever skipped. (Changed after CodeRabbit's review: with one shared group, GitHub would silently drop a waiting `main` run.)
- **Forks:** GitHub's default setting makes a first-time contributor's run wait for the owner's approval. Leave it on.

If a change to the workflow seems to need a secret, stop: the tests must stay runnable without one.

## 3. Pinned versions, and how to update them

| What | Pinned to | Why |
|---|---|---|
| `actions/checkout` | v7.0.1, commit `3d3c42e5aac5ba805825da76410c181273ba90b1` | A tag can be moved; a full commit SHA cannot. The version is in a comment next to it. Used by both workflows. |
| `actions/setup-node` | v7.2.0, commit `8fccf151e3ba8038c300f83b40c8fd1e94f9c5ce` | Web checks only. Gives the exact Node version (owner's decision, 31 Dec 2026). |
| Node | 24.18.0 | Web checks only. The same as on the laptop: the tests need Node 24. |
| Supabase CLI | 3.6.0, from `backend/package-lock.json` | `npm ci` installs exactly the lockfile's version and checks its integrity hash. The same CLI as on the laptop. |
| Runner | `ubuntu-24.04` | A fixed image, so the machine does not change when GitHub moves `ubuntu-latest`. |

**Why not the Supabase setup action** (`supabase/setup-cli`): it is a composite action that pulls in two more actions and downloads its own packages on every run. Installing from our lockfile means the database workflow's only outside action is `actions/checkout`. (The owner's decision, 2026-12-12.)

**Updating the CLI:** on its own branch, run `npm update supabase` in `backend` (this moves the lockfile only, because `package.json` allows any 3.x), stop the stack before and start it after, then run `db reset` and `test db` locally and push. CI follows the lockfile by itself. Done for 3.5.0 → 3.6.0 in Task 12b (14 Dec 2026), after checking the release notes.

**Local gotcha (3.6.0):** `supabase link` saves the hosted project's service versions in `backend/supabase/.temp/` (gitignored). Its `rest-version` file held `v17.1`, which is not a real PostgREST version. CLI 3.6.0 tried to download that image locally and `supabase start` failed ("postgrest:v17.1 not found"). Fix: rename the file (`Rename-Item supabase\.temp\rest-version rest-version.bak`), and the CLI uses its default PostgREST image. A future `supabase link` writes the bad file again. CI is not affected, because it has no `.temp` folder.

**Updating `actions/checkout` (and `actions/setup-node`, in the same way):** find the release on GitHub (`github.com/actions/checkout/releases`), look up the commit its tag points to (`https://api.github.com/repos/actions/checkout/git/ref/tags/<tag>`; if the result says `"type": "tag"`, follow its `url` once more to reach the commit), and replace both the SHA and the version comment, in both workflow files. Never pin to a tag name alone.

## 4. How to see a run

On GitHub: the repository's **Actions** tab, then **Database tests** or **Web checks** in the left column. Each run shows a green tick or a red cross, the branch and the time. Click a run, then the job (**supabase test db** or **web checks**), then a step to open its log. On a pull request, the same run appears under **Checks**.

To copy a whole log: the gear icon at the top right of the log, then **View raw logs**.

## 5. How to read a failure (database tests; for the web checks see section 9)

**First, which step is red?**

- **"Run the pgTAP tests" is red:** a test failed. Scroll to the end of the step: the **Test Summary Report** names the file and the test numbers. Higher up, each failure looks like this:

  ```
  # Failed test 1: "D01 a new table needs a carer attack decision (add it to pg_temp.carer_expected)"
  #         have: {zz_dummy}
  #         want: {}
  ```

  `have` is what the database gave, `want` is what the test expected. Reproduce it on the laptop with `npx supabase db reset` then `npx supabase test db` from `C:\dev\kharis-care\backend`.

- **A step before the tests is red** ("Install", "Start the local Supabase stack", "Rebuild the database"): the machine could not get ready, which says nothing about the code. A known cause: the CLI downloads its Docker images without signing in, and the download service sometimes answers `toomanyrequests: Rate exceeded`. The CLI retries by itself; if it still fails, click **Re-run jobs** on the run page. "Rebuild the database" red can also mean a broken migration: read its log.

- **The job was stopped after 20 minutes:** the stack hung. Re-run once; if it happens again, stop and look at the "Start" step's log.

## 6. Branch protection (makes the check required)

Done by the owner in GitHub (Claude cannot):

**Settings → Rules → Rulesets → New ruleset → New branch ruleset.** Name `main`, **Enforcement status** Active, **Target branches** → Add target → Include default branch. Tick **Require a pull request before merging** (0 approvals, one-person team) and **Require status checks to pass** → Add checks → **supabase test db**. Leave **Block force pushes** ticked. Save.

From then on a pull request cannot be merged into `main` until the database tests are green.

**After the first green run of the web checks** (Task 19b), add **web checks** in the same place, so that both are required. The names must stay as they are in the workflow files: a required check whose name was changed never arrives, and blocks every pull request.

## 7. The "new table needs a decision" rule

Three tests stop anything new from slipping in unnoticed. They fail until the owner has decided, and the decision is written into the test and the docs.

| Change | Test that fails | What to do |
|---|---|---|
| A new table or view in `public` | `carer_attack_test.sql` D01 (and R01 to R03) | Decide what a carer, a coordinator and a deactivated member may see; add a row to `pg_temp.carer_expected` with the reason. Check D03 (RLS on) and W01 (write rights). |
| A table or view removed | D02 | Remove its row. |
| New write rights for signed-in users | W01 | Decide, then update the expected list in W01. |
| A new RPC in `public` | F01 (and F02 if `anon` can call it) | Decide who may call it; add it to F01. |
| A new RPC in `public`, whatever it does | K01 to K03 | Give it a kind and a return type in `pg_temp.rpc_kinds`: logged read, staff read, upload door or write. A write returns nothing, an id or a number, never data about a client. |
| A new function that shows client or care data | K04 to K07 | It is a **logged read**: it writes one audit event through `private.log_view` and gives no data without it. Add a call in `pg_temp.logged_calls`. See [manager-reads.md](manager-reads.md). |
| A new table that leads to a client or a visit (by foreign key) | `direct_reads_closed_test.sql` C07 | Decide what people may read directly: at most their own rows. Managers get the rest from a logged read. Update the list in the test, and [clients.md](clients.md) if `erase_client` must empty it. |
| A new callable helper in `private` | F03 or F04 | Decide; normally it should not be callable at all. |
| A table added to the `powersync` publication, a publication made "for all tables" or for a whole schema, or a table added to any other publication | `sync_guard_test.sql` S01 to S05 | An owner's decision: PowerSync reads every row and change of every published table. Update S04 and `sync_probe_test.sql` B01 and [sync-probe.md](sync-probe.md). |
| A column added to or removed from a published table (`carer_client_details`, `visit_events`, `visits`, `visit_tasks`, `visit_task_results`, `visit_notes`) | S08 to S14 | An owner's decision: PowerSync receives the column for every agency. Decide too whether the phone gets it (`sync-rules.yaml`). Update the test's list, [visits.md](visits.md), [care-tasks.md](care-tasks.md) or [visit-notes.md](visit-notes.md). |
| A never-publish table published | S07 | Never allowed. Audit events, staff profiles, held records, `clients`, `client_tasks`, `visit_event_extras`, and in future government ID, pay and family tables. |

## 8. How the guards were proven (2026-12-13)

Each guard was made to fail once on purpose, on the laptop, then undone:

- A temporary line `create table public.zz_dummy (id int);` after `create extension` in `carer_attack_test.sql`: D01, D03 and R01 to R03 failed (5 of 50), as designed.
- A temporary line `alter publication powersync add table public.staff_profiles;` in `sync_guard_test.sql`: S04 and S07 failed (2 of 7), as designed.

Both lines sit inside the test's transaction, so nothing really changed; both were removed, and the full run passed again (772 tests in 22 files).

The same method works for any future check: add the line, run `npx supabase test db`, see the failure, remove the line by hand (not with `git checkout` if the file is not committed yet).

Proven on GitHub too, after PR #17 was merged: a throwaway branch `throwaway-red-check` with a one-test file that always fails (`RED01 deliberate failure: CI must turn red`), opened as draft pull request #18. Database tests run #7 failed on "Run the pgTAP tests" only (Files=23, Tests=773, Result: FAIL; the 22 real files were all ok), and "Stop the stack" still ran. #18 was closed without merging and the branch deleted.

## 9. The web checks (Task 19b)

Workflow: `.github/workflows/web-checks.yml`. On every pull request and every push to `main`, a fresh GitHub machine:

1. checks out the code and installs Node 24.18.0;
2. `npm ci`: exactly the packages of `web/package-lock.json`;
3. `npx next typegen` and `npx tsc --noEmit`: the type check (the first command writes the types of the pages, which a fresh copy does not have);
4. `npm run lint`;
5. `npm test`: the rules, the words, the sign-in, the calls, and the guards;
6. `npm run build`: the production build.

It needs **no settings and no secrets**: the build works without them, and no test talks to a server.

**It runs on every pull request, without a path filter,** also when only `backend/` or `mobile/` changed. A required check that does not run would block that pull request for ever. The tests also read files outside `web/`: they compare the words and masks with `mobile/src` and the server's texts with the migrations.

**A red run:** open the red step. To see the same on the laptop, run its command in `C:\dev\kharis-care\web`. A failure in `guards.test.ts` names the file, the line and the rule: read the rules in [web/docs/manager-screens.md](../../web/docs/manager-screens.md), section 3, and change the code, not the guard. A new rule or exception is the owner's decision.

**Proven on 31 Dec 2026** in copies on Windows (executor) and Linux (auditor): all steps green; a planted type error, lint error and failing test each end with an error. The first run on GitHub comes with the pull request of Task 19b.
