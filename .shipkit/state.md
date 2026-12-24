# Handoff

> Written 2026-12-25 at commit `f3af5845` on fix/query-loops. Not pushed.

## In flight
- PR 14 of rc.3's query-loop work (discussion #402), on this branch from main `1111de1d`: T63, T64 and T65
  are done, one commit each. T66 to T71 are next. Not pushed: the shipkit reviewer and spec-check have not
  run (this session was started in the parent folder and has neither).
- Open tasks: T58, T62, T66 to T81.
- #404, release-please's "chore(main): release 1.0.1-rc.2", opened when #399 merged. The version is wrong
  for rc.3: do not merge it. rc.3 is cut with a `Release-As: 1.0.0-rc.3` commit, as rc.1 and rc.2 were.
- Scratch worktree `.claude/worktrees/n1-probe` (detached at `5b596790`): Gemfile there adds prosopite and
  bullet, with the probe files. Kept for the cross-check each pull request needs; remove with
  `git worktree remove --force .claude/worktrees/n1-probe` when PR 16 is merged.
- Local test databases `red_test` on PostgreSQL 19 and on MySQL (`DATABASE_URL` in DEVELOPMENT.md).

## Done this session
- The maintainer's "yes to all" (2026-12-24): all three pull requests before rc.3; Prosopite as a
  development and test gem; the capture lookups stay; the three behaviours T65, T74 and T77 name.
- #399 merged as `1111de1d`; main's four runs green; smoke-test-demo.yml dispatched once, 16 of 16
  (run 51637643815). T60 and T61 are closed.
- Replies posted on discussions #368 and #402, as drafted in tasks/scratch/query-loops/replies.md.
- #371 green since `gh pr update-branch 371` (Dependabot ignored `rebase` and `recreate` on it).
- The local Gemfile.lock held rdoc 8.1.0, pagy 43.6.2, action_text-trix 2.1.19 and crass 1.0.8, all with
  advisories published since 2026-12-10, and the pre-commit audit stopped the first commit. Updated in the
  lock (untracked); CI resolves fresh and already ran pagy 43.8.15. RED uses `pagy(:offset)` only; the pagy
  advisory is about keynav.
- T63 `f0cc9762`: the page spec, the seed, the measurement helper, `prosopite` in the Gemfile.
- T64 `3ea336bf`: `EventVolume#by_group_attributes` and `#by_day_and_attribute`.
- T65 `f3af5845`: Platform Comparison, 61 and 139 statements before, flat after.

## Next step
T66: Correlation and Overview. Test first: add both pages to the page spec, see them fail, then
`errors_by_version`, `errors_by_git_sha`, `platform_specific_errors`, `multi_error_users`. Compare with
`tasks/scratch/query-loops/golden-before.json` (run golden_spec.rb with `GOLDEN=after`).

## Open questions
- Merge #371, #372, #397, #401, #403 after reading their changelogs: each its own yes.
- T58's "Done when" still names #380, closed unmerged. Drop #380?
- New dates for rc.3 and 1.0.0: "After the gate" in tasks.md still says 2026-12-17 and 2026-12-31.
- `find_user_email` only finds a user when `config.user_model` is set by hand. Meant?
- A floor of `>= 43.8.3` on pagy in the gemspec? `~> 43.0` already allows the fixed release.

## Do not forget
- Never offer `claude-test ack` for a failing test (tasks/lessons.md, 2026-12-10).
- `git grep -E` has no `\b`: use `-w` or `-F`.
- Lefthook runs the chaos tests (about 4 minutes) on every commit, docs included.
- Prosopite records SELECTs only, and skips query-cache hits and catalog queries. A flat statement count at
  two data sizes is what catches the rest.
- `claude-test VAR=value <command>`, not `VAR=value claude-test <command>`: a hook refuses the second.
  Deliberate-break runs go through claude-test too; end with a passing run of the same command.
- A break that no example catches is a finding: T65's showed an untested window and an unneeded memo.
