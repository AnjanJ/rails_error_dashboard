# Handoff

> Written 2026-12-26 at commit `10c5214a` on fix/query-loops-jobs. Not pushed.

## In flight
- PR 15 of rc.3's query-loop work (discussion #402): jobs, flushes, batch actions and rake tasks, on this
  branch from main `7449ee8f`. **All seven tasks are done (T72 to T78), one commit each**, plus `fea3f741`
  (the growth helper records only the block it measures). **Not pushed, no pull request:** pushing waits
  for the maintainer's yes, because the shipkit reviewer and spec-check can't run in a session started in
  the parent folder.
- PR 14 (T63 to T71, the dashboard pages) merged as `7449ee8f` (#405) on 2026-12-25; main's four runs on
  it are green. The reviewer and spec-check never ran on it either.
- PR 16 (T79 to T81: capture path, host defaults, guide) is not started.
- Open tasks: T58, T62, T79, T80, T81.
- #404, release-please's "release 1.0.1-rc.2": wrong version for rc.3, do not merge. rc.3 is cut with a
  `Release-As: 1.0.0-rc.3` commit.
- Scratch worktree `.claude/worktrees/n1-probe` (detached at `13b7905b`; its Gemfile adds bullet) and local
  `red_test` databases on PostgreSQL 19 and MySQL: kept for the cross-checks.

## Done since the last handoff
- T76 `ae6ace8b`: a storm flush reads the groups of its batch in three queries, not three an entry (four
  for a new fingerprint). The UPDATE that adds repeats what the read saw of the row, and an entry whose
  group changed meanwhile is looked up on its own.
- T77 `7fec72fb`: batch resolve, mute and unmute load their rows' applications once for the broadcasts;
  the crash import resolves its application once.
- T78 `13b7905b`: digest_session_ids, BackfillEnvironments, backfill_application and app_stats.
  **Bug fixed:** backfill_application raised FloatDomainError after a backfill of under 5 ms.
- Deliberate breaks, all caught: 18, 9 and 15. Each task on SQLite, PostgreSQL 19 and MySQL.
- `10c5214a`: **four existing examples had been passing without reaching what they test**, since T75
  and T76 removed the per-entry lookups they stubbed (two in flush_swallowed_exceptions_spec.rb, one in
  rack_attack_tracker_spec.rb, one in flush_storm_counts_concurrency_spec.rb). They fail what the code
  calls now and assert the failure was met; five breaks prove it. The code they protect was intact.
  Found when T79 broke ten examples the same way. A scratch probe (the worktree's
  spec/support/unused_stub_probe.rb, `STUB_PROBE=<file>`) lists the stubs no call reached; run on main
  and on the branch over the whole suite, it shows no other existing example affected.
- Full suite at `13b7905b`: 8,048 examples, 0 failures, 29 pending (main's 29).
- `bin/benchmark` at `ae6ace8b`: storm check 3.39 µs calm, 4.83 shedding, 4.67 open (budget 15).
- By hand at `13b7905b`, in the worktree: the batch probe written for the audit (not the growth helper)
  runs the same SELECT and catalog counts at 3 and at 9 entries for all ten operations, once the schema
  cache is warm; 28 page requests, 0 Prosopite and 0 Bullet; the whole suite under Prosopite: 540
  notifications (978 before the work, 603 after PR 14). Of the 540: 126 have no gem frame (the spec's own
  queries); about 300 are specs that capture several errors in one example (the three locked group
  lookups 187, the cached-id application check 68, the new group's application read 30 and the
  occurrence-context reads 12, the last two being T79's); 115 are specs that repeat one operation to
  compare results, each cluster read.

## Next step
Ask for a yes to push fix/query-loops-jobs and open PR 15. Then T79 (REQ-99): a capture validates against
the rows it holds. `find_or_increment_error.rb:422` loads the application to validate a new group, and
`record_occurrence_context.rb:39` and `:55` read the occurrence again; keys with a leading underscore
carry values between the capture's commands, so the application can travel as one.

## Open questions
- Six existing examples were changed, each because it stubbed a per-entry lookup its task removed, and
  each asserts the same outcome as before: flush_missing_translations_spec.rb's insert race (T75) and
  storm_batch_idempotency_spec.rb's transient failure (T76), changed with their tasks; and the four in
  `10c5214a`, which also assert now that the stubbed failure was met. Confirm.
- T72's writes stay one a bucket, though its title says a batch at a time. Confirm, or ask for the batch.
- Merge #371, #372, #397, #401, #403 after reading their changelogs: each its own yes.
- T58's "Done when" still names #380, closed unmerged. Drop #380?
- New dates for rc.3 and 1.0.0.
- `find_user_email` only finds a user when `config.user_model` is set by hand. Meant?
- A floor of `>= 43.8.3` on pagy in the gemspec? `~> 43.0` already allows the fixed release.
- With a cache store that stores nothing (Rails' default in development), every live-update broadcast
  runs the five column-visibility queries again. Live updates are off by default. Worth a task?

## Do not forget
- Never offer `claude-test ack` for a failing test (tasks/lessons.md, 2026-12-10).
- Lefthook runs the chaos tests (about 4 minutes) on every commit, docs included.
- Run a new example alone and under several seeds, not only in the suite: three order dependences turned
  up this way (a cold schema cache, Prosopite's own first report, a constant not yet loaded).
- A deliberate break that no example catches is a finding. Break runs go through claude-test; end with a
  passing run of the same command.
- Two fixtures in T78 passed on the old code because a row at a time and a group at a time came to the
  same number of statements. Pick sizes where they differ, and run the new examples on the old code.
- Run the Bullet probe before calling a page task done.
- Existing specs reach into these classes: `ErrorsList.call` and the flush commands are called with bare
  keywords, `send(:current_application_id)`, `send(:calculate_daily_baseline)`, `send(:bucket_counts)`.
  Grep the specs for `send(` and for stubs of a method before renaming it or calling it less often.
- The worktree's batch probe counts one-time schema loads as catalog queries: run sizes `3,3,9` in
  defined order and compare the second and third.
- Send a Write and the commit that stages its file in separate steps: a refused Write next to a commit
  left a commit whose message described a file it didn't hold (amended before any push).
- A stub the code no longer calls makes its example pass for nothing, and a green suite can't show it.
  Before calling a change to a lookup or a write done: grep the specs for stubs of the method, keep the
  call the specs hook where it can stay (`create!` takes a block), and run the unreached-stub probe on
  main and on the branch. Give an example that injects a failure a check that the failure happened.
