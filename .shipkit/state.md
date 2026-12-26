# Handoff

> Written 2026-12-26 on fix/user-emails-fallback, from main `d8cf0e06`.

## In flight
- rc.3's query-loop work (discussion #402) is merged: three pull requests, T63 to T82.
  - #405 (`7449ee8f`): the dashboard pages, T63 to T71.
  - #406 (`d167e1ea`): jobs, flushes, batch actions and rake tasks, T72 to T78.
  - #407 (`d8cf0e06`): the capture path, host defaults, the guide and the user model, T79 to T82. Merged
    2026-12-26 with the maintainer's yes, after both runs on its head were green (29 pass, 1 skipped by
    its path filter).
- This branch is a small follow-up, agreed the same day: T83 (the pages that list users read e-mails
  from `::User` when `config.user_model` is unset, and two unused methods go) and T62 (one citation
  line). To be pushed as its own pull request; **not to be merged without a yes.**
- The shipkit reviewer and spec-check ran on none of these: the sessions that did the work were started
  in the parent folder.
- Open task: T58, which closes when the next release's publish job passes.
- #404, release-please's "release 1.0.1-rc.2": wrong version for rc.3, do not merge. rc.3 is cut with a
  `Release-As: 1.0.0-rc.3` commit.
- Scratch worktree `.claude/worktrees/n1-probe` (detached at an old commit of #407's branch; its Gemfile
  adds bullet) and local `red_test` databases on PostgreSQL 19 and MySQL: kept for the cross-checks.

## Done since the last handoff
- #407 merged. Its first CI run was red, 14 of 30 jobs, and not because of its branch: it started at
  00:01 UTC, and two existing examples failed in the first hour of the UTC day (an error "1 hour ago"
  read as today's in analytics_cache_manager_spec.rb; 20 errors "i minutes ago" in
  query_integration_spec.rb). Both groups now run at midday; the assertions are unchanged. Two CI runs
  and a local full suite passed inside that hour afterwards.
- T82, in #407 (REQ-104): an error's `user` is the model named in `config.user_model`, or `::User`, or
  nil. **Bug fixed:** in a host with no `::User` class, the Slack alert for any error with a user id
  raised NoMethodError and was never sent.
- T83, here: `Queries::UserEmails` falls back to `::User` like the association, and has a spec of its
  own for the first time. `ErrorLog#user_impact_percentage` and `#estimate_total_users` are removed.
- T62, here: the chaos phase's header cites `hardening-1-0-rc2/REQ-50`;
  `bin/pre-release-test full_host_conditions` passes.
- Whole-suite Prosopite scan after T81: 499 notifications (978 before the work). What is left is the
  capture lookups the guide names (259), the specs' own queries (126) and specs that repeat an operation
  to compare results (114). Bullet reports nothing on pages, jobs, flushes, batch actions or captures.

## Next step
Push this branch and open its pull request; merge needs a yes. Then rc.3, each step with its own yes
(tasks.md, "After the gate"): `bin/pre-release-test all` and the upgrade matrix on main's head, a commit
whose body has `Release-As: 1.0.0-rc.3`, the release pull request, the demo's update workflow.

## Open questions
- T72's writes stay one a bucket, though its title says a batch at a time. Confirm, or ask for the batch.
- With a cache store that stores nothing (Rails' default in development), every live-update broadcast
  runs the five column-visibility queries again. Live updates are off by default. Worth a task?
- Merge #371, #372, #397, #401, #403 after reading their changelogs: each its own yes.
- T58's "Done when" still names #380, closed unmerged. Drop #380?
- New dates for rc.3 and 1.0.0: tasks.md still says 2026-12-17 and 2026-12-31.
- A floor of `>= 43.8.3` on pagy in the gemspec? `~> 43.0` already allows the fixed release.
- A reply on discussion #402 once rc.3 is out, saying what changed. Draft it then; posting needs a yes.

## Do not forget
- Never offer `claude-test ack` for a failing test (tasks/lessons.md, 2026-12-10).
- Lefthook runs the chaos tests (about 4 minutes) on every commit, docs included.
- Run a new example alone and under several seeds, not only in the suite: order dependences turned up
  this way four times (a cold schema cache, Prosopite's own first report, a constant not yet loaded, a
  subclass another example left in `descendants`).
- A deliberate break that no example catches is a finding. Break runs go through claude-test; end with a
  passing run of the same command. A break that every example "catches" may be an example that fails
  anyway: print which examples failed, and run the unbroken command first. A break that changes nothing a
  caller can see is equivalent, not missed: say so beside the list.
- A stub the code no longer calls makes its example pass for nothing, and a green suite can't show it.
  Before calling a change to a lookup or a write done: grep the specs for stubs of the method, keep the
  call the specs hook where it can stay (`create!` takes a block), and run the unreached-stub probe (the
  worktree's spec/support/unused_stub_probe.rb, `STUB_PROBE=<file>`) on main and on the branch. Give an
  example that injects a failure a check that the failure happened.
- Pick fixture sizes where the old and the new code run a different number of statements, and run the
  new examples on the old code.
- The fingerprint reads "first1" and "first2" as one error. Two different errors in a spec need names
  that differ by more than a digit.
- A foreign key decides what states exist: an occurrence can't outlive its error.
- Run the Bullet probe before calling a page or a batch task done (the worktree's
  spec/n1_probe/bullet_jobs_probe_spec.rb covers jobs and captures).
- A fixture "N minutes ago" with an assertion about today fails for the first N minutes of the UTC day.
  CI seldom runs then, so such an example can sit for months. Only the first two minutes of the day are
  still untested for the rest of the suite: the red run executed everything between 00:02 and 00:06.
- Don't shift the clock for the whole suite from a global hook: it ran inside the examples' own around
  hooks and overrode their time travel. To test a time of day, run at that time or travel inside the
  example. Every probe run is recorded, so a broken probe leaves red records to clear honestly.
- Read every failed job's failed examples before saying they are all the same failure.
- Send a Write and the commit that stages its file in separate steps.
