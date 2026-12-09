# Handoff

> Written 2026-12-09 on fix/release-publish-attestation (T58, one commit on top of #393's branch
> fix/timing-bounds-and-leak-guard), from main `03b1b2f8` (1.0.0-rc.2's release). Nothing of it is pushed.
> Every push, merge, release and issue edit needs the maintainer's yes.

## In flight
- **1.0.0-rc.2 is out** (2026-12-08): RubyGems `1.0.0.pre.rc.2` (prerelease), tags `v1.0.0.pre.rc.2` and
  `rails_error_dashboard/v1.0.0-rc.2` on `03b1b2f8`, the GitHub release marked Pre-release. Release run
  48039964691 is red on `publish` after a good push: `rubygems-await` crashed under Bundler 4.1.1 (T58).
- **`hardening-1-0-rc2`**: T1 to T57 done (T56, T57 in #393, open, CI green); T58 committed locally as `810687fa`
  (release-gem v1.5.0, publish bundle in `vendor/bundle`), not pushed; it stays open until the next release's
  publish job passes with an attestation. Due before 1.0.0. The tracking issue is #374: never close it.
- **T59** (REQ-46's example made its own root, so it passes in a checkout of any name), committed locally on
  the same branch, added under the No Known Gaps rule.
- **Held until this PR is merged and every run is green**: the demo's update workflow with `version=1.0.0-rc.2`,
  then `smoke-test-demo.yml` (the release run skipped it). Each needs its own yes.

## Core rules
- **A failing test stops everything** (the maintainer's rule, 2026-12-08, no exceptions): while any test
  fails, locally or in CI, nothing moves forward. A flaky or one-off failure counts; a passing rerun clears
  nothing. Before every forward step, read every CI run on the commit and on main since the last all-green
  state (`gh run list --created '>=<date>'`), not only the runs you were watching.
- **No Known Gaps** (CLAUDE.md, Core Principles): a gap found during work is fixed, never shipped as "known, not
  changed". PostgreSQL is about 99% of users: a PostgreSQL-only gap is never an edge case.

## Done (2026-12-08, with the maintainer's yes at each step)
- The `rubygems` environment requires the maintainer's review (AnjanJ), self-review allowed, `main` only.
- #392 (`Release-As: 1.0.0-rc.2`): the upgrade guide names rc.2's three migrations and the MySQL `insert_all`
  caveat; the release and demo-update skills corrected.
- Chaos 1,742/1,742 on `ac37ae2f`; upgrade matrix 41 upgraded, 13 don't install, 0 failed; #376 merged as
  `03b1b2f8` after CI 29/30 (Overhead benchmark skipped); the deployment approved through the API.
- T56 (REQ-89): ten checkout-bound examples check the timeout Rails' `acquire_connection` receives. Cause of
  `2503faf0`'s red Rails 7.2 row: a 50 ms window on a timed wait; a late wake-up, not GC.
- T57 (REQ-90): `spec/support/committed_rows_guard.rb` fails a transactional example that starts or ends with
  RED rows committed. Cause of `8ccdc73b`'s red mysql row, reproduced exactly: a table rename in
  `failure_log_privacy_spec.rb` committed a `Dummy` application (fixed by #383; nothing caught it then).

## Next step
1. The maintainer acks run 48039964691's `publish` job; then #393 merges with a yes, and every run on main is read.
2. Rebase this branch onto main (`git rebase --onto origin/main fix/timing-bounds-and-leak-guard`), run the full
   suite, then push and open its PR (body: `tasks/scratch/pr-t58-body.md`), each with a yes.
3. After main is green: the demo dispatch, then the smoke test, each with a yes. #380 (setup-ruby, and the
   same release-gem line) gets its own yes after a rebase.
4. The next release's publish log must not say "Failed to push with attestation"; then tick T58.

## Open questions
- A test gate is live on the maintainer's machine: run every test command as `claude-test <command>`, or a hook
  refuses it; a gate refuses merges, releases, dispatches and pushes to main while a recorded test run or a CI
  check on the moved commit or on main is red. Main's `03b1b2f8` carries the red `publish` job (T58), so every
  forward step here is refused until the maintainer runs `claude-test ack <check-run-url> "<reason>"` in
  their own terminal; Claude can't.
- Making the `mysql-8.0`, `mariadb` and nine "Host conditions" rows required checks (a ruleset change).
- Dependabot #371 (shoulda-matchers 8), #372 (rspec-rails 8.1), #390 (webmock 4): dev-only majors, BEHIND main
  (the ruleset is strict). #371's and #372's red mysql rows (2026-11-22, on `fa1b4696`) were the leaked
  application row #383 fixed. Locally, all three applied together on #393's head (conservative update:
  shoulda-matchers 8.0.1, rspec-rails 8.1.0, webmock 4.4.0): full suite 7,847/0 on SQLite, 2026-12-09. The
  outside contributor closed #389 themselves on 2026-12-08 (empty by then).
- Four old worktrees and 32 old local branches; ten branches equal their merged PR's head, five hold content
  main doesn't have (`docs/qa-0-12-1-hardening-spec`, `docs/support-offers`, `fix/keep-module-name`,
  `spec/release-1-0-rc1`, `spec/remote-transport`). Deleting any needs a yes.

## Do not forget
- **A savepoint that commits hands its callbacks to the transaction around it:** it reads closed while they
  still wait. Rails 7.2 and 8.0 keep no link from a savepoint to its parent.
- **Random probe text can be redacted:** 16 digits in a row are a card number to `SensitiveDataFilter`; put a
  letter before random hex in any message a test looks up.
- **zsh doesn't word-split `$var`:** `for x in $list` and `set -- $db` run once with the whole string; use
  `${=var}` or a bash script.
- **bundle-audit reads a fresh advisory database at every commit:** a new advisory against the git-ignored
  Gemfile.lock blocks commits with nothing changed here; bump the gem conservatively in the lockfile.
- **No Known Gaps:** never offer "known, not changed"; size a failure window by reproducing it.
- **Probe frames as RED stores them:** since #115 stored frames are shortened (`gems/...`, `ruby/...`,
  root-relative). Probe a frame filter with whole traces, not one line: `from_attributes` picks three lines
  before dropping unparseable ones.
- **Run the full suite before a push:** lefthook runs only changed specs, so a stale example in another file
  (a5905cbd) survives until a full run.
- **A new migration joins registries:** `spec/db/migrations/round_trip_spec.rb` lists every migration with an
  `*_exists?` call; `spec/docs/rollback_docs_spec.rb` counts every file containing the word
  `IrreversibleMigration`, comments included. `bin/check-schema-parity` must pass, and
  `spec/dummy/db/schema.rb`'s version moves with it. A new index on an existing table must pass
  `spec/migrations/concurrent_index_spec.rb`.
- **Hosts keep copies of RED's migrations:** the installer copies only a missing one, so editing a shipped
  migration reaches only hosts that copy it later; say what a host with the old copy does.
- **Copied migration code runs against a later schema:** list every table pointing at the rows it moves or
  deletes, and probe the copy on today's schema.
- **Migration specs** use `type: :migration` and `self.use_transactional_tests = false`; without the type,
  spec/support/database_cleaner.rb wraps the example in a transaction anyway.
- **A stubbed `column_names` hides the write:** test a missing-column guard by what reaches `update!`.
- **Occurrence rows are timestamps:** anything that deletes a live group's occurrences must bucket them first.
- **The test transaction isn't joinable:** code that rolls back its own work uses `requires_new: true`, and its
  test also runs it inside `ErrorLogsRecord.transaction { }`.
- **A test double for `Rails.cache`** must answer every method the page calls.
- **Other Rails versions for specs:** `tasks/scratch/rails72/Gemfile` and `tasks/scratch/rails80/Gemfile` are
  bundled; run with `RAILS_VERSION=<x.y> BUNDLE_GEMFILE=<that>`. The repo's Gemfile.lock stays on 8.1.4.1.
- **MySQL 8.4 locally:** never touch the Homebrew `mysql` service on 3306. Docker Desktop must be running;
  recreate `red-mysql84` on 127.0.0.1:3307 and load the time zone tables. DDL in a spec breaks on MySQL inside
  the test transaction: probe a migration's down outside it.
- **PostgreSQL 16** on /tmp:5432: `createdb -h /tmp <name>`, `DATABASE_URL="postgres:///<name>?host=/tmp&pool=10"`.
  `UPDATE pg_index` needs a superuser: the local user and CI's `postgres:16` user both are.
- **spec-check's file rule:** of two tasks listing one file, the later one in tasks.md's order must name the
  earlier in After (T30 after T20, T34 after T27, T20 after T18, T28 after T20, T37 after T34, T38 after T19,
  T46 after T21, T39 after T46; file overlaps only).
- **Commit signing goes through 1Password**; after a long hook it can fail: HEAD doesn't move, files stay
  staged; ask the maintainer to unlock, then retry.
- **Agents and the working tree:** start a reviewer with `isolation: "worktree"`, give it the branch SHA, have it
  read with `git diff <base> <sha>` and `git show <sha>:<path>`, and check `git status`, `git stash list`, the
  reflog and `git worktree list` afterwards.
- **MySQL test databases migrate at boot:** a migration recorded while it was an empty stub stays recorded;
  delete its `schema_migrations` row. `index_name_exists?` answers nil, not false, on MySQL. `insert_all` writes
  every key it is given, generated columns included (error 3105). A locking read waiting on a lock isn't always
  in `INNODB_TRX`: assert the wait through the thread. MariaDB 11.4 runs in `red-mariadb114` on 3308.
- **rspec processes in parallel** share the dummy app's `tmp/cache` (Errno::ENOENT): run suites one at a time.
- **Flash text is HTML-escaped by the layout** before `showToast` inserts it: a link can't travel in a flash.
- Rules: commit with `LEFTHOOK_EXCLUDE=chaos-tests` only for docs-only commits; write "Refs #N"; one commit per
  task, staged by name; every merge, release, push or setting change needs a yes.
- **A release's tags:** the gem's own is RubyGems' spelling, `v1.0.0.pre.rc.N`; release-please's is
  `rails_error_dashboard/v1.0.0-rc.N`.
- **release-please writes `closes #374`** after every entry whose squash body says `Refs #374`: take those lines
  out of the release PR's body and its changelog before merging, or #374 can close.
- **The `rubygems` environment holds `publish`:** approve with
  `gh api -X POST repos/AnjanJ/rails_error_dashboard/actions/runs/<id>/pending_deployments -F 'environment_ids[]=25013315329' -f state=approved -f comment=...`.
- **Held bot runs read "failure" later:** CI held for approval on a release-please head ran 0 jobs, and GitHub
  marks it failed when the PR closes. It proves nothing either way; the head after a human push runs unheld.
- **The demo takes a prerelease only by name:** dispatch `update-demo-release.yml` with `-f version=1.0.0-rc.N`.
- **A probe in `after(:each)` runs before the cleaner's deletion** for `:non_transactional` and `:migration`
  groups: count committed rows in `before(:each)` (through a connection of its own) to see real leaks.
- **Timed waits on shared runners:** assert the timeout handed to Rails, and bound the wait halfway to the
  longer one it replaces; a window of 50 ms fails on a late wake-up.
- **release-gem signs outside the bundle, from Ruby's gem directory:** `gem exec sigstore-cli` loads the newest
  json installed there. Keep the publish job's bundle in `vendor/bundle`, or json 3 breaks the attestation.
- **The gate records deliberate red runs too:** a test-first or break run through `claude-test` stays a failure
  until the same command passes; rerun it green before any forward step.
  Records are keyed by the command, not the checkout: a run in another worktree replaces this one's.
- **A red job with no runner and no steps** ("The job was not acquired by Runner of type hosted") is GitHub's
  capacity, not a test: no log exists. Only the maintainer can ack it.
