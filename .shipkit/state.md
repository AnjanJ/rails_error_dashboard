# Handoff

> Written 2026-11-30 on feat/hardening-dashboard-queries (PR 8), from main `caccfffe`. Nothing is pushed.
> The push, opening the PR, each later push and the merge each need the maintainer's yes.

## In flight
- **`hardening-1-0-rc2`**: T1-T40, T46-T50, T52 and T53 are done. PRs 1-7 and 9-12 are squash-merged (#373,
  #375, #377, #378, #379, #381, #383, #384, #385, #386, #387). PR 8 (T22-T27, T39, T40, T50, T52, T53) is done
  on this branch and waits for the maintainer's yes to push and open its pull request. Then PR 13 (T41-T45,
  T51, T54: known gaps), then the rc.2 cut, due 2026-12-11.
- The tracking issue is #374: items 1-7 and 9-12 ticked. Item 8 is PR 8 and item 13 is PR 13. Never close it.

## Core rule
- **No Known Gaps** (CLAUDE.md, Core Principles; MemPalace wing `rails_error_dashboard`, room `general`): a gap
  or bug found during work is fixed, never left in the codebase or shipped as "known, not changed". In the
  current PR when it's in that PR's area; otherwise a task in the current spec, due before the next release,
  and the maintainer is told. PostgreSQL is about 99% of users: a PostgreSQL-only gap is never an edge case.

## Done (2026-11-29 to 2026-11-30, PR 8, on this branch, each task with the maintainer's yes)
- T22-T27, T39 and T40: keyboard shortcuts, CSP nonces and `style-src-attr`, MTTR in SQL, cached filter
  options, local-variable capture by location, example plugins, the resolver recorded, baselines counting
  buckets. Each commit body has its tests and breaks.
- T50 (REQ-82, amended twice): Ruby's and gems' frames by where the file is, in five readers; Rails' frames
  labelled; gem names and stored app paths on the error page. `spec/support/frame_corpus.rb` holds typical
  installs' frames and copies of rc.1's rules.
- T53 (REQ-85): a view error's v2 identity no longer holds ActionView's per-process method name.
- T52 (REQ-84, amended and narrowed): `from_attributes` reads Ruby 3.4's labels as 3.3's and counts a
  compiled template's frame.
- a5905cbd: two workflow examples T39 missed. REQ-86 and T54 (crash backtraces relative to the crashing
  app's root) were added to PR 13.
- Before the push: full suite 0 failures on SQLite, PostgreSQL 16.16 and MySQL 8.4.13; the shipkit reviewer
  PASS (14 of 14 MET); the added lines and messages checked for private data and closing keywords.

## Next step
1. With the maintainer's yes: push the branch and open PR 8 with `tasks/scratch/pr8/pr_body.md` (git-ignored).
   Then watch CI; merge (squash) only after a yes. Then PR 13 from main.

## Open questions
- MySQL and MariaDB versions: T51 in PR 13; the maintainer picks them.
- The 9 "Host conditions" CI rows: adding them to main's ruleset is a GitHub setting and needs a yes.
- Release-please's #376 must not be merged; rc.2 is cut with a `Release-As: 1.0.0-rc.2` commit after PR 13. The
  rc.2 notes must say a manual `gem push` needs MFA, that notifications now retry (duplicates; the delivery
  header), that `log_level` defaults to `:error`, that captures inside a host transaction wait for it to end,
  that `occurrence_retention_days` exists and the overdue-retention banner can appear, that `dashboard_actor`
  exists and existing names show as unverified, that a PostgreSQL migration builds the group-identity index
  if a failed build left it invalid or missing (a host that dropped it gets it back, duplicates merged), and
  that `20260915000001` now merges everything that points at a duplicate. From PR 12: on MySQL and MariaDB
  `20261129000001` merges duplicate groups and adds a virtual `group_identity` column with a unique index (host
  code that copies an error log's attributes into `insert_all` must leave it out); reopening or assigning a
  resolved duplicate refuses with a link; the environment backfill reports rows it left.
  From PR 8: see its pull request's "For the rc.2 notes" (view errors keep one group; apps in folders named
  ruby/ or gems/ keep their frames; crash groups change once on Ruby 3.4+ and with templates or <internal:
  frames; CSP style nonce and style-src-attr; line-numbers plugin gone; shortcuts; the resolver recorded;
  "System" comments; filter options cached 5 minutes; the 84-day retention warning gone; example plugins).
- The Upgrade Path job runs only on release PRs and migration PRs (a CI change needs a yes).
- Not code, untouched: dependabot #371, #372, #380; four old worktrees and about 30 old local branches.

## Do not forget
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
