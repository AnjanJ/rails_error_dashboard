# Handoff

> Written 2026-12-26 at commit `12bd95e6` on fix/query-loops-jobs. Not pushed.

## In flight
- PR 15 of rc.3's query-loop work (discussion #402): jobs, flushes and batch actions, on this branch from
  main `7449ee8f`. T72, T73, T74 and T75 are done, one commit each, plus `fea3f741` (the growth helper
  records only the block it measures). T76, T77 and T78 are next. **Not pushed, no pull request.**
- PR 14 (T63 to T71, the dashboard pages) merged as `7449ee8f` (#405) with the maintainer's yes on
  2026-12-25; main's four runs on it are green. The shipkit reviewer and spec-check never ran on it: the
  sessions that did the work were started in the parent folder and have neither.
- PR 16 (T79 to T81: capture path, host defaults, guide) is not started.
- Open tasks: T58, T62, T76 to T81.
- #404, release-please's "release 1.0.1-rc.2": wrong version for rc.3, do not merge. rc.3 is cut with a
  `Release-As: 1.0.0-rc.3` commit.
- Scratch worktree `.claude/worktrees/n1-probe` (detached at `749f8b00`; its Gemfile adds bullet) and local
  `red_test` databases on PostgreSQL 19 and MySQL: kept for the cross-checks.

## Done since the last handoff
- #405 pushed, CI green on both commits (29 pass, 1 skipped), squash-merged.
- T72 `d4e9a135`: one catalog query a retention pass and a storm flush, not one a bucket.
- T73 `69da7b7a`: baselines a period at a time. **Bug fixed:** a group with no platform made the run raise
  ("Platform can't be blank") and left every later pair without a baseline.
- T74 `a868223d`: cascade detection reads once for all its pairs and writes each pair once.
- T75 `12bd95e6`: the three tracker flushes through `Commands::CounterRows`. **Bug fixed (REQ-101):** two
  flushes of one Rack::Attack or swallowed-exception counter at once lost a count (5 + 3 + 2 stored 7).
- Each task on SQLite, PostgreSQL 19 and MySQL, with deliberate breaks all caught (6, 10, 8, 11).
- The local Gemfile.lock (untracked) was updated again for advisories the pre-commit audit found:
  simplecov and puma. Both are development gems.

## Next step
T76: the storm flush reads its candidate groups once (`commands/flush_storm_counts.rb`,
`reconcile_entry_count`). Keep the locked re-read of a resolved candidate, add rows this batch creates or
re-hashes to the in-memory index, and reproduce the choice order: v2 before v1, exact environment before
none, latest `last_seen_at`. It is a capture-path task: record `bin/benchmark`'s storm-check median.

## Open questions
- An existing example was changed in T75 (flush_missing_translations_spec.rb, the insert-race one): it
  hooked the per-key `find_by` the task removes. Same outcome asserted. Confirm.
- T72's writes stay one a bucket, though its title says a batch at a time. Confirm, or ask for the batch.
- Merge #371, #372, #397, #401, #403 after reading their changelogs: each its own yes.
- T58's "Done when" still names #380, closed unmerged. Drop #380?
- New dates for rc.3 and 1.0.0.
- `find_user_email` only finds a user when `config.user_model` is set by hand. Meant?
- A floor of `>= 43.8.3` on pagy in the gemspec? `~> 43.0` already allows the fixed release.

## Do not forget
- Never offer `claude-test ack` for a failing test (tasks/lessons.md, 2026-12-10).
- Lefthook runs the chaos tests (about 4 minutes) on every commit, docs included.
- Run a new example alone and under several seeds, not only in the suite: three order dependences turned
  up this way (a cold schema cache, Prosopite's own first report, a constant not yet loaded).
- A deliberate break that no example catches is a finding. Break runs go through claude-test; end with a
  passing run of the same command.
- Run the Bullet probe before calling a page task done.
- Existing specs reach into these classes: `ErrorsList.call` and the flush commands are called with bare
  keywords, `send(:current_application_id)`, `send(:calculate_daily_baseline)`, `send(:bucket_counts)`.
  Grep the specs for `send(` before renaming a private method.
- The raw page measurements from before the work were overwritten by the after ones. The figures are in
  spec.md and design.md; the probe reproduces them at `1111de1d`.
