# Handoff

> Written 2026-12-25 on fix/query-loops, pushed as PR #405.

## In flight
- PR 14 of rc.3's query-loop work (discussion #402) is complete on this branch, from main `1111de1d`: T63
  to T71, one commit each, plus `ba349ff6` (the growth helper no longer depends on test order) and
  `749f8b00` (the list preloads applications only while it shows them). Pushed as **PR #405** with the
  maintainer's yes (2026-12-25); not merged.
- Still owed on #405: the shipkit reviewer and spec-check, which need a session started in
  rails_error_dashboard/ (this one was started in the parent folder), and its CI read job by job. MySQL
  8.0, MariaDB and the Rails 7.2 and 8.0 rows run there for the first time.
- PR 15 (T72 to T78) and PR 16 (T79 to T81) are not started. Open tasks: T58, T62, T72 to T81.
- #404, release-please's "release 1.0.1-rc.2": wrong version for rc.3, do not merge. rc.3 is cut with a
  `Release-As: 1.0.0-rc.3` commit.
- Scratch worktree `.claude/worktrees/n1-probe` (detached at `749f8b00`; its Gemfile adds bullet) and local
  `red_test` databases on PostgreSQL 19 and MySQL: kept for the next two pull requests' cross-checks.

## Done this session
- "yes to all" (2026-12-24), and again on 2026-12-25: push and open the pull request, keep the two
  orders T66 and T67 define, leave #404 alone.
- From the first: #399 merged as `1111de1d`; smoke test 16 of 16; replies posted on #368 and #402.
- T63 `f0cc9762`, T64 `3ea336bf`, T65 `f3af5845`, T66 `56e89523`, T67 `06a448c2`, T68 `8a9c552b`, T69
  `6442d8a0`, T70 `7fc5e964`, T71 `22ad7f67`.
- Every GET route (26) is requested at two data sizes; none grows and none gives Prosopite anything to
  report. Before, at size 5: Overview 138 statements, Platform Comparison 113, Correlation 80, Analytics
  79, User Impact 20. After, at either size: 54, 26, 28, 42, 11.
- Full suite at `62038f55`: 7,962 examples, 0 failures, 29 pending. Every task's specs on SQLite,
  PostgreSQL 19 and MySQL. Chaos tests (7 apps, 1,742 assertions) on every commit.
- By hand, in the scratch worktree at `749f8b00`: 28 page requests, 0 Prosopite reports, 0 Bullet notes
  at both sizes. Whole-suite Prosopite scan: 978 notifications in 227 examples before, 603 in 169 after;
  what is left is the capture path, the jobs and flushes (PR 15, PR 16) and specs that repeat a call.
- Results compared with tasks/scratch/query-loops/golden-before.json: four resolution times move by 0.01
  (confirmed), and two list orders are now defined (below). Nothing else differs.
- The local Gemfile.lock (untracked) was updated twice for advisories the pre-commit audit found: rdoc,
  pagy, action_text-trix, crass (2026-12-24) and simplecov (2026-12-25).

## Next step
Read #405's CI. In a session started in rails_error_dashboard/: the shipkit reviewer for REQ-95, REQ-96,
REQ-97 and REQ-100, and spec-check. Merging #405 needs its own yes. T72 starts from main after the merge.

## Open questions
- Merge #371, #372, #397, #401, #403 after reading their changelogs: each its own yes.
- T58's "Done when" still names #380, closed unmerged. Drop #380?
- New dates for rc.3 and 1.0.0.
- `find_user_email` only finds a user when `config.user_model` is set by hand. Meant?
- A floor of `>= 43.8.3` on pagy in the gemspec? `~> 43.0` already allows the fixed release.

## Do not forget
- Never offer `claude-test ack` for a failing test (tasks/lessons.md, 2026-12-10).
- Lefthook runs the chaos tests (about 4 minutes) on every commit, docs included.
- Run a new growth example alone as well as in the suite: T65's passed only because others ran first.
- A deliberate break that no example catches is a finding: four turned up this way. Break runs go through
  claude-test; end with a passing run of the same command.
- Run the Bullet probe before calling a page task done: it caught a preload T69 added that its own spec
  did not.
- `ErrorsList.call` is called with its filters as bare keywords: it cannot take a keyword argument.
- The raw page measurements from before the work were overwritten by the after ones
  (tasks/scratch/query-loops/pages-k2.json, pages-k5.json). The figures are in spec.md and design.md; the
  probe reproduces them at `1111de1d`.
