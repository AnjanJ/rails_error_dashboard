# Handoff

> Written 2026-12-26 on fix/query-loops-capture, after PR 16 (#407) went green on `b58bb067`.

## In flight
- rc.3's query-loop work (discussion #402) is three pull requests. All 20 tasks, T63 to T82, are done.
  - PR 14, the dashboard pages (T63 to T71): merged as `7449ee8f` (#405) on 2026-12-25.
  - PR 15, jobs, flushes, batch actions and rake tasks (T72 to T78): merged as `d167e1ea` (#406) on
    2026-12-25, with the maintainer's yes, after both its runs were green (29 pass, 1 skipped by its
    path filter).
  - PR 16, the capture path, host defaults, the guide and the user model (T79 to T82): #407, from
    fix/query-loops-capture, rebased onto main `d167e1ea` and pushed with the maintainer's yes. Both
    runs on `b58bb067` are green (29 pass, 1 skipped by its path filter). **Not merged, and not to be
    merged without another yes.**
- The shipkit reviewer and spec-check ran on none of the three: the sessions that did the work were
  started in the parent folder.
- Open tasks: T58, T62.
- #404, release-please's "release 1.0.1-rc.2": wrong version for rc.3, do not merge. rc.3 is cut with a
  `Release-As: 1.0.0-rc.3` commit.
- Scratch worktree `.claude/worktrees/n1-probe` (detached at T81's commit as it was before the rebase; its Gemfile adds bullet) and local
  `red_test` databases on PostgreSQL 19 and MySQL: kept for the cross-checks.

## Done since the last handoff
- In #406 (`10c5214a` before the squash): **four existing examples had been passing without reaching what they test**, since T75
  and T76 removed the per-entry lookups they stubbed (two in flush_swallowed_exceptions_spec.rb, one in
  rack_attack_tracker_spec.rb, one in flush_storm_counts_concurrency_spec.rb). They fail what the code
  calls now and assert the failure was met; five breaks prove it. The code they protect was intact.
  Found when T79 broke ten examples the same way. A scratch probe (the worktree's
  spec/support/unused_stub_probe.rb, `STUB_PROBE=<file>`) lists the stubs no call reached; run on main
  and on the branch over the whole suite, it shows no other existing example affected.
- T79 `3e40d270`: a capture reads no row it holds. A new error 4 SELECTs (5 with a user id), a
  recurrence 3, a context one read where it took three.
- T80 `59ad7345`: measured first, and REQ-102 stands. A host on `load_defaults` below 7.1 made RED read
  a row's parent on every save; `ErrorLogsRecord.belongs_to` validates as current defaults do.
- T81 `eab0ecce`: the guide, with a spec that checks it against the code and runs what it says.
- T82 `aec643d4` (added 2026-12-26, REQ-104): an error's `user` is the model the host names in
  `config.user_model`, or `::User`, or nil. **Bug fixed:** in a host with no `::User` class the Slack
  alert for any error with a user id raised NoMethodError and was never sent.
- Deliberate breaks, all caught: 8, 6 and 9. Each task on SQLite, PostgreSQL 19 and MySQL.
- Full suite at `aec643d4`: 8,086 examples, 0 failures, 29 pending (main's 29). Main's four runs on
  `d167e1ea` are green.
- **#407's first CI run was red, 14 of 30 jobs, and it was not this branch.** It started at 00:01 UTC,
  and two existing examples fail in the first hour of the UTC day: one puts an error "1 hour ago" and
  reads today's total (analytics_cache_manager_spec.rb, every unit row), one puts 20 errors "i minutes
  ago" and expects today's spike (query_integration_spec.rb, system tests). Each of the 14 jobs failed
  on exactly one of the two. Reproduced locally in the same hour, and fixed in `b58bb067` by running
  both groups at midday; the assertions are unchanged. The next CI run and a local full suite (8,086
  examples, 0 failures) both ran inside that hour and passed.
- `bin/benchmark`: sync capture 1.19 ms before T79 and 0.93 ms after, async 108 and 98 µs; the storm
  check, untouched, 3.39 and 3.11 µs in the same two runs.
- By hand at the tip, in the worktree: the whole suite under Prosopite, 499 notifications (978 before
  the work, 603 after PR 14, 540 after PR 15). Of the 499: 126 have no gem frame (the spec's own
  queries); 259 are specs that capture several errors in one example, all of them the statements the
  guide names; 114 are specs that repeat one operation to compare results. Bullet: nothing on 28 page
  requests or on thirteen runs of captures, jobs, flushes and batch actions, and the same probe on main
  reports the batch actions.

## Next step
Read PR 16's runs. With a yes: squash-merge it and read main's runs. Then the rc.3 steps in tasks.md's
"After the gate", each with its own yes.

## Open questions
- Six existing examples were changed, each because it stubbed a per-entry lookup its task removed, and
  each asserts the same outcome as before: flush_missing_translations_spec.rb's insert race (T75) and
  storm_batch_idempotency_spec.rb's transient failure (T76), changed with their tasks; and the four
  repaired in #406, which also assert now that the stubbed failure was met. Accepted 2026-12-26.
- T72's writes stay one a bucket, though its title says a batch at a time. Confirm, or ask for the batch.
- T80 ran here on Rails 8.1 only. Its "Done when" names the 7.2 and 8.0 rows, which CI runs.
- `Queries::UserEmails` (the pages that list users) reads `config.user_model` only: a host that left it
  unset sees "User #id" there though it has a `User`. T82 made an error's own `user` fall back to
  `::User`; should the lists do the same?
- `ErrorLog#user_impact_percentage` and `#estimate_total_users` are private and nothing calls them.
  Remove?
- With a cache store that stores nothing (Rails' default in development), every live-update broadcast
  runs the five column-visibility queries again. Live updates are off by default. Worth a task?
- Merge #371, #372, #397, #401, #403 after reading their changelogs: each its own yes.
- T58's "Done when" still names #380, closed unmerged. Drop #380?
- New dates for rc.3 and 1.0.0.
- A floor of `>= 43.8.3` on pagy in the gemspec? `~> 43.0` already allows the fixed release.

## Do not forget
- Never offer `claude-test ack` for a failing test (tasks/lessons.md, 2026-12-10).
- Lefthook runs the chaos tests (about 4 minutes) on every commit, docs included.
- Run a new example alone and under several seeds, not only in the suite: three order dependences turned
  up this way (a cold schema cache, Prosopite's own first report, a constant not yet loaded).
- A deliberate break that no example catches is a finding. Break runs go through claude-test; end with a
  passing run of the same command. A break that every example "catches" may be an example that fails
  anyway: print which examples failed, and run the unbroken command first.
- A stub the code no longer calls makes its example pass for nothing, and a green suite can't show it.
  Before calling a change to a lookup or a write done: grep the specs for stubs of the method, keep the
  call the specs hook where it can stay (`create!` takes a block), and run the unreached-stub probe on
  main and on the branch. Give an example that injects a failure a check that the failure happened.
- Pick fixture sizes where the old and the new code run a different number of statements, and run the
  new examples on the old code: two of T78's passed on both.
- The fingerprint reads "first1" and "first2" as one error. Two different errors in a spec need names
  that differ by more than a digit.
- A foreign key decides what states exist: an occurrence can't outlive its error, so an example for that
  state fails in its setup, and then "catches" every break.
- Run the Bullet probe before calling a page or a batch task done (the worktree's
  spec/n1_probe/bullet_jobs_probe_spec.rb covers jobs and captures).
- Existing specs reach into these classes: `ErrorsList.call` and the flush commands are called with bare
  keywords, `send(:current_application_id)`, `send(:calculate_daily_baseline)`, `send(:bucket_counts)`.
- The worktree's batch probe counts one-time schema loads as catalog queries: run sizes `3,3,9` in
  defined order and compare the second and third.
- Send a Write and the commit that stages its file in separate steps.
- A fixture "N minutes ago" with an assertion about today fails for the first N minutes of the UTC day.
  CI seldom runs then, so such an example can sit for months. Only the first two minutes of the day are
  still untested for the rest of the suite: the red run executed everything between 00:02 and 00:06.
- A scratch harness that shifted the clock for every example (a global around hook with travel_to) ran
  inside the examples' own around hooks and overrode their time travel, so its failures meant nothing.
  It also left red records, cleared by the full suite and by one honest rerun. To test a time of day,
  run at that time of day, or travel inside the example.
