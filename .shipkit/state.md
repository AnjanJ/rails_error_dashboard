# Handoff

> Written 2026-11-29 on feat/hardening-audit-actor (PR 7: T20, T21), after `dde0e8be`; this note is the branch's
> last commit. Nothing is pushed. The push, opening the PR, each later push and the merge each need the
> maintainer's yes.

## In flight
- **`hardening-1-0-rc2`**: T1-T21 and T30-T36 are done. PRs 1-6, 10 and 11 are squash-merged (#373, #375, #377,
  #378, #379, #381, #383, #384). PR 7 is this branch, not yet pushed. Left, in the maintainer's order
  (2026-11-24): PR 9 (T28-T29), PR 8 (T22-T27). rc.2 is due 2026-12-11.
- The tracking issue is #374, items 1-6, 10 and 11 ticked. Tick PR 7's item (item 7), adding "(#N)", when it
  merges (only with a yes). Change only that line, diff the body before saving, and never close it.

## Done this session (2026-11-28 and 29)
- `4d69a250` docs(spec), with the maintainer's "yes to all" of 2026-11-28: assigning is out of REQ-36 to REQ-39
  (`assigned_to` is who should investigate; recording the signed-in user there would let users assign only to
  themselves). New: REQ-67 (with the setting on, the forms ask for no name), REQ-68 (the mute comment and the
  resolution callbacks carry the recorded name), REQ-69 (unmuting clears the mark). Two columns, not three.
- `cf1614c4` T20 (REQ-36 to REQ-38, REQ-68, REQ-69): `dashboard_actor` (nil, frozen at 1.0), run with
  `instance_exec` in `ErrorsController#dashboard_actor_name`; `#recorded_actor(typed)` returns
  `[name, verified]`. Migration `20261121000001_add_actor_verified_to_error_logs.rb`: `resolved_by_verified`
  and `muted_by_verified`, nullable booleans, up/down with existence guards. The six commands take
  `resolved_by_verified:` / `muted_by_verified:` and write a mark only when `ErrorLog.column_names` lists it.
  The webhook's "Webhook" is verified. UPGRADING says names recorded before the upgrade show as unverified.
  - The round-trip registry (`spec/db/migrations/round_trip_spec.rb`) lists the migration with
    `already_up_and_down`; the first full run failed until it did.
  - 19 deliberate breaks, all caught. The pre-migration example first missed its guard: a stubbed
    `column_names` makes Rails drop the column from the UPDATE without a word, so it now checks what the
    commands hand to `update!`.
  - Down and up outside a transaction, by a probe: both columns go and come back on SQLite, PostgreSQL 16 and
    MySQL 8.4.
- `dde0e8be` T21 (REQ-39, REQ-67): an "unverified" badge (`.red-actor-unverified`) after an unverified resolver
  or muter in the sidebar, never the assignee; with the setting on, the resolve and mute modals say "Recorded as
  the signed-in user." instead of a name field. Two keys in 11 locales.
- Full suite at `dde0e8be`: 7,608 examples, 0 failures, 9 pending. Lefthook's chaos run: 1,742 passed at each
  code commit. Each task's specs: 0 failures on Rails 7.2.4, 8.0.5.2 and 8.1.4.1, PostgreSQL 16 and MySQL 8.4.
- The shipkit reviewer, at `dde0e8be`: PASS, 7 MET (REQ-36 to REQ-39, REQ-67 to REQ-69), nothing beyond the spec,
  no decision unfollowed. It noted that design.md's sidebar line numbers are from `4af038d2`, before the change.

## Next step
1. Ask the maintainer to push the branch and open PR 7. This PR adds a migration, so CI's Upgrade Path job runs.
   When CI is green, they decide on the squash merge; then, with a yes, tick #374's item 7, adding "(#N)".
   Then PR 9 (T28-T29) from the new main.

## Open questions
- The UPGRADING bullet for the unverified mark was added during T20 without its own yes; the maintainer can
  drop it before the push.
- The 9 "Host conditions" CI rows: adding them to main's ruleset is a GitHub setting and needs a yes.
- Release-please's #376 must not be merged; rc.2 is cut with a `Release-As: 1.0.0-rc.2` commit. The rc.2 notes
  must say a manual `gem push` needs MFA, that notifications now retry (duplicates; the delivery header), that
  `log_level` defaults to `:error`, that captures inside a host transaction wait for it to end, that
  `occurrence_retention_days` exists and the overdue-retention banner can appear, and now that
  `dashboard_actor` exists and existing names show as unverified.
- The Upgrade Path job runs only on release PRs and migration PRs (a CI change needs a yes). The intermittent
  sync-app E0 chaos failure from PR 5 didn't recur in this branch's chaos runs: watch.
- Not verified: the REQ-52 test "stops counting blocks Rails never ran" relies on `GC.start` collecting lost
  waiters; it passed every run so far.
- Not changed: who assigned an error stays unrecorded (an `assigned_by` column was rejected as a feature);
  `UpdateErrorStatus` resolving through a status change records no resolver.
- Housekeeping, untouched: dependabot #371, #372, #380; four old worktrees beside the repo; PROJECT_MAP.md
  stale; ROADMAP "Next up"; `_guides/notifications.md` missing "Muting Notifications"; `CreateIssueJob`'s
  unreachable rescue; SimpleCov deprecation warnings; spec/integration/host_conditions_spec.rb cites the slug
  and REQ numbers apart; debug detail lines double the "[RailsErrorDashboard]" prefix.

## Do not forget
- **A new migration joins registries:** `spec/db/migrations/round_trip_spec.rb` lists every guarded migration;
  grep spec/ for the newest version number before adding one. `bin/check-schema-parity` must pass, and
  `spec/dummy/db/schema.rb`'s version moves with it.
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
- **spec-check's file rule:** of two tasks listing one file, the later in tasks.md must be After the earlier
  (T30 after T20, T34 after T27, T20 after T18: file overlaps only).
- **Commit signing goes through 1Password**; after a long hook it can fail: HEAD doesn't move, files stay
  staged; ask the maintainer to unlock, then retry.
- **Agents and the working tree:** start a reviewer with `isolation: "worktree"`, give it the branch SHA, have it
  read with `git diff <base> <sha>` and `git show <sha>:<path>`, and check `git status`, `git stash list`, the
  reflog and `git worktree list` afterwards.
- Rules: commit with `LEFTHOOK_EXCLUDE=chaos-tests` only for docs-only commits; write "Refs #N"; one commit per
  task, staged by name; every merge, release, push or setting change needs a yes.
