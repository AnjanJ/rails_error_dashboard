# Handoff

> Written 2026-11-29 on feat/hardening-mysql-group-identity (PR 12: T38), from main `16aaff12`; this note is in
> the branch's first commit, with the spec additions the maintainer approved. Nothing is pushed. The push,
> opening the PR, each later push and the merge each need the maintainer's yes.

## In flight
- **`hardening-1-0-rc2`**: T1-T21 and T28-T37 are done. PRs 1-7, 9, 10 and 11 are squash-merged (#373, #375,
  #377, #378, #379, #381, #383, #384, #385, #386). Left, in the order the maintainer set on 2026-11-29: PR 12
  (T38, group identity on MySQL, design first), PR 8 (T22-T27 with T39-T40), PR 13 (T41-T45, known gaps), then
  the rc.2 cut. rc.2 is due 2026-12-11.
- The tracking issue is #374: items 1-7, 9, 10 and 11 ticked (item 9 reworded to what PR 9 shipped, "(#386)").
  Item 8 is PR 8. PR 12 and PR 13 have no item yet: adding lines to the issue is an edit that needs a yes.
  Never close it.

## Core rule
- **No Known Gaps** (CLAUDE.md, Core Principles; MemPalace wing `rails_error_dashboard`, room `general`): a gap
  or bug found during work is fixed, never left in the codebase or shipped as "known, not changed". In the
  current PR when it's in that PR's area; otherwise a task in the current spec, due before the next release,
  and the maintainer is told. PostgreSQL is about 99% of users: a PostgreSQL-only gap is never an edge case.

## Done (2026-11-29)
- PR 9 merged as `16aaff12` (#386): the repair migration `20261121000002` (invalid or missing index), the
  concurrent-index scan, `20260915000001`'s merge fix (REQ-70), and the rule. CI 27 of 27, Upgrade Path
  included. Branch deleted; the scratch MySQL container and PostgreSQL database removed.
- This branch's first commit: REQ-71 to REQ-78 and T38 to T45 (spec.md, tasks.md), spec.md's "Out of scope"
  amended (editing a shipped migration's merge and the MySQL gap are in scope now), and this note.
- Who assigned an error stays unrecorded: decided 2026-11-28 (REQ-36 amended), not a gap.

## Next step
1. Bring the maintainer T38's design for REQ-71 as a decision record, before any code. Notes, with facts read
   at `e6e29742`, are in `tasks/scratch/next/spec_additions.md`:
   - A: a VIRTUAL generated column (NULL for resolved rows) with a unique index: MySQL 5.7+ and MariaDB 10.2+;
     key about 1,400 bytes in utf8mb4, under InnoDB's 3,072.
   - B: a functional unique index: MySQL 8.0.13+ only; MariaDB has none, and `DATABASE_OPTIONS.md:300`
     covers MariaDB.
   - Either way: merge the duplicates MySQL hosts hold first, and test `FindOrIncrementError`'s
     `RecordNotUnique` retries on MySQL.
   - To verify before deciding: online DDL for the virtual column's index on 8.4; MariaDB behaviour.

## Open questions
- The 9 "Host conditions" CI rows: adding them to main's ruleset is a GitHub setting and needs a yes.
- Release-please's #376 must not be merged; rc.2 is cut with a `Release-As: 1.0.0-rc.2` commit after PR 13. The
  rc.2 notes must say a manual `gem push` needs MFA, that notifications now retry (duplicates; the delivery
  header), that `log_level` defaults to `:error`, that captures inside a host transaction wait for it to end,
  that `occurrence_retention_days` exists and the overdue-retention banner can appear, that `dashboard_actor`
  exists and existing names show as unverified, that a PostgreSQL migration builds the group-identity index
  if a failed build left it invalid or missing (a host that dropped it gets it back, duplicates merged), and
  that `20260915000001` now merges everything that points at a duplicate.
- The Upgrade Path job runs only on release PRs and migration PRs (a CI change needs a yes).
- Not code, untouched: dependabot #371, #372, #380; four old worktrees and about 30 old local branches.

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
