# Handoff

> Written 2026-12-27 on fix/chaos-server-wait, from main `9e1e54e2`.

## In flight
- **rc.3 is being cut.** main is `9e1e54e2`, the `Release-As: 1.0.0-rc.3` commit (#409). The release
  pull request, #404, reads "release rails_error_dashboard 1.0.0-rc.3": the manifest, `version.rb` and a
  changelog of #399, #405, #406, #407, #408 and #409. **Merging #404 publishes the gem. It is never
  merged without its own yes.**
- This branch is one fix found by the release verification: T84, the chaos tests wait for their server
  (REQ-105). To be pushed as its own pull request; not to be merged without a yes. When it merges,
  release-please rebuilds #404 and the verification below is run again on the new release head.
- Everything else is merged: the query-loop work (#405, #406, #407; T63 to T82) and its follow-up (#408;
  T83 and T62).
- The shipkit reviewer and spec-check ran on none of these: the sessions that did the work were started
  in the parent folder.
- Open task: T58, which closes when the next release's publish job passes.
- Scratch worktree `.claude/worktrees/n1-probe` (detached at an old commit of #407's branch; its Gemfile
  adds bullet) and local `red_test` databases on PostgreSQL 19 and MySQL: kept for the cross-checks.

## Done since the last handoff
- #408 merged (`1a2d2f40`) and #409 merged (`9e1e54e2`), each with the maintainer's yes, each after both
  runs on its head were green. Main's four runs are green on both commits.
- The upgrade matrix, dispatched once on `1a2d2f40` with a yes (run 51983880915): 55 jobs green. Of its
  54 upgrade rows, 41 upgraded and verified; 13 passed as "doesn't install", the same 13 old releases as
  in the run before rc.2.
- Release verification on #404's head `8f610e1e` (.claude/skills/release, step 3): full suite 8,096
  examples, 0 failures, 29 pending; RuboCop on an archive of the head, 870 files, clean.
  **`bin/pre-release-test all` failed one app of seven**: the machine was under other work (load average
  over 100), and the harness gave a production server a fixed 8 seconds to boot. Fixed here (T84); with
  the fix, 7 apps, 1,742 assertions, 0 failed.
- T83 and T62, in #408: the pages that list users read e-mails from `::User` when `config.user_model`
  is unset; two unused methods removed; the chaos phase cites `hardening-1-0-rc2/REQ-50`.

## Next step
Push this branch and open its pull request; merge needs a yes. Then, on #404's rebuilt head, the release
procedure in .claude/skills/release from step 3: the local verification again, approve the two workflow
runs GitHub holds on a bot's pull request (step 4), read every row, draft the notes locally (step 6), and
stop at the gate. After a yes to publish: the notes on the release branch and in the pull request body
without release-please's `closes` line (it wrote "closes #402 #374" after #409's entry; GitHub lists no
issue that #404 would close, but the wording is wrong and goes), the merge by `gh api` pinned to the
head, the `rubygems` deployment's approval, the four artifacts, the demo update, a reply on #402.

## Open questions
- T72's writes stay one a bucket, though its title says a batch at a time. Confirm, or ask for the batch.
- With a cache store that stores nothing (Rails' default in development), every live-update broadcast
  runs the five column-visibility queries again. Live updates are off by default. Worth a task?
- Merge #371, #372, #397, #401, #403 after reading their changelogs: each its own yes.
- T58's "Done when" still names #380, closed unmerged. Drop #380?
- New dates for rc.3 and 1.0.0: tasks.md still says 2026-12-17 and 2026-12-31.
- A floor of `>= 43.8.3` on pagy in the gemspec? `~> 43.0` already allows the fixed release.
- A reply on discussion #402 once rc.3 is out, saying what changed. Draft it then; posting needs a yes.
- The release notes for rc.3 are drafted in tasks/scratch/query-loops/release-notes-rc3.md (not in git).
- Other fixed waits in the chaos phases were not looked for. Worth a task?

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
- Look at the machine's load (`uptime`) before a long or timing-sensitive run: the maintainer's other
  work (an Android emulator, node) took the load average over 100 once, the full suite took 20 minutes
  instead of 5, and a fixed wait in the chaos harness failed.
- A release pull request's CI runs are held at `action_required`: `gh pr checks` shows nothing. Read
  them by head SHA.
