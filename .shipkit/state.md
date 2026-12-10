# Handoff

> Written 2026-12-11 at commit `aea7e328` on main.

## In flight
- dotfiles `gate-fix-route` (worktree ~/code/dotfiles-gate-fix-route, head `83a5c14`, 11 commits, not pushed): `claude-test fixes` per docs/specs/claude-test-fixes.md (REQ-1 to REQ-13), in bin/claude-test, tests/claude-test-test.sh, docs/STRUCTURE.md, docs/MAINTENANCE.md. All 55 suites pass; an independent review's findings are fixed in the last 5 commits. It can't fast-forward: ~/code/dotfiles main now has 3 unpushed commits (`2260439`, 2026-12-10 23:51) touching bin/claude-test, tests/claude-test-test.sh and docs/STRUCTURE.md, and another session was running the full suite in /private/tmp/dotfiles-wt-last30days.
- RED spec, uncommitted on main: REQ-93 and T60 (the smoke test's "Bootstrap CSS referenced" passes on any "bootstrap" text) in .shipkit/specs/hardening-1-0-rc2/spec.md and tasks.md. T58 stays open until the next release's publish log.

## Done this session
- Demo #94 merged (`56bec55`); main went red on 14 new addressable advisories; #95 (addressable 2.10.0) merged by the maintainer (`923858e`), CI green. Live: health ok, five pages 200, Ruby 3.4.13 on error #486.
- Demo rc.2 dispatch 48613204099 green (system tests 5/5 on Chrome 158), pushed `25bb605`; landing pill and health say 1.0.0-rc.2.
- RED smoke-test-demo 48614392483 green (15/15); RED #395 merged (`aea7e328`), all four runs on it green.
- RED's git-ignored Gemfile.lock now has addressable 2.10.0; full suite 7,849 examples, 0 failures.

## Next step
Once dotfiles main's 3 commits are pushed, rebase `gate-fix-route` onto them, rerun all suites, and ask the maintainer again before the fast-forward and push.

## Blocked on
The other dotfiles session's unpushed commits on main, and the maintainer's yes for the rebase (the yes given was for a fast-forward onto `b61ec4d`).

## Open questions
- Approved, waiting on main to settle: a new branch for older gate bypasses on dotfiles main (`gh api -XPUT` or `-X=PUT …/merge`, `-fref=`, `gh api graphql` mergePullRequest, `gh pr merge -Racme/x`, `GH_REPO=`).
- `.config/claude/CLAUDE.md`'s rule names only `claude-test ack`; the line for `fixes` is the maintainer's to write.

## Do not forget
- Never offer `claude-test ack` for a failing test (tasks/lessons.md, 2026-12-10).
- The guard refuses Bash command text that names `claude-test/` paths, heredocs included: write such test lines with Edit.
- zsh doesn't split `$A`: `-u user:pass` kept in a variable became one argument (401s). Write flags out. A deliberate break must keep the file's syntax valid.
- The local bundler-audit database can lag: `bin/bundler-audit update` before trusting "No vulnerabilities". Older traps: `git show 8534a2e8:.shipkit/state.md`.
