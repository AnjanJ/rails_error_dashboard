# Handoff

> Written 2026-11-29 on feat/hardening-migrations (PR 9: T28, T29, T37), after `91ad6c7f`; this note is the
> branch's last commit. Nothing is pushed. The push, opening the PR, each later push and the merge each need
> the maintainer's yes.

## In flight
- **`hardening-1-0-rc2`**: T1-T21 and T28-T37 are done. PRs 1-7, 10 and 11 are squash-merged (#373, #375, #377,
  #378, #379, #381, #383, #384, #385). PR 9 is this branch, not yet pushed. Left: PR 8 (T22-T27, dashboard and
  queries), and the known gaps the maintainer places (below). rc.2 is due 2026-12-11.
- The tracking issue is #374, items 1-7, 10 and 11 ticked. Tick PR 9's item (item 9), adding "(#N)", when it
  merges (only with a yes). Change only that line, diff the body before saving, and never close it.

## New core rule (2026-11-29)
- **No Known Gaps** (CLAUDE.md, Core Principles; MemPalace wing `rails_error_dashboard`, room `general`): a gap
  or bug found during work is fixed, never left in the codebase or shipped as "known, not changed". In the
  current PR when it's in that PR's area; otherwise a task in the current spec, due before the next release,
  and the maintainer is told. PostgreSQL is about 99% of users: a PostgreSQL-only gap is never an edge case.

## Done this session (2026-11-29)
- Check-ins with the maintainer, each "yes to all": the repair's `down` does nothing; the round-trip registry
  and schema.rb's version; a genuinely failed build in T28's test; T29 reads raw SQL and accepts an
  `algorithm:` value containing `:concurrently`; the repair merges every table that points at an error log,
  one transaction per group; the repair also builds a missing index; the No Known Gaps rule.
- `3f96c6e6` T28 (REQ-48): `db/migrate/20261121000002_repair_group_identity_index.rb`. On PostgreSQL, when
  the index is invalid (and since `140b0fc1`, missing): merge duplicates, then drop (if there is one) and build
  the index, both concurrently. The merge moves occurrences, comments and occurrence contexts, adds the losers'
  event-count buckets into the survivor's (`ON CONFLICT`), deletes their cascade patterns, and locks each
  group's rows in its own transaction. `down` does nothing.
- `c0fdeed2` T29 (REQ-49): `spec/migrations/concurrent_index_spec.rb`, a Prism scan of migrations after
  `20261015000002`. Over every migration it flags 17 from before rc.1.
- `0f8d5e24` ticks for T28-T29 and an earlier handoff; `abe8df70` the rule in CLAUDE.md.
- `140b0fc1` (REQ-48 amended to "invalid or missing"): a probe showed a build that fails on a lock timeout
  leaves no index, and a re-run that acted only on an invalid one wrote nothing. The new test injects that
  failure for real: a second connection takes the table's lock just after the repair's drop.
- `91ad6c7f` T37 (REQ-70, new): `20260915000001`'s merge does the same as the repair's (buckets one at a time,
  for SQLite), reversing the earlier yes to leave it alone. TROUBLESHOOTING (both copies) tells a host stuck on
  the old copy to replace it, and that each failed run of the old copy over-counted the survivor.
- This commit: T37 ticked; this note.
- Numbers: full suite at `91ad6c7f`, 7,630 examples, 0 failures, 17 pending (SQLite; `bin/check-schema-parity` agrees). Lefthook's chaos run: 1,742 passed at each code commit. The migration and docs
  specs (`spec/migrations spec/db/migrations spec/docs`): 641 examples, 0 failures on SQLite, PostgreSQL 16 and
  MySQL 8.4. Deliberate breaks: T28 23, T29 10, T37 12, all caught.
- The shipkit reviewer, at `91ad6c7f`: PASS, REQ-48, REQ-49 and REQ-70 MET, nothing beyond the spec but the
  CLAUDE.md rule, no decision unfollowed.

## Next step
1. Ask the maintainer to push the branch and open PR 9. It adds and changes migrations, so CI's Upgrade Path
   job runs; T28 is done only when CI's PostgreSQL adapter job passes. When CI is green, they decide on the
   squash merge; then, with a yes, tick #374's item 9, adding "(#N)". Then the known gaps as they place them,
   and PR 8 (T22-T27) from the new main: read tasks.md and design.md for its designs first.

## Known gaps waiting for the maintainer's placement (the rule says each gets fixed)
- MySQL has no group-identity index (`20260915000001`: no partial indexes), so two racing captures can open
  two groups there. Needs a design choice: a generated column with a unique index, or a functional index.
- `UpdateErrorStatus` resolving through a status change records no resolver.
- Baselines read no event-count buckets (REQ-66 only warns), so they undercount after occurrence retention.
- Who assigned an error is unrecorded (an `assigned_by` column was rejected as a feature on 2026-11-28).
- The REQ-52 test "stops counting blocks Rails never ran" relies on `GC.start`; the intermittent sync-app E0
  chaos failure from PR 5 has no root cause yet.
- `CreateIssueJob`'s unreachable rescue; debug detail lines double the "[RailsErrorDashboard]" prefix;
  `_guides/notifications.md` lacks "Muting Notifications"; SimpleCov's `add_filter` deprecation;
  spec/integration/host_conditions_spec.rb cites the slug and REQ numbers apart; PROJECT_MAP.md and ROADMAP
  "Next up" are stale; the release-1-0-rc1 spec has drifted from its paths.
- Not code: dependabot #371, #372, #380; four old worktrees and about 30 old local branches.

## Open questions
- The 9 "Host conditions" CI rows: adding them to main's ruleset is a GitHub setting and needs a yes.
- Release-please's #376 must not be merged; rc.2 is cut with a `Release-As: 1.0.0-rc.2` commit after PR 8. The
  rc.2 notes must say a manual `gem push` needs MFA, that notifications now retry (duplicates; the delivery
  header), that `log_level` defaults to `:error`, that captures inside a host transaction wait for it to end,
  that `occurrence_retention_days` exists and the overdue-retention banner can appear, that `dashboard_actor`
  exists and existing names show as unverified, that a PostgreSQL migration builds the group-identity index
  if a failed build left it invalid or missing (a host that dropped it gets it back, duplicates merged), and
  that `20260915000001` now merges everything that points at a duplicate.
- The Upgrade Path job runs only on release PRs and migration PRs (a CI change needs a yes).

## Do not forget
- **No Known Gaps:** never offer "known, not changed"; size a failure window by reproducing it.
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
  earlier in After (T30 after T20, T34 after T27, T20 after T18, T28 after T20, T37 after T34; file overlaps
  only). That is why T37 sits in its own section after T36.
- **Commit signing goes through 1Password**; after a long hook it can fail: HEAD doesn't move, files stay
  staged; ask the maintainer to unlock, then retry.
- **Agents and the working tree:** start a reviewer with `isolation: "worktree"`, give it the branch SHA, have it
  read with `git diff <base> <sha>` and `git show <sha>:<path>`, and check `git status`, `git stash list`, the
  reflog and `git worktree list` afterwards.
- Rules: commit with `LEFTHOOK_EXCLUDE=chaos-tests` only for docs-only commits; write "Refs #N"; one commit per
  task, staged by name; every merge, release, push or setting change needs a yes.
