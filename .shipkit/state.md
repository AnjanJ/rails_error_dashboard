# Handoff

> Written 2026-12-11 at commit `50ff7d00` on fix/smoke-test-asset-checks.

## In flight
- This branch's PR (T60, T61, REQ-93, REQ-94, new T62): pushed, not merged. Files: bin/smoke-test, spec/ci/smoke_test_spec.rb, .shipkit/specs/hardening-1-0-rc2/{spec,tasks}.md. T60 and T61 close after the merge and a dispatched smoke-test-demo.yml run passes.
- #371 (shoulda-matchers 6 to 8): `@dependabot rebase` asked 06:40 UTC, not acted on by 07:03. Its only run (2026-11-22) is red on mysql / Ruby 3.4 / Rails 8.1. #372 (rspec-rails 8.1) rebased to 17285c73: 30 checks green.
- Open tasks: T58 (a release's publish job passes with an attestation), T60, T61, T62 (REQ-50's chaos phase cites `hardening-1-0-rc2, REQ-50`; make it `hardening-1-0-rc2/REQ-50`).

## Done this session
- T60 (a74f4aaa): the asset checks match the jsDelivr tags for the Bootstrap JS bundle, Bootstrap Icons and Chart.js, by package and file, any version.
- T61 (72e5cb33): no `set -e`, so a failing check doesn't stop the later ones; the summary's pages folder is kept on failure.
- Full suite 7,854 examples, 0 failures, 29 pending; chaos tests 1,742 assertions on each commit; shipkit reviewer: REQ-93 and REQ-94 MET (its FAIL is REQ-91/92, which wait on a release).
- #371/#372's mysql failures traced: `failure_log_privacy_spec`'s table rename committed rows mid-example (REQ-90); #383 fixed it on main after their base fa1b4696.

## Next step
Read this PR's CI and #371's state, then ask the maintainer the remaining items (dev-dependency majors, T58's amendment, rc.3 by 2026-12-17, 1.0.0 prep).

## Open questions
- Merge this PR, then dispatch smoke-test-demo.yml: each needs its own yes.
- T58's "Done when" still names #380, closed unmerged; main already pins release-gem v1.5.0. Drop #380?
- Merge #371, #372, #397 (cuprite 1.0), #398 (webmock 4.3) after reading their changelogs: each its own yes.

## Do not forget
- Never offer `claude-test ack` for a failing test (tasks/lessons.md, 2026-12-10).
- `git grep -E` has no `\b`: it hid REQ-50's citation. Use `-w` or `-F`.
- Lefthook runs the chaos tests (about 4 minutes) on every commit, docs included.
