# Handoff

> Written 2026-11-29 on feat/hardening-migrations (PR 9: T28, T29), after `c0fdeed2`; this note is the
> branch's last commit. Nothing is pushed. The push, opening the PR, each later push and the merge each need
> the maintainer's yes.

## In flight
- **`hardening-1-0-rc2`**: T1-T21 and T28-T36 are done. PRs 1-7, 10 and 11 are squash-merged (#373, #375, #377,
  #378, #379, #381, #383, #384, #385). PR 9 is this branch, not yet pushed. Left: PR 8 (T22-T27, dashboard and
  queries). rc.2 is due 2026-12-11.
- The tracking issue is #374, items 1-7, 10 and 11 ticked. Tick PR 9's item (item 9), adding "(#N)", when it
  merges (only with a yes). Change only that line, diff the body before saving, and never close it.

## Done this session (2026-11-29)
- Two check-ins with the maintainer, both "yes to all":
  - the repair's `down` does nothing (the index is `20260915000001`'s; `db:rollback` still stops there, the
    rollback docs are unchanged); round_trip_spec.rb lists it in `already_up_and_down`; schema.rb's version
    moves; T28 also reproduces a genuinely failed concurrent build; T29 reads raw `CREATE INDEX` SQL and accepts
    an `algorithm:` whose value has `:concurrently` in it;
  - after a probe showed `20260915000001`'s merge failing on today's schema, the repair merges every table that
    points at an error log, one transaction per group; `20260915000001` itself is left alone (noted below).
- `3f96c6e6` T28 (REQ-48): `db/migrate/20261121000002_repair_group_identity_index.rb`. On PostgreSQL, when
  `pg_index.indisvalid` is false: merge duplicates, then drop and build the index, both concurrently.
  - The merge moves occurrences, comments and occurrence contexts to the survivor, adds the losers' event-count
    buckets into the survivor's (`INSERT ... ON CONFLICT`), deletes their cascade patterns (rebuilt from
    occurrences), and locks each group's rows in its own transaction.
  - Merge before drop (the design said drop first): after any failure the index is still invalid and the next
    `db:migrate` repairs it. design.md has the amendment.
  - 21 deliberate breaks, all caught against the final spec.
- `c0fdeed2` T29 (REQ-49): `spec/migrations/concurrent_index_spec.rb`, a Prism scan of migrations after
  `20261015000002`. 10 deliberate breaks, all caught. Over every migration it flags 17 from before rc.1.
- This commit: T28 and T29 ticked; T28's file list names round_trip_spec.rb and schema.rb.
- Numbers: full suite at `c0fdeed2`, 7,625 examples, 0 failures, 14 pending (SQLite; `bin/check-schema-parity` agrees). Lefthook's chaos run: 1,742 passed at both code commits. The migration specs
  (`spec/migrations spec/db/migrations spec/docs/rollback_docs_spec.rb`): 495 examples, 0 failures on SQLite,
  PostgreSQL 16 and MySQL 8.4; the repair spec also on Rails 7.2.4 and 8.0.5.2 on PostgreSQL.
- The shipkit reviewer, at `c0fdeed2`: PASS, REQ-48 and REQ-49 MET, nothing beyond the spec but the two registry
  files, no decision unfollowed.

## Next step
1. Ask the maintainer to push the branch and open PR 9. It adds a migration, so CI's Upgrade Path job runs; T28
   is done only when CI's PostgreSQL adapter job passes. When CI is green, they decide on the squash merge; then,
   with a yes, tick #374's item 9, adding "(#N)". Then PR 8 (T22-T27) from the new main: read tasks.md and
   design.md for its designs first.

## Open questions
- The 9 "Host conditions" CI rows: adding them to main's ruleset is a GitHub setting and needs a yes.
- Release-please's #376 must not be merged; rc.2 is cut with a `Release-As: 1.0.0-rc.2` commit after PR 8. The
  rc.2 notes must say a manual `gem push` needs MFA, that notifications now retry (duplicates; the delivery
  header), that `log_level` defaults to `:error`, that captures inside a host transaction wait for it to end,
  that `occurrence_retention_days` exists and the overdue-retention banner can appear, that `dashboard_actor`
  exists and existing names show as unverified, and that a PostgreSQL-only migration rebuilds an invalid
  group-identity index (it does nothing elsewhere).
- The Upgrade Path job runs only on release PRs and migration PRs (a CI change needs a yes). The intermittent
  sync-app E0 chaos failure from PR 5 hasn't recurred: watch.
- Not verified: the REQ-52 test "stops counting blocks Rails never ran" relies on `GC.start` collecting lost
  waiters; it passed every run so far.
- Known, not changed:
  - `20260915000001`'s merge has the same bug for a host that hasn't run it yet: a duplicate with a comment
    or a cascade pattern fails it on a foreign key, and each retry sums the survivor's count again.
  - The repair acts only on an invalid index (REQ-48). A process killed between its DROP and its CREATE
    leaves no index, and a re-run doesn't build one.
  - Who assigned an error stays unrecorded; `UpdateErrorStatus` resolving through a status change records no
    resolver; baselines read no event-count buckets (REQ-66 only warns).
- Housekeeping, untouched: dependabot #371, #372, #380; four old worktrees beside the repo; PROJECT_MAP.md
  stale; ROADMAP "Next up"; `_guides/notifications.md` missing "Muting Notifications"; `CreateIssueJob`'s
  unreachable rescue; SimpleCov deprecation warnings; spec/integration/host_conditions_spec.rb cites the slug
  and REQ numbers apart; debug detail lines double the "[RailsErrorDashboard]" prefix.

## Do not forget
- **A new migration joins registries:** `spec/db/migrations/round_trip_spec.rb` lists every migration with an
  `*_exists?` call; `spec/docs/rollback_docs_spec.rb` counts every file containing the word
  `IrreversibleMigration`, comments included. `bin/check-schema-parity` must pass, and
  `spec/dummy/db/schema.rb`'s version moves with it. A new index on an existing table must pass
  `spec/migrations/concurrent_index_spec.rb`.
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
- **spec-check's file rule:** of two tasks listing one file, the later in tasks.md must be After the earlier
  (T30 after T20, T34 after T27, T20 after T18, T28 after T20: file overlaps only).
- **Commit signing goes through 1Password**; after a long hook it can fail: HEAD doesn't move, files stay
  staged; ask the maintainer to unlock, then retry.
- **Agents and the working tree:** start a reviewer with `isolation: "worktree"`, give it the branch SHA, have it
  read with `git diff <base> <sha>` and `git show <sha>:<path>`, and check `git status`, `git stash list`, the
  reflog and `git worktree list` afterwards.
- Rules: commit with `LEFTHOOK_EXCLUDE=chaos-tests` only for docs-only commits; write "Refs #N"; one commit per
  task, staged by name; every merge, release, push or setting change needs a yes.
