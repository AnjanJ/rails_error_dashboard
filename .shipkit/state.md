# Handoff

> Written 2026-12-08 on feat/hardening-known-gaps (PR 13, #391), from main `67ff9d70`, to be true once
> #391 is squash-merged. Every push, merge, release and issue edit needs the maintainer's yes.

## In flight
- **`hardening-1-0-rc2`**: every task, T1 to T55, is done, in 13 squash-merged PRs (#373, #375, #377, #378,
  #379, #381, #383, #384, #385, #386, #387, #388, #391). #391's CI passed at `f4e9f704` (29 checks; Upgrade
  Path skipped); its shipkit review passed (9 of 9). Next: the rc.2 cut, due 2026-12-11.
- The tracking issue is #374: item 13 is ticked with #391 once it merges. Never close it.

## Core rule
- **No Known Gaps** (CLAUDE.md, Core Principles): a gap or bug found during work is fixed, never left in the
  codebase or shipped as "known, not changed". In the current PR when it's in that PR's area; otherwise a task in
  the current spec, due before the next release, and the maintainer is told. PostgreSQL is about 99% of users: a
  PostgreSQL-only gap is never an edge case.

## Done (2026-12-07, PR 13, on this branch, with the maintainer's "yes to all" twice that day)
- T41 (REQ-74): one `[RailsErrorDashboard]` prefix per line; 198 calls fixed; deprecation prefix
  `[RailsErrorDashboard] DEPRECATION:`, stable for 1.x (decision 0011 amended).
- T42 (REQ-75): nine Jekyll copies brought level; `spec/docs/jekyll_copies_spec.rb` checks every line.
- T54 (REQ-86): a crash file records its root; the import stores the backtrace relative to it.
- T55 (REQ-87, new): the user count is bounded on MariaDB (`SET STATEMENT max_statement_time`); found by T51.
- T51 (REQ-83): MySQL 8.0 and MariaDB 10.11 named as the oldest supported; CI rows `mysql-8.0` and `mariadb`
  (not required checks); MariaDB's time-zone command in the docs.
- T45 (REQ-78): CreateIssueJob's dead handlers, SimpleCov deprecations, host_conditions_spec citations,
  PROJECT_MAP, ROADMAP; release-1-0-rc1 and deploy-shape-benchmark moved to `_shipped`.
- T43 (REQ-76): `CaptureWriteGuard::TransactionEnd` prepended to Rails' TransactionManager forgets lost
  captures when no transaction is left open; the first plan (by the capture's own transaction) was wrong for
  savepoints.
- T44 (REQ-77): 30 full_sync runs passed; the E0 mechanism (16 random hex digits read as a card number) was
  reproduced deterministically; eleven chaos probes get a letter, `spec/integration/chaos_probes_spec.rb` scans.

## Next step
1. The rc.2 cut, each step with its own yes: tasks.md "After the gate" (the `rubygems` environment's
   reviewers, `bin/pre-release-test all` and the upgrade matrix on the head, then a commit with
   `Release-As: 1.0.0-rc.2`, the release PR, the demo dispatch). Never merge #376. The rc.2 notes draw on
   "Open questions" below and the bodies of #379 to #391.

## Open questions
- The rc.2 notes must also say (PR 13): one log prefix, and deprecation lines now start
  `[RailsErrorDashboard] DEPRECATION:`; a crash keeps its group across deploys (rc.1 crash groups with frames
  outside app/ regroup once); MySQL 8.0+ and MariaDB 10.11+ are supported; MariaDB's user count is bounded;
  lost captures stop counting at the end of their transaction (RED prepends a hook to Rails' transaction
  manager once a capture waits). Plus the items listed for PRs 6-12 and PR 8's PR body.
- Making the `mysql-8.0`, `mariadb` and nine "Host conditions" rows required is a ruleset change and needs a yes.
  All of them passed on #391.
- The Upgrade Path job runs only on release PRs and migration PRs (a CI change needs a yes).
- Not code, untouched: dependabot #371, #372, #380, #390; outside contributor's #389; four old worktrees and
  about 30 old local branches. The local MySQL and MariaDB containers were removed after #391's CI, with a yes:
  recreate one as the "MySQL 8.4 locally" note below says (8.0 and MariaDB 10.11 the same way, ports 3309, 3310).
- The local, git-ignored Gemfile.lock has rack 3.2.9 and websocket-driver 0.9.2 (bundle-audit failed on 3.2.8
  and 0.9.0).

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
