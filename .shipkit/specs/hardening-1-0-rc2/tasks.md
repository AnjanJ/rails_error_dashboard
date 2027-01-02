# Tasks: 1.0 hardening (1.0.0-rc.2)

> **Order changed 2026-11-24, by the maintainer, after PR 5 merged (#379).** The six pull requests left go in
> this order: PR 10 (T30-T31, host conditions), PR 11 (T33-T34), PR 6 (T17-T19), PR 7 (T20-T21), PR 9
> (T28-T29), then PR 8 (T22-T27). Host safety comes first: T30 fixes captures lost on a host rollback and a
> starved pool blocking a request, and it is the largest and riskiest task left, so it gets the most slack
> before rc.2 (2026-12-11). T30's "After: T20" is only a file overlap (`configuration.rb`,
> `docs/guides/CONFIGURATION.md`, `docs/PUBLIC_API.md`), not a dependency, so PR 7 takes the conflicts. The
> numbers below are the original ones.

> **Extended 2026-11-29, with the maintainer's yes, under the No Known Gaps rule:** after PR 9 (#386), PR 12
> (T38, group identity on MySQL, design first), then PR 8 (T22-T27 with T39-T40), then PR 13 (T41-T45, known
> gaps), then the rc.2 cut. T46 (REQ-79) and T47 (REQ-49 amended) joined PR 12 on 2026-11-29, with the
> maintainer's yes, when its design was decided.

Thirteen pull requests, in this order:
1. T1-T2: the spikes, research only, with S1 done by 2026-12-04.
2. T3-T6 and T35: grouping v2.
3. T7-T8: the grouping window.
4. T9-T13 and T32: defaults and release hygiene, with S2's fix for failure lines that print raw params.
5. T14-T16: notifications.
6. T17-T19: data lifecycle.
7. T20-T21: the audit actor.
8. T22-T27: dashboard and queries. T39-T40 joined them on 2026-11-29, under the No Known Gaps rule, and T50
   joined them the same day, with the maintainer's yes. T52 joined them on 2026-11-30, with the maintainer's
   yes, and T50 grew to the capture path; T53 joined them the same day, with the maintainer's yes.
9. T28-T29: migrations. T37 joined them on 2026-11-29, under the maintainer's No Known Gaps rule.
10. T30-T31: host conditions. They wait for S1's amendment, which may change T30's file list.
11. T33-T34: capture failures, from S2's amendment (2026-11-20). T36 joined them on 2026-11-27, with the
    maintainer's yes.
12. T38 and T46-T49: group identity on MySQL, and what an existing duplicate does to the dashboard, a
    capture and the environment backfill. Added 2026-11-29 under the No Known Gaps rule; it goes before PR 8.
13. T41-T45: known gaps. Added 2026-11-29 under the No Known Gaps rule; it goes after PR 8, before the rc.2 cut.
    T51 joined them the same day, with the maintainer's yes, and T54 on 2026-11-30. T55 joined them on 2026-12-07,
    under the No Known Gaps rule, when T51's full suite on MariaDB found it.

Each pull request merges before the next branch starts from main. Rules for every task:
- Code tasks write their test first, see it fail for the right reason, and cite
  `hardening-1-0-rc2/REQ-N`.
- Capture-path tasks (T3-T5, T7, T11, T13, T30, T32, T33, T36, T50, T53) also run `bin/benchmark`, and their pull
  request records the capture and storm-check medians against rc.1's.

`rspec` below stands for `env -u RAILS_VERSION mise exec ruby@3.4.5 -- bundle exec rspec`.

## Spikes
- [x] **T1** Spike S1: how a capture survives a host rollback, prevented writes and a starved pool → REQ-17, REQ-18, REQ-19, REQ-20, REQ-21, REQ-22
  - Files: .shipkit/research/host-conditions-spike.md, .shipkit/specs/hardening-1-0-rc2/spec.md, .shipkit/specs/hardening-1-0-rc2/design.md
  - Test: none, it is a spike. Its probes run from a scratch directory outside the repository, against
    copies of the databases, and are deleted afterwards. The research file records each probe's code.
  - After: none
  - Done when:
    - the research file has a table for each option in design.md's host-conditions decision, by SQLite,
      PostgreSQL 16 and MySQL 8, by Rails 7.2, 8.0 and 8.1, by sync and async with Solid Queue;
    - each table gives the extra connections, the capture-time change and the switch;
    - spec.md and design.md are amended: the chosen option as a decision record, the final names in
      place of the provisional ones, T30's file list, and the Goldfish GAPS lines removed;
    - the maintainer has read it.
- [x] **T2** Spike S2: what making a failed capture visible would cost the host → REQ-19
  - Files: .shipkit/research/silent-failures-spike.md, .shipkit/specs/hardening-1-0-rc2/spec.md, .shipkit/specs/hardening-1-0-rc2/design.md
  - Test: none, it is a spike. It measures:
    - every `Logger.error` call site, and what each prints (personal data included);
    - how many failure lines a storm against a broken schema produces in 60 seconds;
    - one `Rails.logger.error` call's cost on the capture path, to a file and to STDOUT.
  - After: T1
  - Done when:
    - the research file compares the four options in design.md (spike S2);
    - the maintainer has picked one;
    - spec.md gains its requirement and tasks.md its tasks, before any change to `log_level`.

## Grouping v2
- [x] **T3** `ErrorHashGenerator.identities` and the v2 recipe → REQ-1, REQ-2, REQ-3, REQ-4, REQ-7
  - Files: lib/rails_error_dashboard/services/error_hash_generator.rb, spec/services/error_hash_generator_v2_spec.rb
  - Test: spec/services/error_hash_generator_v2_spec.rb:
    - one file loaded under two release directories, with `Rails.root` set to each, gives one v2
      fingerprint, and a symlinked root gives the same;
    - `<internal:kernel>` and `rubylibdir` frames are skipped;
    - a C method's frame reported at its caller's line is skipped: two methods in one file, each failing in
      `Hash#fetch` with the same key, give two fingerprints, and so do two calling `Integer()` (REQ-2,
      amended 2026-11-20);
    - one method at two lines gives one fingerprint, and two methods give two;
    - `NoMethodError` for `nme` and `emial` gives two;
    - a string-only backtrace follows the same rules;
    - `custom_fingerprint` returns the rc.1 value;
    - v1 from `identities` equals rc.1's `ErrorHashGenerator.call` for the same exception.
  - After: none
  - Done when: `rspec spec/services` → 0 failures; with the old frame rule restored, the release-directory and `nme`/`emial` examples fail
- [x] **T4** Sync and async capture carry both identities; the lookups match v2 then v1 and move the row to v2 → REQ-5, REQ-6
  - Files: lib/rails_error_dashboard/commands/log_error.rb, lib/rails_error_dashboard/commands/find_or_increment_error.rb, spec/commands/log_error_identity_v2_spec.rb, spec/commands/find_or_increment_error_v1_fallback_spec.rb
  - Test:
    - an open, a resolved and a wont_fix group seeded with only a v1 hash each take a sync and an async
      capture: count +1, no new row, and `error_hash` is now v2;
    - an async job built as rc.1 builds it (`_identity`, no `_identity_version`) counts on the v1 group
      and leaves its hash as v1;
    - a `RecordNotUnique` on the move keeps v1 and still counts.
  - After: T3
  - Done when: `rspec spec/commands` → 0 failures; `bin/benchmark` capture median within 0.2 ms of rc.1's on the same machine
- [x] **T5** The storm gate, count buffer and flush carry v1 beside v2 → REQ-5, REQ-6
  - Files: lib/rails_error_dashboard/services/storm_protection/gate.rb, lib/rails_error_dashboard/services/storm_protection/count_buffer.rb, lib/rails_error_dashboard/commands/flush_storm_counts.rb, lib/rails_error_dashboard/services/error_hash_generator.rb, spec/commands/flush_storm_counts_v1_fallback_spec.rb, spec/services/storm_protection/gate_hot_path_spec.rb
  - Test: spec/commands/flush_storm_counts_v1_fallback_spec.rb:
    - a flush of a new-style entry counts on a v1-only open group and moves it to v2;
    - a flush of an rc.1-shaped buffer entry (no `opaque_identity_v1`) counts under v1;
    - the gate computes v1 once per new entry, not per hit.
    - Reopened 2026-11-21 by the gate amendment in design.md: the gate computes v2 once per new entry too;
      two methods raising the same error in one file get two entries, each flushed onto its own v2 group;
      one method raising at two lines gets two entries, flushed onto one v2 group with the exact total.
  - After: T3
  - Done when: `rspec spec/commands spec/services` → 0 failures; `bin/benchmark` storm-check median < 15 µs
    locally, and on PR CI's benchmark job
- [x] **T35** A new v2 group links to its v1 group's issue → REQ-62
  - Files: app/models/rails_error_dashboard/error_log.rb, lib/rails_error_dashboard/commands/find_or_increment_error.rb, lib/rails_error_dashboard/subscribers/issue_tracker_subscriber.rb, spec/subscribers/issue_tracker_v1_link_spec.rb
  - Test: spec/subscribers/issue_tracker_v1_link_spec.rb, with issue tracking on and auto-create allowed:
    - a v1-only group with a linked issue, last seen two days ago, then a sync capture of the same error:
      the new v2 group carries that issue and no `CreateIssueJob` is enqueued;
    - the same through the async path;
    - with no v1 group, a `CreateIssueJob` is enqueued as before;
    - `error_hash_v1` is never written to the database.
  - After: T4
  - Done when: `rspec spec/subscribers spec/commands` → 0 failures
- [x] **T6** Document the recipe as stable for 1.x, and record decision 0010 → REQ-8
  - Files: docs/PUBLIC_API.md, .shipkit/decisions/0010-grouping-recipe-stable-for-1x.md
  - Test: none, prose.
  - After: T4, T5
  - Done when: PUBLIC_API.md names the recipe's parts, says it is stable for all of 1.x, and says the v1 fallback goes only in 2.0; 0010 has all five parts and a reversal condition

## Grouping window
- [x] **T7** Match open groups by last occurrence at all three lookups → REQ-9, REQ-10, REQ-11
  - Files: lib/rails_error_dashboard/commands/find_or_increment_error.rb, lib/rails_error_dashboard/commands/flush_storm_counts.rb, spec/commands/grouping_window_spec.rb
  - Test: spec/commands/grouping_window_spec.rb runs each case through the lookup, the duplicate-create
    retry and the storm flush. Times use `travel_to` relative to now, never a hard-coded date.
    - first seen 30 h ago and last seen 1 h ago: counted on it;
    - last seen 25 h ago: a new group;
    - a legacy row with NULL `last_seen_at` falls back to `occurred_at`.
  - After: T4, T5, T35
  - Done when: `rspec spec/commands` → 0 failures; the existing 24 h specs pass, or were changed only where they asserted the old rollover
- [x] **T8** Say when a new group starts → REQ-12
  - Files: docs/PLUGIN_SYSTEM.md, docs/GLOSSARY.md
  - Test: none, prose.
  - After: T7
  - Done when: `docs/PLUGIN_SYSTEM.md:54` and the glossary's group entry describe the last-occurrence rule

## Defaults and release hygiene
- [x] **T9** Name each default correctly, and give sync's measured cost → REQ-13
  - Files: README.md, docs/QUICKSTART.md, docs/PRODUCTION.md, docs/FEATURES.md, docs/guides/CONFIGURATION.md, docs/guides/SOLID_QUEUE_SETUP.md, _getting_started/production.md, _getting_started/quickstart.md, _getting_started/features.md
  - Test: none, prose.
  - After: none
  - Done when: `git grep -n -i "async" -- README.md docs _getting_started` shows no line calling async the library's default; README gives sync's figures from `.shipkit/research/deploy-shape-benchmark.md:224,242`
- [x] **T10** The gemspec requires MFA → REQ-14
  - Files: rails_error_dashboard.gemspec, spec/gemspec_mfa_spec.rb
  - Test: spec/gemspec_mfa_spec.rb loads the gemspec and asserts `metadata["rubygems_mfa_required"] == "true"`
  - After: none
  - Done when: `rspec spec/gemspec_mfa_spec.rb` → 0 failures
- [x] **T11** A `user_id` out of the column's range is stored as nil → REQ-15
  - Files: app/models/rails_error_dashboard/error_log.rb, lib/rails_error_dashboard/commands/log_error.rb, spec/models/storable_user_id_spec.rb
  - Test: spec/models/storable_user_id_spec.rb covers both the error log and the occurrence:
    - `2**40` on a 4-byte column gives nil;
    - `2**31 - 1` is kept;
    - a UUID column passes strings through.
  - After: T4, T35
  - Done when: `rspec spec/models spec/commands` → 0 failures, and on the PostgreSQL adapter job in CI
- [x] **T12** Fresh installs create `user_id` as bigint → REQ-16
  - Files: db/migrate/20251223000000_create_rails_error_dashboard_complete_schema.rb, spec/dummy/db/schema.rb, spec/migrations/create_rails_error_dashboard_complete_schema_spec.rb, docs/UPGRADING.md
  - Test: spec/migrations/create_rails_error_dashboard_complete_schema_spec.rb: with no `primary_key_type` both `user_id` columns are bigint; with `:uuid` they are uuid
  - After: none
  - Done when: `rspec spec/migrations` → 0 failures; `bin/check-schema-parity` passes; UPGRADING.md says how to widen an existing column
- [x] **T13** A connection timeout in the application lookup doesn't wait a second time → REQ-21
  - Files: lib/rails_error_dashboard/commands/log_error.rb, spec/commands/log_error_application_lookup_spec.rb
  - Test: spec/commands/log_error_application_lookup_spec.rb:
    - `find_or_create_by_name` raising `ActiveRecord::ConnectionTimeoutError` means `Application.first`
      is never called, and the capture returns nil without raising;
    - another error still takes the fallback.
  - After: T11
  - Done when: `rspec spec/commands` → 0 failures
- [x] **T32** Failure lines and job logs stop printing raw params and the capture payload → REQ-59, REQ-60
  - Files: lib/rails_error_dashboard/commands/log_error.rb, lib/rails_error_dashboard/error_reporter.rb, app/jobs/rails_error_dashboard/async_error_logging_job.rb, app/jobs/rails_error_dashboard/storm_flush_job.rb, app/jobs/rails_error_dashboard/application_job.rb, spec/integration/failure_log_privacy_spec.rb
    From S2 (`.shipkit/research/silent-failures-spike.md`, accepted 2026-11-20). It ships with PR 4: it fixes a
    defect any host at `log_level :error` has today.
  - Test: spec/integration/failure_log_privacy_spec.rb. The request carries `user[password]`, `card_number`,
    `user[email]` and `?reset_token=`, with Rails' template `filter_parameters`. It runs at the most verbose
    setting (`enable_internal_logging = true`, `log_level :debug`), on a `StringIO` logger:
    - a sync capture whose write fails (RED's table renamed) leaves none of the raw values in the log (REQ-59);
    - so does an `ErrorReporter` failure (a `current_user` whose `id` raises) during the same request (REQ-59);
    - `AsyncErrorLoggingJob.log_arguments?` and `StormFlushJob.log_arguments?` are false. An async capture's
      `Enqueued` line carries no `user_id`, `ip_address` or `user_agent` (REQ-60);
    - when a capture job's retries run out, the log names its class and job id and contains no argument value
      (REQ-60).

    The test bites when the old `@context.inspect` line is put back.
  - After: T13
  - Done when: `rspec` with `--example` for the new file → 0 failures on `RAILS_VERSION=7.2`, `8.0` and `8.1`
    (checking the example count); the full suite → 0 failures; `bin/benchmark` capture median within 0.2 ms of
    rc.1's

## Notifications
- [x] **T14** Channel jobs retry transient failures, and release the claim when retries run out → REQ-29, REQ-30, REQ-31
  - Files: app/jobs/rails_error_dashboard/concerns/transient_delivery.rb, app/jobs/rails_error_dashboard/concerns/plain_channel_message.rb, app/jobs/rails_error_dashboard/slack_error_notification_job.rb, app/jobs/rails_error_dashboard/email_error_notification_job.rb, app/jobs/rails_error_dashboard/discord_error_notification_job.rb, app/jobs/rails_error_dashboard/telegram_error_notification_job.rb, app/jobs/rails_error_dashboard/pagerduty_error_notification_job.rb, app/jobs/rails_error_dashboard/webhook_error_notification_job.rb, lib/rails_error_dashboard/services/notification_throttler.rb, lib/rails_error_dashboard/services/error_notification_dispatcher.rb, spec/jobs/notification_retry_spec.rb
  - Test: spec/jobs/notification_retry_spec.rb, for each channel:
    - a timeout, a refused connection, a 429 and a 503 each schedule a retry, asserted by the scheduled
      delay, not by a raise (lesson 2026-09-15);
    - a 400 and an unexpected error log and finish;
    - after 3 failed attempts `last_notified_at` is cleared when it still equals `claimed_at`, and kept
      when a newer claim replaced it;
    - a job enqueued without `claimed_at` releases nothing.
  - After: none
  - Done when: `rspec spec/jobs` → 0 failures; `klass.rescue_handlers` shows `TransientDeliveryError` checked before `StandardError`
- [x] **T15** One webhook job per URL, with a delivery id that survives retries → REQ-32, REQ-33
  - Files: lib/rails_error_dashboard/services/error_notification_dispatcher.rb, app/jobs/rails_error_dashboard/webhook_error_notification_job.rb, lib/rails_error_dashboard/services/webhook_delivery.rb, docs/WEBHOOKS.md, spec/jobs/webhook_delivery_id_spec.rb
  - Test: spec/jobs/webhook_delivery_id_spec.rb:
    - two URLs enqueue two jobs;
    - a post that fails then succeeds sends the same `X-Error-Dashboard-Delivery` both times;
    - two jobs send different ids;
    - a job enqueued by rc.1 (all URLs in one) still posts each URL.
  - After: T14
  - Done when: `rspec spec/jobs spec/services` → 0 failures; WEBHOOKS.md says at-least-once and how to drop duplicates by the header
- [x] **T16** CreateIssueJob counts a failure once, and decides on retries by a result code → REQ-34, REQ-35
  - Files: lib/rails_error_dashboard/commands/create_issue.rb, app/jobs/rails_error_dashboard/create_issue_job.rb, spec/jobs/create_issue_job_spec.rb, spec/commands/create_issue_spec.rb
  - Test:
    - a failed result adds one failure to the breaker;
    - under `I18n.with_locale(:de)`, `already_linked` and `not_configured` schedule no retry;
    - `CreateIssue` returns `code:` in each case.
  - After: none
  - Done when: `rspec spec/jobs spec/commands` → 0 failures

## Data lifecycle
- [x] **T17** Opt-in occurrence retention → REQ-23, REQ-24, REQ-25, REQ-64, REQ-65, REQ-66
  - Files: lib/rails_error_dashboard/configuration.rb, app/jobs/rails_error_dashboard/retention_cleanup_job.rb, lib/tasks/error_dashboard.rake, lib/generators/rails_error_dashboard/install/templates/initializer.rb, docs/guides/CONFIGURATION.md, docs/PUBLIC_API.md, spec/jobs/retention_cleanup_occurrences_spec.rb, _guides/configuration.md, app/models/rails_error_dashboard/event_count.rb, lib/rails_error_dashboard/queries/event_volume.rb, spec/lib/rails_error_dashboard/configuration_validation_spec.rb
    Amended 2026-11-28, with the maintainer's yes: REQ-64 to REQ-66 (design.md, the retention decision's
    amendment); the guide's Jekyll copy, which spec/docs/public_api_spec.rb also checks; the comments in
    `event_count.rb` and `event_volume.rb`, which said the buckets hold storm-shed events only.
  - Test: spec/jobs/retention_cleanup_occurrences_spec.rb:
    - with 30 days, a live group's 31-day occurrences and their contexts go and its 29-day ones stay,
      in batches of 1,000;
    - `occurrence_count`, `first_seen_at` and `last_seen_at` are unchanged;
    - with nil, nothing of a live group goes;
    - the rake preview counts occurrences;
    - with `retention_days` nil, the occurrences still go;
    - the 30-day count and the day counts of the deleted events are the same before and after;
    - when the buckets can't be written, the batch isn't deleted.

    spec/lib/rails_error_dashboard/configuration_validation_spec.rb:
    - 0, -1, 2.5 and "30" refuse to boot, and nil and 30 don't;
    - under 84 with `enable_baseline_alerts` on, boot warns; at 84, or with alerts off, it doesn't.
  - After: T6, T9
  - Done when: `rspec spec/jobs spec/lib` → 0 failures; the option is in PUBLIC_API.md and CONFIGURATION.md
- [x] **T18** A banner while expired errors outlive the grace period → REQ-26
  - Files: app/helpers/rails_error_dashboard/application_helper.rb, app/views/layouts/rails_error_dashboard.html.erb, config/locales/, spec/requests/retention_overdue_banner_spec.rb, docs/UPGRADING.md, _getting_started/upgrading.md, docs/guides/CONFIGURATION.md, _guides/configuration.md, spec/requests/issue_fetch_negative_cache_spec.rb
    Amended 2026-11-28, with the maintainer's yes: an UPGRADING bullet (an install that never scheduled the
    job sees the banner once an error is 92 days unseen) and a sentence in the `retention_days` row.
    Amended 2026-11-28, during T18: `issue_fetch_negative_cache_spec.rb` replaces `Rails.cache` with a double
    that fails `fetch` only. Every page now reads the cache generation, and the double's unexpected `read`
    raises an RSpec error that isn't a `StandardError`, so the page failed. The double fails `read` too, as a
    store that is down does.
  - Test: spec/requests/retention_overdue_banner_spec.rb, with `retention_days` 30:
    - an error last seen 33 days ago shows a banner naming `RetentionCleanupJob`;
    - one last seen 31 days ago doesn't;
    - with `retention_days` nil, no banner;
    - the check is cached for an hour.
  - After: T12, T17
    T12 is a file overlap only (`docs/UPGRADING.md`).
  - Done when: `rspec spec/requests` → 0 failures; the i18n check passes on every locale
- [x] **T19** Batch delete uses the batched delete → REQ-27, REQ-28
  - Files: lib/rails_error_dashboard/commands/batch_delete_errors.rb, spec/commands/batch_delete_errors_spec.rb
  - Test: spec/commands/batch_delete_errors_spec.rb, a new file. The older spec,
  spec/commands/rails_error_dashboard/commands/batch_delete_errors_spec.rb, stays as it is:
    - the errors, occurrences, contexts, comments, cascade patterns and event counts are gone;
    - no `ErrorLog` is instantiated, checked through `ActiveSupport::Notifications` `instantiation.active_record`;
    - `on_errors_batch_deleted` gets the ids.
  - After: none
  - Done when: `rspec spec/commands` → 0 failures

## Audit actor
- [x] **T20** `dashboard_actor` records who acted, and marks typed names unverified → REQ-36, REQ-37, REQ-38, REQ-68, REQ-69
  - Files: db/migrate/20261121000001_add_actor_verified_to_error_logs.rb, spec/dummy/db/schema.rb, lib/rails_error_dashboard/configuration.rb, docs/guides/CONFIGURATION.md, docs/PUBLIC_API.md, app/controllers/rails_error_dashboard/errors_controller.rb, app/controllers/rails_error_dashboard/webhooks_controller.rb, lib/rails_error_dashboard/commands/resolve_error.rb, lib/rails_error_dashboard/commands/batch_resolve_errors.rb, lib/rails_error_dashboard/commands/mute_error.rb, lib/rails_error_dashboard/commands/batch_mute_errors.rb, spec/requests/audit_actor_spec.rb, _guides/configuration.md, lib/generators/rails_error_dashboard/install/templates/initializer.rb, lib/rails_error_dashboard/commands/unmute_error.rb, lib/rails_error_dashboard/commands/batch_unmute_errors.rb, spec/migrations/add_actor_verified_spec.rb, docs/UPGRADING.md, _getting_started/upgrading.md, spec/db/migrations/round_trip_spec.rb
    Amended 2026-11-28, with the maintainer's yes: assigning is out (spec.md REQ-36's note; design.md, the audit
    actor decision's amendment), so `assign_error.rb` is too, and the migration adds two columns. In: the
    unmute commands (REQ-69), the guide's Jekyll copy and the template, which every new setting gets, and a
    migration spec like `add_capture_source_spec.rb`.
    Amended 2026-11-28, during T20: an UPGRADING bullet and its copy (names recorded before the upgrade show as
    unverified; the setting records the signed-in user), and the guide row describes T21's forms as well.
    And the migration round-trip registry (`round_trip_spec.rb`), which lists every guarded migration.
  - Test: spec/requests/audit_actor_spec.rb, for resolve, mute, batch resolve and batch mute:
    - with the setting returning "a@x", "a@x" is recorded and verified;
    - unset or nil, the typed name is recorded unverified;
    - raising, the typed name is recorded unverified and the response is a redirect, not a 500;
    - the issue webhook's "Webhook" is verified;
    - assigning keeps the typed assignee whatever the setting returns;
    - the mute comment's author and the resolution callbacks' `resolved_by` are the recorded name (REQ-68);
    - unmuting, one or in a batch, clears `muted_by_verified` with `muted_by` (REQ-69).

    spec/migrations/add_actor_verified_spec.rb: the two columns are nullable booleans, and a second run does
    nothing.
  - After: T12, T17, T18
    T18 is a file overlap only (`docs/guides/CONFIGURATION.md`), added 2026-11-28; PR 7 follows PR 6 anyway.
  - Done when: `rspec spec/requests spec/commands spec/migrations` → 0 failures; `bin/check-schema-parity` passes; the migration's `down` removes the two columns, checked on SQLite, PostgreSQL and MySQL
- [x] **T21** The error page marks an unverified name → REQ-39, REQ-67
  - Files: app/views/rails_error_dashboard/errors/_sidebar_metadata.html.erb, config/locales/, spec/requests/audit_actor_display_spec.rb, app/views/rails_error_dashboard/errors/_modals.html.erb
    Amended 2026-11-28, with the maintainer's yes: the resolve and mute modals (REQ-67).
  - Test: spec/requests/audit_actor_display_spec.rb:
    - an unverified resolver or muter renders `red-actor-unverified`, and a verified one doesn't;
    - the assignee never does;
    - with the setting on, the resolve and mute modals show "Recorded as the signed-in user" and no name
      field; with it off, the field is there.
  - After: T18, T20
  - Done when: `rspec spec/requests` → 0 failures; the i18n check passes on every locale

## Dashboard and queries
- [x] **T22** Shortcuts ignore modifier keys and `<select>` → REQ-40, REQ-41
  - Files: app/views/layouts/rails_error_dashboard.html.erb, spec/system/keyboard_shortcuts_spec.rb, app/views/rails_error_dashboard/errors/_show_scripts.html.erb, config/locales/, spec/requests/ui_js_i18n_spec.rb, spec/requests/detail_partials_i18n_b_spec.rb
    Amended 2026-11-29, with the maintainer's yes: the sidebar's `S` handler and REQ-40's rule for symbols
    (design.md, REQ-40 and REQ-41 in the smaller changes). Corrected the same day, with the maintainer's yes:
    the error page's `[` and `]` handler had been dead since v0.6.0, so T22 deletes it, with the section bar's
    CSS, its 13 labels in every locale, the spec that checked those labels render, and a spec comment that
    leaned on the script.
  - Test: spec/system/keyboard_shortcuts_spec.rb:
    - Ctrl+A, Meta+A and Alt+A stay on the page;
    - `a` in a focused `<select>` stays;
    - a plain `a` goes to Analytics;
    - Ctrl+S, Meta+S and Alt+S leave the sidebar as it was, and so does `s` in a `<select>`; Ctrl+/ leaves
      focus where it was;
    - `/` and `?` typed with Ctrl+Alt (AltGr on Windows) or Alt (Option on macOS) focus the search and open
      the shortcuts list.
  - After: T18, T21
    T21 is a file overlap only (`config/locales/`).
  - Done when: `rspec spec/system/keyboard_shortcuts_spec.rb` → 0 failures
- [x] **T23** A nonce on `<style>`, and a dashboard-only policy for style attributes → REQ-42, REQ-43
  - Files: app/views/layouts/rails_error_dashboard.html.erb, app/controllers/rails_error_dashboard/application_controller.rb, docs/SOURCE_CODE_INTEGRATION.md, spec/requests/csp_compatibility_spec.rb, app/views/rails_error_dashboard/errors/overview.html.erb, _features/source-code-integration.md, spec/system/csp_compatibility_spec.rb, spec/support/capybara.rb, spec/support/vendor/highlightjs-line-numbers.min.js, spec/support/vendor/README.md, CLAUDE.md, spec/support/host_csp.rb, spec/dummy/config/routes.rb, spec/dummy/config/source_viewer_fixture.rb, spec/requests/cdn_integrity_spec.rb
    Amended 2026-11-29, with the maintainer's yes (design.md, the content security policy decision's
    amendment): every `<style>`; the line-numbers plugin goes (its script tag, its vendored copy and its
    README row, CLAUDE.md's CDN list) and RED numbers the lines; the guide's Jekyll copy; a browser test, for
    which `capybara.rb` serves the vendored highlight.js.
    Amended 2026-11-30, in T23: `host_csp.rb` gives the dummy app a host policy for an example; the dummy app
    gains a page of its own (`routes.rb`) and a source file for the viewer; `cdn_integrity_spec.rb` counts 9
    CDN files, not 10.
  - Test: spec/requests/csp_compatibility_spec.rb:
    - with a host policy and a nonce generator, `<style>` carries the nonce and the header has
      `style-src-attr 'unsafe-inline'`;
    - with no host policy, no CSP header is added;
    - a host route outside the engine keeps its header unchanged;
    - every `<style>` in app/views, the mailers' excepted, is templated with the nonce, as `<script>` is.

    spec/system/csp_compatibility_spec.rb, under a host policy with a nonce on `script-src` and `style-src`:
    - the error list, the overview and the error page with its source viewer load with no policy violation;
    - the source viewer numbers its rows from the excerpt's first line and marks the error line, and a token
      that spans a line break keeps its class on both rows.
  - After: T22
  - Done when: `rspec spec/requests/csp_compatibility_spec.rb spec/system/csp_compatibility_spec.rb` → 0 failures; `rspec spec/requests/cdn_integrity_spec.rb` → 0 failures
- [x] **T24** MTTR computed in SQL → REQ-44
  - Files: lib/rails_error_dashboard/queries/mttr_stats.rb, spec/queries/mttr_stats_spec.rb
  - Test: spec/queries/mttr_stats_spec.rb:
    - a fixture with known durations gives the same overall, by-platform, by-severity and weekly values
      as rc.1's code;
    - no `ErrorLog` is instantiated.
  - After: none
  - Done when: `rspec spec/queries` → 0 failures, here and on the PostgreSQL and MySQL adapter jobs in CI
- [x] **T25** Filter options cached per application → REQ-45
  - Files: lib/rails_error_dashboard/queries/filter_options.rb, spec/queries/filter_options_spec.rb, lib/rails_error_dashboard/commands/unassign_error.rb
    Amended 2026-11-29, in T25: `UnassignError` didn't clear the cache (design.md, REQ-45).
  - Test: spec/queries/filter_options_spec.rb:
    - a second call inside 5 minutes runs no query;
    - `AnalyticsCacheManager.clear` makes the next call query, and so does unassigning an error;
    - a capture does not;
    - a cache store that raises falls back to the query.
  - After: none
  - Done when: `rspec spec/queries` → 0 failures
- [x] **T26** Local-variable capture skips frames by location → REQ-46
  - Files: lib/rails_error_dashboard/services/local_variable_capturer.rb, spec/services/local_variable_capturer_spec.rb, spec/dummy/app/ruby/local_capture_fixture.rb
    Amended 2026-11-30, in T26: a dummy-app file under `app/ruby/` for the end-to-end example, and the design
    entry's amendment (RED's own code by its directories).
  - Test: spec/services/local_variable_capturer_spec.rb:
    - `Rails.root/app/ruby/x.rb` and a root path containing `rails_error_dashboard` are captured;
    - a gem path, `Rails.root/vendor/`, RED's `Engine.root` and a path outside the root are skipped.
  - After: none
  - Done when: `rspec spec/services` → 0 failures; `bin/benchmark` capture median within 0.2 ms of rc.1's
- [x] **T27** The built-in plugins call themselves examples → REQ-47
  - Files: lib/rails_error_dashboard/plugins/audit_log_plugin.rb, lib/rails_error_dashboard/plugins/metrics_plugin.rb, lib/rails_error_dashboard/plugins/jira_integration_plugin.rb, docs/PLUGIN_SYSTEM.md, spec/lib/rails_error_dashboard/example_plugins_spec.rb, _features/plugin-system.md
    Amended 2026-11-30, in T27: the guide's Jekyll copy. T34 lists it too and comes after T27.
  - Test: spec/lib/rails_error_dashboard/example_plugins_spec.rb: each `description` starts with "Example:"
  - After: T8
  - Done when: `rspec spec/lib` → 0 failures; PLUGIN_SYSTEM.md no longer shows the Jira plugin registered in production

## Migrations
- [x] **T28** Repair an invalid group-identity index on PostgreSQL → REQ-48
  - Files: db/migrate/20261121000002_repair_group_identity_index.rb, spec/migrations/repair_group_identity_index_spec.rb, spec/db/migrations/round_trip_spec.rb, spec/dummy/db/schema.rb
    The round-trip registry lists the repair (`already_up_and_down`), and schema.rb's version moves to it.
  - Test: spec/migrations/repair_group_identity_index_spec.rb, PostgreSQL only and skipped elsewhere:
    - an index forced invalid (`UPDATE pg_index SET indisvalid = false`) is rebuilt valid, with
      duplicates merged;
    - a second run changes nothing;
    - on SQLite and MySQL it does nothing;
    - from design.md's 2026-11-29 amendment: duplicates behind a genuinely failed concurrent build are
      merged with what points at them; a foreign key the repair doesn't know stops it with no count
      changed and the index still invalid; a capture holding a duplicate's row lock is waited for;
    - from the second amendment: a missing index is built, duplicates merged first; a build that fails
      on a lock timeout after the drop leaves no index, and the next run builds it.
  - After: T20
  - Done when: `rspec spec/migrations` → 0 failures locally and on CI's PostgreSQL adapter job
- [x] **T29** New index migrations build concurrently on PostgreSQL → REQ-49
  - Files: spec/migrations/concurrent_index_spec.rb
  - Test: spec/migrations/concurrent_index_spec.rb scans `db/migrate/` for files after `20261015000002`, the last in rc.1:
    each `add_index` on a table the file doesn't create needs `algorithm: :concurrently` and
    `disable_ddl_transaction!`. A fixture string without them fails. From design.md's 2026-11-29
    amendment: raw `CREATE INDEX` SQL needs `CONCURRENTLY`, and an `algorithm:` whose value has
    `:concurrently` in it counts.
  - After: T28
  - Done when: `rspec spec/migrations/concurrent_index_spec.rb` → 0 failures

## Host conditions (after S1's amendment)
- [x] **T30** Captures survive a host rollback and prevented writes, and give up on a starved pool → REQ-17, REQ-18, REQ-19, REQ-20, REQ-22, REQ-51, REQ-52, REQ-53
  - Files: lib/rails_error_dashboard/configuration.rb, lib/rails_error_dashboard/services/capture_write_guard.rb, lib/rails_error_dashboard.rb, lib/rails_error_dashboard/commands/log_error.rb, lib/generators/rails_error_dashboard/install/templates/initializer.rb, docs/guides/CONFIGURATION.md, _guides/configuration.md, docs/PUBLIC_API.md, spec/services/capture_write_guard_spec.rb, spec/integration/host_conditions_spec.rb, app/jobs/rails_error_dashboard/async_error_logging_job.rb, lib/rails_error_dashboard/error_reporter.rb, spec/jobs/rails_error_dashboard/async_error_logging_job_spec.rb
    From S1's amendment (option 2). `capture_write_guard.rb` is new, and `lib/rails_error_dashboard.rb` requires it. `error_logs_record.rb` and `engine.rb` are no longer in it: option 2 adds no connection.
  - Test: spec/integration/host_conditions_spec.rb, sync, async without a request, and async with a
    `rack.response_finished` request env, each case citing its REQ:
    - a report inside `transaction { …; raise ActiveRecord::Rollback }` is stored once (REQ-17);
    - so are a rolled-back savepoint whose outer commits, a rolled-back savepoint whose outer then rolls back,
      and a committed savepoint whose outer rolls back (REQ-17, REQ-51);
    - a report inside a committed transaction is stored once, after the commit, with `occurred_at` at the
      report time and not the commit's (REQ-51);
    - one inside `while_preventing_writes`, and one inside `connected_to(role: :reading, prevent_writes: true)`,
      is stored (REQ-18);
    - a `StatementInvalid` or `ReadOnlyError` on RED's INSERT drops it without raising (REQ-19);
    - with the pool the step writes through held, the capture returns within `capture_connection_timeout` plus
      50 ms, stores nothing and makes one checkout (REQ-20). In a request with async capture, the request
      thread makes no checkout (REQ-53);
    - the 101st report inside one transaction is dropped, and the first 100 are stored (REQ-52);
    - with `isolate_capture_writes = false`, each case behaves as in rc.1 (REQ-22);
    - with `use_separate_database`, the same cases (SQLite: a second file).
    - with a queue adapter that runs the job on the reporting thread and can't schedule a retry (`:inline`;
      the adapter's `enqueue_at` stubbed to raise `NotImplementedError`), a refused write and a pool run dry
      drop the capture without raising, after one bounded wait (REQ-19, REQ-20). Added 2026-11-26 with the
      maintainer's yes, with the job, `error_reporter.rb` and the job spec (design.md, the S1 decision's
      second amendment).
    `docs/guides/CONFIGURATION.md` states that, in a reading role, a capture is written through the writing
    role, and that a far writing database adds that round trip to sync capture (S1, accepted 2026-11-20).
    spec/services/capture_write_guard_spec.rb: that the checkout bound does nothing outside a lease, and no
    raise from any of its three entry points. (Amended 2026-11-25: the lease no longer uses the private
    `connection_lease`, so it has no fallback to test; design.md, the S1 decision's amendment.)
    Every hang test asserts the elapsed time as well as the end state (tasks/lessons.md, 2026-10-30).
  - After: T1, T13, T20, T32
  - Done when:
    - `RAILS_VERSION=7.2`, `8.0` and `8.1` `rspec spec/integration/host_conditions_spec.rb spec/services/capture_write_guard_spec.rb`
      → 0 failures each on SQLite locally, run with `--example` or by checking the example count
      (tasks/lessons.md: `.rspec` pins the pattern);
    - the same against the local PostgreSQL 16 and MySQL 8.4 (`mysql@8.4`, port 3307) services
      (`DATABASE_URL` as in `test.yml`'s adapter job), on all three Rails versions;
    - `spec/integration/capture_query_budget_spec.rb` still passes (no added query per capture);
    - `bin/benchmark` capture median within 0.2 ms of rc.1's.
    CI proves the 9 combinations in T31. The existing adapter jobs run Rails 8.1 only (`test.yml:104`).
- [x] **T31** A chaos target for host conditions on every database and Rails version → REQ-50
  - Files: bin/pre-release-test, test/pre_release/chaos/phase_q_host_conditions.rb, .github/workflows/test.yml
  - Test: test/pre_release/chaos/phase_q_host_conditions.rb covers:
    - one error from two release directories gives one group;
    - a report in a rolled-back transaction is kept;
    - a report under `while_preventing_writes` is kept;
    - a report with RED's pool held returns fast.
  - After: T30
  - Done when:
    - `HOST_DATABASE=<db> RAILS_VERSION=<rails> bin/pre-release-test full_host_conditions` passes locally for
      each of `sqlite`, `postgresql` and `mysql` with each of `7.2`, `8.0` and `8.1`;
    - the CI job's 9 rows (database by Rails, with `test.yml`'s `postgres:16` and `mysql:8.4` services) are
      green.

## Capture failures (after S2's amendment)
- [x] **T33** One trimmed line per call site and failure class a minute, default `:error`, detail at debug → REQ-54, REQ-55, REQ-56, REQ-57, REQ-58
  - Files: lib/rails_error_dashboard/services/capture_failure_log.rb, lib/rails_error_dashboard.rb, lib/rails_error_dashboard/configuration.rb, lib/generators/rails_error_dashboard/install/templates/initializer.rb, lib/rails_error_dashboard/commands/log_error.rb, lib/rails_error_dashboard/error_reporter.rb, lib/rails_error_dashboard/middleware/error_catcher.rb, lib/rails_error_dashboard/commands/record_occurrence_context.rb, lib/rails_error_dashboard/services/error_hash_generator.rb, lib/rails_error_dashboard/plugin.rb, lib/rails_error_dashboard/plugin_registry.rb, lib/rails_error_dashboard/services/storm_protection/gate.rb, lib/rails_error_dashboard/commands/flush_storm_counts.rb, app/jobs/rails_error_dashboard/async_error_logging_job.rb, app/jobs/rails_error_dashboard/application_job.rb, app/jobs/rails_error_dashboard/storm_flush_job.rb, lib/rails_error_dashboard/services/capture_write_guard.rb, lib/rails_error_dashboard/logger.rb, spec/rails_helper.rb, spec/services/capture_failure_log_spec.rb, spec/integration/capture_failure_lines_spec.rb, and the specs that asserted on rc.1's lines (spec/commands/log_error_spec.rb, spec/commands/log_error_after_response_spec.rb, spec/lib/rails_error_dashboard/commands/log_error_spec.rb, spec/lib/rails_error_dashboard/commands/async_logging_spec.rb, spec/lib/rails_error_dashboard/plugin_registry_spec.rb, spec/lib/rails_error_dashboard_spec.rb, spec/jobs/rails_error_dashboard/async_error_logging_job_spec.rb, spec/services/capture_write_guard_spec.rb)
    The sites are the research file's Appendix A1 rows marked "capture" and "worker", and the worker's direct lines
    named in spec.md's "Capture failures" terms. `capture_failure_log.rb` is new, and `lib/rails_error_dashboard.rb`
    requires it.
    Open item from T30 (2026-11-26, maintainer's yes): seven jobs enqueued from capture code share
    `ApplicationJob`'s `retry_on` without the `:inline` guard T30 gave `AsyncErrorLoggingJob`: the issue-tracker
    jobs, `NotificationBurstSummaryJob`, `BaselineAlertJob`, `StormFlushJob`, `StormNotificationJob`,
    `SwallowedExceptionFlushJob` and `RackAttackFlushJob`. Not probed yet (design.md, the S1 decision's second
    amendment). Decided 2026-11-27, with the maintainer's yes: T36, below, not T33.
    Amended 2026-11-27: `capture_write_guard.rb` joins the list for T30's four sites (spec.md's amended terms),
    `logger.rb` for `Logger.enabled?`, and `spec/rails_helper.rb` to reset the limiter before each example.
  - Test: spec/services/capture_failure_log_spec.rb, with an injected clock:
    - 50 failures with one key give one line. The next line, 60 s later, carries the suppressed count (REQ-54);
    - two failure classes at one site give two lines (REQ-54);
    - the 101st key drops the oldest;
    - `report` never raises (REQ-54);
    - the line holds no message, context, param, URL or backtrace: a failure whose message carries a password
      and a PostgreSQL-style `Failing row contains` leaves neither in the log (REQ-55).

    spec/integration/capture_failure_lines_spec.rb covers each path the spike measured, 20 failures each: sync
    with RED's table renamed, the async worker with RED's table renamed (retryable), the worker with a column
    missing at boot (payload error), a raising plugin, a raising `custom_fingerprint`, and a failing flush job.
    - At `:error`, one summary line per key (REQ-54);
    - at `:silent`, no line at all, the worker's included (REQ-56);
    - with `enable_internal_logging` and `:debug`, the detail for every failure, its context filtered (REQ-57,
      REQ-59);
    - `Configuration.new.log_level` is `:error`, and the generated initializer sets `:error` (REQ-58).

    The test bites when the limiter is bypassed (20 lines) or the old lines are put back.
  - After: T7, T30, T32
  - Done when:
    - `rspec` with `--example` for both new files → 0 failures on `RAILS_VERSION=7.2`, `8.0` and `8.1` (checking
      the example count);
    - the full suite → 0 failures;
    - `bin/benchmark` capture median within 0.2 ms of rc.1's, and storm check under 15 µs;
    - the spike's 60 s sync storm, rerun on the branch with storm protection off, writes at most 10 RED lines.
- [x] **T36** No RED job's unschedulable retry raises into the host → REQ-63
  - Files: app/jobs/rails_error_dashboard/application_job.rb, app/jobs/rails_error_dashboard/async_error_logging_job.rb, app/jobs/rails_error_dashboard/concerns/transient_delivery.rb, lib/rails_error_dashboard/commands/log_error.rb, spec/jobs/unschedulable_retry_spec.rb
    Added 2026-11-27 with the maintainer's yes (design.md, the S1 decision's third amendment).
  - Test: spec/jobs/unschedulable_retry_spec.rb, first on the code as it is, with the adapter's `enqueue_at`
    stubbed to raise `NotImplementedError` (never a swapped adapter), and each job run through
    `perform_enqueued_jobs`:
    - each of the six jobs that can raise into `retry_on` (the four issue-tracker jobs, `StormFlushJob`,
      `BaselineAlertJob`) fails once and raises nothing; the attempt is its last, and one line says so (REQ-63);
    - every RED job class, read from `app/jobs`, ends an unschedulable retry without raising (REQ-63);
    - a sync capture whose issue-tracker job fails that way still runs its later steps (REQ-63);
    - `LogError.enqueue_after_response` raises nothing when the enqueue raises a `ScriptError` (REQ-63).

    The notification jobs still release their claim, and the capture job still drops its capture with one line:
    spec/jobs/notification_retry_spec.rb and spec/jobs/rails_error_dashboard/async_error_logging_job_spec.rb pass
    unchanged in what they assert.
  - After: T14, T33
  - Done when: the new spec, `notification_retry_spec.rb` and `async_error_logging_job_spec.rb` → 0 failures on
    `RAILS_VERSION=7.2`, `8.0` and `8.1`; the full suite → 0 failures; `bin/benchmark` as for T33.
- [x] **T34** Say what `log_level` and `enable_internal_logging` each gate, and what an upgrade keeps → REQ-61
  - Files: docs/guides/CONFIGURATION.md, docs/guides/SETTINGS.md, docs/TROUBLESHOOTING.md, docs/PUBLIC_API.md, docs/UPGRADING.md, _getting_started/upgrading.md, lib/generators/rails_error_dashboard/install/templates/initializer.rb, _guides/configuration.md, _guides/settings.md, _reference/troubleshooting.md, docs/PLUGIN_SYSTEM.md, _features/plugin-system.md, docs/guides/BATCH_OPERATIONS.md, _guides/batch-operations.md, lib/rails_error_dashboard/logger.rb
    Amended 2026-11-27: each doc's Jekyll copy; the plugin and batch-operation guides and `logger.rb`'s comment,
    which gave `:silent` as the default or told readers to look for rc.1's failure text; and, with the maintainer's
    yes, an UPGRADING bullet for T30 (captures wait for the host's transaction). `docs/PUBLIC_API.md` is unchanged:
    it lists names and keeps each fact in one place, so it links the Configuration Guide for what the two
    settings gate. The template's sync comment gives the deploy-shape benchmark's numbers, not "~1-5ms".
  - Test: none, prose (REQ-61 is waived). Read-through: each file says that error lines need only `log_level`,
    and that `enable_internal_logging` gates `warn`, `info` and `debug`. `UPGRADING.md` and its Jekyll copy say
    an existing install keeps the `:silent` its initializer sets, and how to switch to `:error`. The template's
    troubleshooting example no longer sets `enable_internal_logging` for `:error`.
  - After: T27, T33
    T27 is a file overlap only (`docs/PLUGIN_SYSTEM.md`), as T30's T20 is: T34 lands first, in PR 11, and
    PR 8 takes the conflict.
  - Done when: the read-through above passes, and `git grep -n "enable_internal_logging"` in `docs/` and
    `_getting_started/` shows no line saying it is needed for errors

## Migrations, added under the No Known Gaps rule (2026-11-29)
- [x] **T37** The shipped group-identity migration merges everything that points at a duplicate → REQ-70
  - Files: db/migrate/20260915000001_add_group_identity_unique_index_to_error_logs.rb, spec/db/migrations/group_identity_merge_spec.rb, docs/TROUBLESHOOTING.md, _reference/troubleshooting.md
  - Test: spec/db/migrations/group_identity_merge_spec.rb, on SQLite and PostgreSQL (MySQL builds no such index):
    - a losing duplicate's occurrence, occurrence context, comment and event-count buckets go to the survivor,
      and its cascade patterns are deleted;
    - a foreign key the migration doesn't know stops it with no count changed, and the next run finishes;
    - on PostgreSQL, a capture holding a duplicate's row lock is waited for.
  - After: T28, T34
  - Done when: `rspec spec/db/migrations` → 0 failures on SQLite, PostgreSQL and MySQL
- [x] **T38** Group identity on MySQL → REQ-71
  - Files: db/migrate/20261129000001_add_group_identity_index_on_mysql.rb, spec/migrations/group_identity_on_mysql_spec.rb, spec/db/migrations/round_trip_spec.rb, spec/dummy/db/schema.rb, spec/docs/rollback_docs_spec.rb, docs/TROUBLESHOOTING.md, _reference/troubleshooting.md, docs/guides/DATABASE_OPTIMIZATION.md, _guides/database-optimization.md, spec/commands/find_or_increment_error_spec.rb, spec/commands/find_or_increment_error_v1_fallback_spec.rb, spec/commands/flush_storm_counts_v1_fallback_spec.rb, benchmark/scenarios.rb, db/migrate/20260915000001_add_group_identity_unique_index_to_error_logs.rb, spec/commands/batch_delete_errors_spec.rb
    From design.md's decision for REQ-71 (decided 2026-11-29): the index keeps the name
    `index_error_logs_on_group_identity`, so the `down` guards in `20251224081522`, `20260106094233` and
    `20260826000001`, which look it up by name, refuse on MySQL too, and the troubleshooting page says so.
    The specs and the benchmark scenario that skip "where the index doesn't exist" run on MySQL from here;
    their comments stop saying MySQL never has it, and so does `20260915000001`'s header (a comment only).
  - Test: spec/migrations/group_identity_on_mysql_spec.rb, on MySQL 8.4 and MariaDB 11.4 through Rails:
    - a second unresolved row with one identity is refused, and resolved rows and rows without a hash are not;
    - a NULL environment or window is the same identity as an empty one, and length-prefixing keeps
      `('h1', 'a:b')` apart from `('h1:a', 'b')`;
    - the duplicates a host already holds are merged, with what points at them, by the generated column
      (design.md's first amendment), so a table whose default collation differs from its columns' still
      gets its index;
    - a capture incrementing a duplicate is waited for and its count kept, and a table the migration
      doesn't know that points at a duplicate stops it with no count changed, as REQ-70 does on SQLite and
      PostgreSQL;
    - the `down` guards of the three migrations whose columns the identity reads refuse on MySQL too;
    - the column and the index are added with `ALGORITHM=INPLACE, LOCK=NONE`, and Rails never writes the
      column;
    - `FindOrIncrementError`'s `RecordNotUnique` retry joins the existing group;
    - `down` drops the index and the column and keeps merged groups merged;
    - on SQLite and PostgreSQL the migration does nothing.
  - After: T19, T28, T37
  - Done when: `rspec spec/migrations spec/db/migrations spec/docs` → 0 failures on SQLite, PostgreSQL, MySQL
    and MariaDB, and the full suite → 0 failures on SQLite and MySQL
- [x] **T46** Reopening a resolved duplicate refuses and links the open group → REQ-79
  - Files: lib/rails_error_dashboard/commands/assign_error.rb, lib/rails_error_dashboard/commands/update_error_status.rb, app/controllers/rails_error_dashboard/errors_controller.rb, app/controllers/rails_error_dashboard/webhooks_controller.rb, config/locales/, spec/commands/assign_error_spec.rb, spec/commands/update_error_status_spec.rb, spec/requests/open_duplicate_refusal_spec.rb, spec/controllers/webhooks_controller_spec.rb, lib/rails_error_dashboard/queries/unresolved_twin.rb, lib/rails_error_dashboard.rb, spec/queries/unresolved_twin_spec.rb, app/views/rails_error_dashboard/errors/show.html.erb
    A flash is shown as text (the layout HTML-escapes it; probe: `tasks/scratch/t46/flash_xss_probe.log`), so
    the message names the open error and the error page links it from `flash[:open_duplicate_id]`.
  - Test: spec/commands/assign_error_spec.rb, spec/commands/update_error_status_spec.rb and
    spec/requests/open_duplicate_refusal_spec.rb, on SQLite, PostgreSQL and MySQL (after T38), with a
    resolved and an unresolved error holding one identity:
    - assigning the resolved one, or moving it to "new", returns `success: false` with its reason and the
      open error, and changes neither row;
    - the error page answers with a redirect, not HTTP 500, and its message names the open error and links
      to it;
    - an issue reopened on the forge leaves the resolved error as it is, logs one line naming the open
      error and no database message, and answers 200 (spec/controllers/webhooks_controller_spec.rb);
    - without an open twin, both commands and the webhook reopen as before.
  - After: T21, T38, T22
    T22 is a file overlap only (`config/locales/`, its 13 deleted labels): T46 landed first, in PR 12.
  - Done when: `rspec spec/commands/assign_error_spec.rb spec/commands/update_error_status_spec.rb spec/requests/open_duplicate_refusal_spec.rb` → 0 failures on SQLite, PostgreSQL and MySQL
- [x] **T47** New index migrations build online on MySQL too → REQ-49
  - Files: spec/migrations/concurrent_index_spec.rb
  - Test: spec/migrations/concurrent_index_spec.rb:
    - a raw `ALTER TABLE ... ADD [UNIQUE] INDEX` on a table the file doesn't create needs `ALGORITHM=INPLACE`
      and `LOCK=NONE`; red first against a copy of T38's migration with each clause taken out in turn;
    - Rails' MySQL `add_index` can't say `LOCK=NONE`, so an `add_index` on such a table passes only where it
      can't run on MySQL: inside `if postgresql?` or `unless mysql?`, or after `return if mysql?` or
      `return unless postgresql?` in the same method. `algorithm: (:concurrently if postgresql?)` alone
      fails, and the file's header comment says so.
  - After: T29, T38
  - Done when: `rspec spec/migrations/concurrent_index_spec.rb` → 0 failures
- [x] **T48** A capture that gives a group its environment joins the open group holding that identity → REQ-80
  - Files: lib/rails_error_dashboard/commands/find_or_increment_error.rb, spec/commands/find_or_increment_error_spec.rb
  - Test: spec/commands/find_or_increment_error_spec.rb, on SQLite, PostgreSQL and MySQL (after T38): an open
    NULL-environment group seen recently and an open "production" twin quiet for more than a day, both with
    a NULL window; a "production" capture counts on the twin, leaves the NULL-environment group as it was,
    and raises nothing, on the increment path and on the create-race retry.
  - After: T38
  - Done when: `rspec spec/commands/find_or_increment_error_spec.rb` → 0 failures on SQLite, PostgreSQL and MySQL
- [x] **T49** The environment backfill leaves a colliding error as it is and says how many → REQ-81
  - Files: lib/rails_error_dashboard/commands/backfill_environments.rb, lib/tasks/rails_error_dashboard_tasks.rake, spec/commands/backfill_environments_spec.rb
  - Test: spec/commands/backfill_environments_spec.rb, on SQLite, PostgreSQL and MySQL (after T38): with one
    NULL-environment error whose environment an open twin holds and others that don't collide, the others
    are filled in, the colliding one stays NULL, nothing raises, and the count left is reported.
  - After: T38
  - Done when: `rspec spec/commands/backfill_environments_spec.rb` → 0 failures on SQLite, PostgreSQL and MySQL

## Added to PR 8 under the No Known Gaps rule (2026-11-29)
- [x] **T39** A status change to resolved records the resolver → REQ-72
  - Files: lib/rails_error_dashboard/commands/update_error_status.rb, app/controllers/rails_error_dashboard/errors_controller.rb, spec/commands/update_error_status_spec.rb, spec/requests/audit_actor_spec.rb, lib/rails_error_dashboard/commands/snooze_error.rb, spec/commands/snooze_error_spec.rb, spec/system/query_integration_spec.rb
    Amended 2026-11-29, with the maintainer's yes: the status and snooze comments (REQ-72 amended).
    Amended 2026-11-30, in T39: a system example that expected the snooze comment under the assignee's name.
  - Test: spec/requests/audit_actor_spec.rb and spec/commands/update_error_status_spec.rb:
    - with `dashboard_actor` set, a status change to resolved records its name, verified;
    - without it, no name is recorded, because the status form asks for none;
    - the resolution callbacks get that name, never the assignee's;
    - the status-change and snooze comments carry `dashboard_actor`'s name when it gives one, else "System",
      never the assignee's (spec/commands/snooze_error_spec.rb too).
  - After: T20, T46
  - Done when: `rspec spec/requests/audit_actor_spec.rb spec/commands/update_error_status_spec.rb spec/commands/snooze_error_spec.rb` → 0 failures
- [x] **T40** Baselines count event-count buckets → REQ-73
  - Files: lib/rails_error_dashboard/services/baseline_calculator.rb, spec/services/baseline_calculator_spec.rb, lib/rails_error_dashboard/configuration.rb, spec/lib/rails_error_dashboard/configuration_validation_spec.rb, lib/rails_error_dashboard/queries/baseline_stats.rb, spec/queries/baseline_stats_spec.rb, docs/guides/CONFIGURATION.md, _guides/configuration.md, lib/generators/rails_error_dashboard/install/templates/initializer.rb
    Amended 2026-11-29, in T40: the anomaly check's current counts, which must count in the baselines' units
    (design.md, REQ-73).
    Amended 2026-11-30, in T40: the configuration guide, its Jekyll copy and the installer template, which
    told readers to keep `occurrence_retention_days` at 84 or more and that boot warns below it; REQ-66's
    text.
  - Test: spec/services/baseline_calculator_spec.rb: a bucket's events count in the hourly, daily and weekly
    baselines as occurrence rows do; spec/lib/rails_error_dashboard/configuration_validation_spec.rb: with
    `occurrence_retention_days` under 84 and baseline alerts on, boot no longer warns (REQ-66 amended);
    spec/queries/baseline_stats_spec.rb: the current hour, day and week count a bucket's events too, in both
    `current_counts` and `current_counts_by_pair`, and `current_counts` makes two queries.
  - After: T17, T20, T30, T33, T34
    T34 is a file overlap only (the guide, its copy and the template).
  - Done when: `rspec spec/services/baseline_calculator_spec.rb spec/lib/rails_error_dashboard/configuration_validation_spec.rb spec/queries/baseline_stats_spec.rb` → 0 failures
- [x] **T50** Ruby's and gems' frames are known by where they are → REQ-82
  - Files: lib/rails_error_dashboard/services/backtrace_parser.rb, lib/rails_error_dashboard/services/issue_body_formatter.rb, lib/rails_error_dashboard/services/error_normalizer.rb, lib/rails_error_dashboard/services/backtrace_processor.rb, lib/rails_error_dashboard/services/error_hash_generator.rb, spec/services/backtrace_parser_spec.rb, spec/services/issue_body_formatter_spec.rb, spec/services/error_normalizer_spec.rb, spec/lib/rails_error_dashboard/services/backtrace_processor_spec.rb, spec/services/error_hash_generator_v2_spec.rb
    Added 2026-11-29, with the maintainer's yes, under the No Known Gaps rule (design.md, the REQ-82 decision).
    Amended 2026-11-30, with the maintainer's yes (twice): gems' frames by a gem directory's shape, the
    capture path's two readers, `<internal:` frames in `from_attributes`, and Rails' frames (REQ-82 amended).
  - Test:
    - for apps under `/home/me/code/ruby/shop` and `/home/me/gems/shop`, given their frames in full,
      `BacktraceParser` calls them the app's, the issue body keeps them, and
      `ErrorNormalizer.extract_significant_frames` returns them;
    - with `Rails.root` under a `gems/` or `lib/ruby/` folder, `BacktraceProcessor.shorten_gem_path` stores the
      app's frames relative to the root and the v2 identity gets its app frame, while gems under the root's
      `vendor/bundle` stay gems';
    - Ruby's and gems' frames from rbenv, rvm, asdf, mise, chruby, Homebrew, Docker's `/usr/local`, Debian,
      Fedora, Windows, JRuby, Heroku, a development build of Ruby, Bundler's git checkouts and gem homes, in
      full and as stored, stay Ruby's or gems'; `shorten_gem_path` stores them as rc.1 did; and they give the
      same significant frames as rc.1's `ErrorNormalizer` but for `<internal:` frames, which are skipped;
    - the error page's short path names a gem without its version (`rails-html-sanitizer/lib/...`), for a
      frame in full and as stored, and labels Rails' frames as Rails', not a gem's;
    - the short path of an app frame stored relative to the root is that path (`app/models/order.rb`, not
      `order.rb`), and the issue body drops gems' and Ruby's frames as stored (`gems/...`, `ruby/...`).
      Amended 2026-11-30, in T50: two gaps the same rules had, found in its probes.
  - After: T26, T5, T33
    T5 and T33 are file overlaps only (error_hash_generator.rb).
  - Done when: `rspec spec/services spec/lib/rails_error_dashboard/services/backtrace_processor_spec.rb` → 0 failures, and `bin/benchmark` passes
- [x] **T52** `from_attributes`' frames carry the method on every Ruby → REQ-84
  - Files: lib/rails_error_dashboard/services/error_normalizer.rb, spec/services/error_normalizer_spec.rb
    Added 2026-11-30, with the maintainer's yes, under the No Known Gaps rule (design.md, the REQ-84 decision).
    Amended 2026-11-30, with the maintainer's yes: frames of any extension, and a compiled template's method
    left out (REQ-84 amended); narrowed the same day, with the maintainer's yes, to compiled templates' frames.
  - Test: spec/services/error_normalizer_spec.rb: a Ruby 3.4 line (`in 'block in Order#total'`) gives the same
    frame as Ruby 3.3's (``in `block in total'``), and Ruby 3.3 lines of `.rb` files give rc.1's frames; a
    template's frame counts by its file, without its compiled method, so errors in two templates differ and one
    template compiled twice gives one frame; a binstub's frame adds nothing, as in rc.1.
  - After: T50, T53
    T53 is a code dependency only: T52 reads T53's compiled-template check.
  - Done when: `rspec spec/services/error_normalizer_spec.rb` → 0 failures
- [x] **T53** A compiled template's frame is its file in the v2 identity → REQ-85
  - Files: lib/rails_error_dashboard/services/error_hash_generator.rb, spec/services/error_hash_generator_v2_spec.rb
    Added 2026-11-30, with the maintainer's yes, under the No Known Gaps rule (design.md, the REQ-85 decision).
  - Test: spec/services/error_hash_generator_v2_spec.rb: an error raised in a real template, compiled twice,
    gives one v2 identity, from locations and from strings; its v2 frame is the template's path; a `.rb`
    file's method whose name looks like a compiled template's is kept.
  - After: T50
  - Done when: `rspec spec/services/error_hash_generator_v2_spec.rb` → 0 failures, and `bin/benchmark` passes

## Known gaps (PR 13, under the No Known Gaps rule, 2026-11-29)
- [x] **T41** One log prefix per line → REQ-74
  - Files: lib/rails_error_dashboard/logger.rb, spec/lib/rails_error_dashboard/logger_spec.rb
    Plus every file whose calls pass the prefix again (at least 10, found by the test's scan).
  - Test: spec/lib/rails_error_dashboard/logger_spec.rb: a message that already starts with the prefix is
    logged with it once, and a scan of lib/ and app/ finds no call to RED's Logger that passes it.
  - After: T33, T34
  - Done when: `rspec spec/lib/rails_error_dashboard/logger_spec.rb` → 0 failures
- [x] **T42** Jekyll copies carry every section → REQ-75
  - Files: _guides/notifications.md, spec/docs/jekyll_copies_spec.rb
    Plus any other copy the test finds short.
    Done 2026-12-07: nine copies, and three guides' "main README" links. The test compares every line, headings
    included, link targets aside: a heading check alone was shown redundant by a break.
  - Test: spec/docs/jekyll_copies_spec.rb: every heading of each docs/ page that has a Jekyll copy appears in
    that copy; it fails on `_guides/notifications.md` today.
  - After: none
  - Done when: `rspec spec/docs` → 0 failures
- [x] **T43** The REQ-52 test needs no garbage collector timing → REQ-76
  - Files: spec/services/capture_write_guard_spec.rb
    Plus lib/rails_error_dashboard/services/capture_write_guard.rb, docs/guides/CONFIGURATION.md and its copy.
    Amended 2026-12-07, with the maintainer's yes: only GC stopped a lost capture counting, so the spec alone
    couldn't drop `GC.start` (design.md, the weak-map bullet's amendment).
  - Test: the same file: the example proves the blocks Rails never ran stop being counted without calling
    `GC.start`, and a break that keeps counting them fails it.
  - After: T30, T33
  - Done when: `rspec spec/services/capture_write_guard_spec.rb` → 0 failures, 20 runs in a row
- [x] **T44** The sync-app phase E chaos failure → REQ-77
  - Files: test/pre_release/chaos/phase_e_error_capture.rb
    Plus whatever the reproduction shows is at fault.
  - Test: the failure reproduced first (a loop of `bin/pre-release-test full_sync`), then gone over the same
    number of runs.
    Amended 2026-12-07, with the maintainer's yes: 30 loop runs passed. The mechanism was reproduced
    deterministically instead (16 random hex digits read as a card number and stored "[FILTERED]"), and the test
    is `spec/integration/chaos_probes_spec.rb`, a scan; eleven probes in phases A, E, G and I changed.
  - After: T31
  - Done when: `bin/pre-release-test full_sync` passes 10 runs in a row
- [x] **T45** No known defects left in code, specs and docs → REQ-78, REQ-88
  - Files: app/jobs/rails_error_dashboard/create_issue_job.rb, spec/jobs/create_issue_job_spec.rb, spec/spec_helper.rb, spec/integration/host_conditions_spec.rb, PROJECT_MAP.md, ROADMAP.md, .shipkit/specs/_shipped/release-1-0-rc1/spec.md
    Plus spec/spec_helper_spec.rb, .shipkit/specs/_shipped/deploy-shape-benchmark/spec.md and the files that
    name the two specs' folders (benchmark/load/, bin/benchmark-load, two workflows). Amended 2026-12-07, with
    the maintainer's yes: deploy-shape-benchmark drifted too, and both specs move to _shipped.
  - Test: spec/jobs/create_issue_job_spec.rb: a deleted error is still discarded once the dead rescue goes; the
    suite prints no SimpleCov deprecation; spec-check reads host_conditions_spec's citations; PROJECT_MAP.md
    and ROADMAP match the repository at the commit.
    Amended 2026-12-07, with the maintainer's yes: the records are REQ-88, prose, read at 977b12ce;
    spec/docs/project_records_spec.rb checks PROJECT_MAP's paths and the shipped specs' status.
  - After: T16, T30
  - Done when: `bundle exec rspec` → 0 failures and no SimpleCov deprecation in its output
- [x] **T51** Name the MySQL and MariaDB versions RED supports, and prove `20261129000001` on the oldest → REQ-83
  - Files: README.md, docs/QUICKSTART.md, _getting_started/quickstart.md, .github/workflows/test.yml
    Added 2026-11-29, with the maintainer's yes, under the No Known Gaps rule. The maintainer picks the
    versions first; the MariaDB CI job needs its own yes.
    Done 2026-12-07: MySQL 8.0 and MariaDB 10.11 (the maintainer's pick), CI rows `mariadb` and `mysql-8.0` (each
    with its own yes), MariaDB's time-zone command in every doc, and `spec/ci/workflows_spec.rb`.
  - Test: `spec/migrations` and `spec/db/migrations` on the oldest supported MySQL and the oldest supported
    MariaDB, in Docker, then on CI's MariaDB job. The docs part is prose.
  - After: T31, T38
  - Done when: `rspec spec/migrations spec/db/migrations` → 0 failures on both oldest versions; the docs name them
- [x] **T54** A crash's backtrace is stored relative to the crashing app's root → REQ-86
  - Files: lib/rails_error_dashboard/services/crash_capture.rb, spec/services/crash_capture_spec.rb
    Added 2026-11-30, in PR 8's T52, with the maintainer's yes, under the No Known Gaps rule (design.md, the
    REQ-86 decision).
  - Test: spec/services/crash_capture_spec.rb: a crash file records the crashing process's `Rails.root`; one
    boot crash written from two release directories is imported as one group, its backtrace stored as other
    captures store theirs (`config/initializers/...`); a crash file without a root is imported as before; the
    at-exit hook still writes its file when `Rails.root` raises.
  - After: T52
    A code dependency only: T54 uses T50's `shorten_gem_path(line, root)` and hashes with T52's frames.
    Done 2026-12-07, adding `BacktraceProcessor.truncate`'s `root:` keyword and a line in docs/FEATURES.md and
    its copy.
  - Done when: `rspec spec/services/crash_capture_spec.rb spec/services/crash_capture_boot_spec.rb` → 0 failures

- [x] **T55** The user count is bounded on MariaDB too → REQ-87
  - Files: lib/rails_error_dashboard/helpers/user_model_detector.rb, spec/helpers/user_model_detector_spec.rb
    Added 2026-12-07 under the No Known Gaps rule: T51's full suite on MariaDB 10.11.20 found it.
  - Test: spec/helpers/user_model_detector_spec.rb: on MariaDB, a count too slow for the limit gives nil well
    before it would finish and the connection still works, and the statement is `SET STATEMENT
    max_statement_time=5.0 FOR SELECT COUNT(*) ...`; MySQL keeps its hint.
  - After: none
  - Done when: `rspec spec/helpers/user_model_detector_spec.rb` → 0 failures on MariaDB 10.11 and MySQL 8.0

## Red runs found after the rc.2 cut (2026-12-08)
Added with the maintainer's yes, under the rule that a failing test stops everything: main's Tests had failed
on `2503faf0` (Rails 7.2) and on `8ccdc73b` (mysql), and nobody had read either run.

- [x] **T56** The checkout-bound specs check the bound, not 50 ms of wall time → REQ-89
  - Files: spec/integration/host_conditions_spec.rb, spec/services/capture_write_guard_spec.rb
  - Test: those two files: each of the ten examples that timed a bounded wait checks the timeout Rails'
    `acquire_connection` received, a wait no shorter than it, and one shorter than halfway to the wait it
    replaces; both files pass on the efficiency cores and fail with the bound taken out of `CheckoutBudget`.
  - After: T30, T33, T43, T45
  - Done when: both files → 0 failures under `taskpolicy -c background`, and the full suite → 0 failures on
    SQLite, PostgreSQL 16 and MySQL 8.4
- [x] **T57** A transactional example that leaves RED rows committed fails → REQ-90
  - Files: spec/support/committed_rows_guard.rb, spec/support/database_cleaner.rb,
    spec/integration/committed_rows_guard_spec.rb
  - Test: spec/integration/committed_rows_guard_spec.rb: the guard names a table holding a committed row, and
    none once it is deleted; a rolled-back example passes; one that starts with another's rows fails and the
    rows go; on MySQL, DDL inside a transactional example (as the rename at `failure_log_privacy_spec.rb:82`
    was at `8ccdc73b`) fails it, and one that also fails on its own reports the leak with that failure as its
    cause; an ordinary example runs inside the guard.
  - After: none
  - Done when: the full suite → 0 failures on SQLite, PostgreSQL 16 and MySQL 8.4 with the guard on
- [x] **T58** The release workflow's publish job passes once the gem is out → REQ-91, REQ-92
  - Files: .github/workflows/release.yml, spec/ci/workflows_spec.rb
  - Test: spec/ci/workflows_spec.rb: `rubygems/release-gem` is pinned at v1.4.2 or later, which waits without
    `rubygems-await`; the publish job installs its bundle in `vendor/bundle` and leaves attestations on.
    REQ-92 is checked on RubyGems after the next release.
  - After: T51
  - Done when: #380 is merged with its own yes, and the next release's publish job passes with an attestation,
    or the maintainer is told why it can't have one. Due before 1.0.0.
  - Amended 2026-12-09, for the maintainer to confirm: the task pins release-gem v1.5.0 itself, the line #380
    also changes, so its test passes without waiting on #380; #380 keeps its own yes for setup-ruby. The
    attestation's cause and fix are in design.md ("The publish job's bundle stays out of Ruby's gem directory").
  - Done 2027-01-01: 1.0.0-rc.3's publish job passed (run 53141128516, smoke test too), and RubyGems lists one
    sigstore bundle for 1.0.0.pre.rc.3 (none for rc.2). Dependabot closed #380 unmerged ("updatable in another way").
- [x] **T59** REQ-46's end-to-end example holds in a checkout of any name → REQ-46
  - Files: spec/services/local_variable_capturer_spec.rb, spec/dummy/app/ruby/local_capture_fixture.rb
  - Test: spec/services/local_variable_capturer_spec.rb: the example that captures a raise in a root whose path
    contains `rails_error_dashboard` makes that root in a temporary folder, from the dummy app's fixture,
    instead of asserting it of the checkout; it fails there when `skip_path?` skips a path containing
    `rails_error_dashboard`.
  - After: T26
  - Done when: the file → 0 failures in this repository and in a worktree whose path lacks the name, and the
    full suite → 0 failures
  - Added 2026-12-09 under the No Known Gaps rule, found by a full suite run in a scratch worktree: the
    example asserted `Rails.root` contains `rails_error_dashboard` and failed in any clone or worktree named
    otherwise. CI's checkout path has the name, so CI never saw it. The maintainer is told.

## Found during the rc.2 demo update (2026-12-10)
Added under the No Known Gaps rule; the maintainer is told. Due before 1.0.0.

- [x] **T60** The smoke test's CDN checks match the assets the layout loads → REQ-93
  - Files: bin/smoke-test, spec/ci/smoke_test_spec.rb
  - Test: spec/ci/smoke_test_spec.rb: `bin/smoke-test` run against a local server serving fixture pages
    passes on a page with the layout's jsDelivr tags for the Bootstrap JS bundle, Bootstrap Icons and
    Chart.js, and fails on a page that only mentions `bootstrap` and `chart.js` in text or inline script;
    the check names are the assets'. Package and file only, not the version: the smoke test runs from main
    against a demo on the published gem.
  - After: none
  - Done when: the spec → 0 failures, and a dispatched `smoke-test-demo.yml` passes against the live demo
    Done 2026-12-24: #399 merged as `1111de1d`, and the dispatched run 51637643815 passed 16 of 16 against
    the live demo, with "Bootstrap JS bundle referenced", "Bootstrap Icons referenced" and "Chart.js referenced".
- [x] **T61** A failing smoke-test check doesn't hide the checks after it → REQ-94
  - Files: bin/smoke-test, spec/ci/smoke_test_spec.rb
  - Test: spec/ci/smoke_test_spec.rb: against the same local server, a page missing only the Bootstrap JS
    tag fails that check, passes the two asset checks after it, prints "Total Tests: 16" and "Failed: 1",
    exits non-zero and leaves the folder the summary names; a run where every check passes leaves no folder.
  - After: T60
  - Done when: the spec → 0 failures, and the same dispatched `smoke-test-demo.yml` run as T60's passes
    Done 2026-12-24: run 51637643815, as T60.
  - Added 2026-12-11 under the No Known Gaps rule, found while building T60; the maintainer is told.
- [x] **T62** REQ-50's chaos phase cites it the way every other test does → REQ-50
  - Files: test/pre_release/chaos/phase_q_host_conditions.rb
  - Test: `git grep -F "hardening-1-0-rc2/REQ-50"` finds `phase_q_host_conditions.rb`; its header says
    `(hardening-1-0-rc2, REQ-50)`, which a search for `<feature>/REQ-N` (spec-check, the reviewer) misses.
  - After: none
  - Done when: that grep finds the file and `bin/pre-release-test full_host_conditions` passes
  - Added 2026-12-11 under the No Known Gaps rule, found by the shipkit reviewer on T60's branch; outside
    that branch's area, so a task due before the next release. The maintainer is told.
    Done 2026-12-26, with the maintainer's yes: the header reads `(hardening-1-0-rc2/REQ-50)`, the grep
    finds the file, and `bin/pre-release-test full_host_conditions` passes (23 assertions).

## Query loops (rc.3, from discussion #402, 2026-12-24)
**Confirmed by the maintainer on 2026-12-24**, with Prosopite as a development and test gem and the three
behaviours T65, T74 and T77 name. Three pull requests, each merged before the next
branch starts from main: PR 14 (T63-T71, the dashboard pages and their spec), PR 15 (T72-T78, jobs, flushes
and batch actions), PR 16 (T79-T81, the capture path, host defaults, the guide). The decision and the
measurements are in design.md; the probes and their results are in `tasks/scratch/query-loops/`.

Rules for these tasks, on top of the ones above:
- A rewritten query keeps its return shape, and its existing examples pass unedited. A task that would
  change a figure stops and asks first.
- Each task shows its new example failing on today's code, then several deliberate breaks after the fix.
- "The page spec" is `spec/requests/dashboard_query_growth_spec.rb`; "the batch spec" is
  `spec/integration/batch_query_growth_spec.rb`. Both count every statement, catalog queries included and
  query-cache hits excluded, at two data sizes, and run Prosopite's assertion around the one operation.
- Before each pull request opens, the Prosopite and Bullet probes in `tasks/scratch/query-loops/` are run
  again by hand in a scratch worktree, and the pull request records their output.

- [x] **T63** The page spec exists, and holds the 17 pages that are flat today → REQ-95, REQ-96
  - Files: Gemfile, spec/support/query_growth.rb, spec/support/dashboard_seed.rb,
    spec/requests/dashboard_query_growth_spec.rb
  - Test: spec/requests/dashboard_query_growth_spec.rb: with every page's feature flag on and a seed of N
    error types on N platforms, N app versions, git SHAs, users, comments and cascades, two or more
    applications listed, and N rows in every side table, each of Settings, Health, Releases, Storms,
    Diagnostic Dumps and the twelve summary pages answers 200, runs the same number of statements at N=2
    and N=5, and gives Prosopite nothing to report. The seed's own row counts differ between the two
    sizes, checked, so equal counts can't come from an empty page.
    Breaks: a count per row added to one summary query; a query inside a view loop; a seed that stops
    growing.
  - After: none
  - Done when: `rspec spec/requests/dashboard_query_growth_spec.rb` → 0 failures on SQLite, PostgreSQL
    and MySQL, and `prosopite` is in the Gemfile's development and test group only
    Done 2026-12-24 (`f0cc9762`): 18 examples on the three databases, six breaks caught. The spec also
    requires a larger page at the larger size, which is what catches a page whose flag is off.
- [x] **T64** `EventVolume` groups by two columns, and by day with a column → REQ-95
  - Files: lib/rails_error_dashboard/queries/event_volume.rb, spec/queries/event_volume_grouped_spec.rb
  - Test: spec/queries/event_volume_grouped_spec.rb: on a fixture that holds all three kinds of event
    (occurrence rows, buckets, an untracked remainder) on three platforms:
    - the two-column breakdown equals what `by_group_attribute` gives per platform scope today, for
      (platform, error_type) and (platform, id);
    - the day-and-column breakdown equals `by_day` per platform scope, in UTC, in Asia/Kolkata and across
      a DST change;
    - each new call runs the same statements with 2 and with 6 platforms, and one `EventVolume` asks the
      catalog about `event_counts` once at most.
  - After: T63
  - Done when: the spec → 0 failures on SQLite, PostgreSQL and MySQL; `rspec spec/queries` → 0 failures
    Done 2026-12-24 (`3ea336bf`): `by_group_attributes` and `by_day_and_attribute`, eight breaks caught.
- [x] **T65** Platform Comparison asks once for all platforms → REQ-95, REQ-96
  - Files: lib/rails_error_dashboard/queries/platform_comparison.rb,
    spec/requests/dashboard_query_growth_spec.rb, spec/lib/rails_error_dashboard/queries/platform_comparison_spec.rb
  - Test: the page spec gains Platform Comparison and fails on today's code (50 → 113 statements).
    platform_comparison_spec.rb: `resolution_time_by_platform` and `platform_stability_scores` each query
    once however often the page reads them.
    **To confirm before the code:** `resolution_time_by_platform` rounds each row to two decimals and then
    averages. One grouped `AVG` (the expression REQ-44 chose for MTTR) rounds once, so a figure's last
    decimal can move. The other way keeps every figure and loads two timestamps per resolved group.
    Confirmed 2026-12-24: the grouped average.
  - After: T64
  - Done when: the page spec and `rspec spec/lib/rails_error_dashboard/queries/platform_comparison_spec.rb
    spec/requests/platform_health_cards_spec.rb spec/requests/platform_not_rated_spec.rb` → 0 failures
    Done 2026-12-25 (`f3af5845`): 61 and 139 statements before, the same at both sizes after; nine breaks
    caught. On the seed four resolution times move by 0.01 and nothing else the class returns changes.
    `platform_stability_scores` has no memo of its own: what it reads is memoized, so reading it again
    runs no query.
- [x] **T66** Correlation asks once for all versions, SHAs, platforms and users → REQ-95, REQ-96
  - Files: lib/rails_error_dashboard/queries/error_correlation.rb,
    app/controllers/rails_error_dashboard/errors_controller.rb, spec/requests/dashboard_query_growth_spec.rb,
    spec/lib/rails_error_dashboard/queries/error_correlation_spec.rb
  - Test: the page spec gains Correlation and Overview (the root route too) and fails on today's code
    (41 → 80, 77 → 138). error_correlation_spec.rb:
    - `errors_by_version` and `errors_by_git_sha` return today's hashes for three versions on two
      platforms;
    - `problematic_releases` after `errors_by_version` runs nothing more;
    - with `config.user_model` set, `multi_error_users` runs one query on the host's user table, for no
      more users than the page shows, and still returns "User #id" for a user that is gone.
  - After: T65
    A file overlap only (the page spec, and `platform_specific_errors` uses T64's breakdown).
  - Done when: the page spec and `rspec spec/lib/rails_error_dashboard/queries/error_correlation_spec.rb
    spec/queries/correlation_recurring_event_volume_spec.rb` → 0 failures
    Done 2026-12-25 (`56e89523`): 43 and 82 statements before on Correlation, 67 and 79 on Overview; flat
    after. `multi_error_users` takes `emails_for:` and Queries::UserEmails looks the users up in one query.
    A version's platforms and a SHA's versions are now sorted without regard to case. They came out in the
    database's scan order, which changed when the queries became one. Confirmed 2026-12-25.
- [x] **T67** Analytics asks once for its top types and users → REQ-95, REQ-96
  - Files: lib/rails_error_dashboard/queries/analytics_stats.rb,
    lib/rails_error_dashboard/queries/recurring_issues.rb, spec/requests/dashboard_query_growth_spec.rb,
    spec/queries/analytics_page_counting_spec.rb
  - Test: the page spec gains Analytics, with the analytics cache cold, and fails on today's code
    (64 → 79). `pattern_insights`, `cyclical_patterns` and `top_affected_users` return today's values for
    five types on two platforms; the by-type, by-day, total and resolved figures are each computed once a
    request.
  - After: T66
  - Done when: the page spec and `rspec spec/queries` → 0 failures
    Done 2026-12-25 (`06a448c2`): 64 and 79 statements before, 43 at both sizes after.
    When two platforms have as many groups of a type, the pattern insight reads the one that sorts first.
    It was whichever the database returned first. Confirmed 2026-12-25.
- [x] **T68** User Impact and the digest read their sample rows in one query → REQ-95, REQ-96, REQ-98
  - Files: lib/rails_error_dashboard/queries/user_impact_summary.rb,
    lib/rails_error_dashboard/services/digest_builder.rb, spec/requests/dashboard_query_growth_spec.rb,
    spec/queries/user_impact_summary_spec.rb, spec/services/digest_builder_spec.rb
  - Test: the page spec gains User Impact and fails on today's code (14 → 20). Each entry's sample row is
    the one today's code picks, ties included, on SQLite, PostgreSQL, MySQL 8.0 and MariaDB. The digest
    runs the same statements with 3 and with 9 error types, and counts its current period once.
  - After: T63
  - Done when: the page spec and the two specs → 0 failures on every database row in CI
    Done 2026-12-25 (`8a9c552b`): Queries::LatestGroupByType, a join on each type's latest instant (no
    window function). Run here on SQLite, PostgreSQL 19 and MySQL; MySQL 8.0 and MariaDB run in CI.
- [x] **T69** The error list and the error page load each thing once → REQ-95, REQ-96
  - Files: lib/rails_error_dashboard/queries/errors_list.rb,
    lib/rails_error_dashboard/queries/critical_alerts.rb, lib/rails_error_dashboard/queries/baseline_stats.rb,
    app/models/rails_error_dashboard/error_log.rb, app/controllers/rails_error_dashboard/errors_controller.rb,
    app/views/rails_error_dashboard/errors/ (index, _discussion, _timeline, _similar_errors, _error_cascades,
    overview), spec/requests/dashboard_query_growth_spec.rb
  - Test: the page spec gains the error list (plain, searched, and filtered to one application) and the
    error page (plain and with `?occurrence=`). On today's code Prosopite reports the list, where
    `_error_row` loads `application` per row. On the error page: statements against `cascade_patterns` are
    the ones `ErrorCascades` runs alone, `error_comments` is read once with 2 and with 5 comments, the
    three baselines once, and the related errors once.
    `ErrorsList` preloads `user`, which the list never reads: the task removes that preload only if no
    other reader of `ErrorsList` uses it.
  - After: T63
  - Done when: the page spec and `rspec spec/requests` → 0 failures
    Done 2026-12-25 (`6442d8a0`, corrected by `749f8b00`): comments 3 statements to 1, cascade patterns 4
    to 2, related errors, the list's page and the critical alerts loaded before the view. The first commit
    preloaded `application` for every list; the Bullet probe reported that as unused on a list with no
    Application column, so the second ties the preload to the column. `ErrorsList` no longer preloads the
    user. Left as they are, each one statement asking a different question whatever the data (measured in
    tasks/scratch/query-loops/list-and-show.txt): the three baseline reads, which the query cache already
    serves the second time; the error looked up again by `SimilarErrors` and `CoOccurringErrors`; the two
    reads of occurrence timestamps. So `baseline_stats.rb`, `error_log.rb`, `critical_alerts.rb` and the
    `_timeline`, `_similar_errors`, `_error_cascades` and `overview` views in Files were not changed.
- [x] **T70** A comment created through its error doesn't load the error again → REQ-100
  - Files: app/models/rails_error_dashboard/error_log.rb, spec/models/error_log_comments_inverse_spec.rb
  - Test: `error.comments.create!` runs no SELECT on `error_logs`, and neither do `MuteError`,
    `SnoozeError`, `UpdateErrorStatus`, `AddErrorComment` or a `BatchMuteErrors` of five errors with a
    reason, beyond the load of the errors themselves. Fails on today's code with one SELECT per comment.
  - After: none
  - Done when: the spec → 0 failures on the Rails 7.2, 8.0 and 8.1 rows
    Done 2026-12-25 (`7fc5e964`) on Rails 8.1 and three databases; the 7.2 and 8.0 rows run in CI.
- [x] **T71** Every GET route is in the page spec → REQ-97
  - Files: spec/requests/dashboard_query_growth_spec.rb
  - Test: the spec reads `RailsErrorDashboard::Engine.routes` and fails, naming the route, for a GET route
    it doesn't request. The live-updates stream is requested with its token and read to its first event.
    Break: a GET route drawn in the example fails it.
  - After: T65, T66, T67, T68, T69
  - Done when: the spec → 0 failures, and `spec-check` finds a test for REQ-95, REQ-96 and REQ-97
    Done 2026-12-25 (`22ad7f67`): all 26 GET routes. `live_streams` is not an event stream: it answers the
    list's token renewal with JSON, so it is requested like any page. `spec-check` has not run (no shipkit
    in the session that did this).

- [x] **T72** One catalog check a batch, and occurrence retention writes its buckets a batch at a time → REQ-98
  - Files: app/models/rails_error_dashboard/event_count.rb, app/jobs/rails_error_dashboard/retention_cleanup_job.rb,
    lib/rails_error_dashboard/commands/flush_storm_counts.rb, spec/integration/batch_query_growth_spec.rb,
    spec/jobs/retention_cleanup_occurrences_spec.rb
  - Test: spec/integration/batch_query_growth_spec.rb, new: retention of occurrences in 3 and in 9 (group,
    bucket) pairs runs the same SELECT and catalog statements. `EventCount.table_exists?` still raises on
    a transient failure and still answers false for a table that isn't there; `accumulate` keeps its three
    results; a batch that fails still writes nothing.
  - After: none
  - Done when: the batch spec and `rspec spec/jobs spec/models` → 0 failures on SQLite, PostgreSQL and MySQL
    Done 2026-12-25 (`d4e9a135`): one catalog query a retention pass and a storm flush, where there was one a
    bucket (3 and 9 for 3 and 9 pairs). The writes stay one a bucket, not a batch at a time as the title
    says: the UPDATE that adds is atomic and the INSERT it falls back to has its own savepoint, which
    event_count.rb explains, and REQ-98 asks only that the lookups don't grow.
- [x] **T73** Baselines are calculated a period at a time, not a pair at a time → REQ-98
  - Files: lib/rails_error_dashboard/services/baseline_calculator.rb,
    lib/rails_error_dashboard/commands/upsert_baseline.rb, spec/integration/batch_query_growth_spec.rb,
    spec/services/baseline_calculator_spec.rb
  - Test: the batch spec: `calculate_all_baselines` runs the same SELECT and catalog statements for 3 and
    for 9 (error type, platform) pairs (today +7 and +4.5 a pair). The stored rows equal today's on a
    fixture with quiet buckets, a pair found in only one source, a week start and a time zone.
    Found by the audit, checked first: a group with no platform. If it stops the run today, the task fixes
    it and says so.
    Done 2026-12-25 (`69da7b7a`). It did stop the run: `Platform can't be blank`, and every pair after it
    got no baseline that day. Such a group now gets none and the run carries on. The maintainer is told.
  - After: T72
  - Done when: the batch spec and `rspec spec/services/baseline_calculator_spec.rb spec/queries/baseline_stats_spec.rb`
    → 0 failures
- [x] **T74** Cascades are detected with one read a table → REQ-98
  - Files: lib/rails_error_dashboard/services/cascade_detector.rb,
    lib/rails_error_dashboard/commands/upsert_cascade_pattern.rb,
    lib/rails_error_dashboard/commands/increment_cascade_detection.rb,
    lib/rails_error_dashboard/commands/calculate_cascade_probability.rb,
    spec/integration/batch_query_growth_spec.rb, spec/services/cascade_detector_spec.rb
  - Test: the batch spec: detection runs the same SELECTs for 3 and for 36 pairs (today 4 a pair), and one
    write a pair. Frequency, delay and probability equal today's for new and for known pairs.
    **To confirm:** a known pair's frequency goes up by one a run, whatever the count detected; a new pair
    stores the count. The task keeps both as they are.
    Confirmed 2026-12-24: kept as they are.
  - After: none
  - Done when: the batch spec and `rspec spec/services/cascade_detector_spec.rb spec/commands` → 0 failures
    Done 2026-12-25 (`a868223d`): three reads for every pair of a run, one write a pair.
- [x] **T75** The tracker flushes add in the database and look nothing up a key at a time → REQ-98, REQ-101
  - Files: lib/rails_error_dashboard/commands/flush_missing_translations.rb,
    lib/rails_error_dashboard/commands/flush_rack_attack_events.rb,
    lib/rails_error_dashboard/commands/flush_swallowed_exceptions.rb, the three trackers under
    lib/rails_error_dashboard/services/, spec/integration/batch_query_growth_spec.rb,
    spec/commands/flush_counter_race_spec.rb
  - Test: the batch spec: each flush runs the same SELECTs for 3 and for 9 keys (today 1 a key, 2 for
    swallowed exceptions), and `flush_all_threads!` looks the application up once for four threads.
    spec/commands/flush_counter_race_spec.rb: a second flush of the same key that lands between the
    first's read and its write: the stored count is the sum, for Rack::Attack events and for swallowed
    exceptions (today the second is lost); buffer keys that differ only in fields outside the row's
    identity land in one row; a key that differs only by case on MySQL.
  - After: none
  - Done when: both specs and `rspec spec/integration/rack_attack_persistence_spec.rb
    spec/integration/missing_translation_persistence_spec.rb` → 0 failures on SQLite, PostgreSQL and MySQL
    Done 2026-12-26 (`12bd95e6`): `Commands::CounterRows`. The lost counts reproduced on the old code: 5 + 3
    + 2 stored 7, and 3 + 2 stored 3. One read a flush remains, to add to a row by its id: a NULL in the
    unique index lets a key have two rows, and adding by the key's columns would add to both.
    One existing example was changed, for the maintainer to see: flush_missing_translations_spec.rb's
    "retries once as an update when another writer created the row first" wrapped `find_by`, the per-key
    read this task removes. It makes the other writer's row appear at the flush's first read now, and
    asserts the same outcome.
    Missed at the time, repaired in `10c5214a`: three more existing examples stubbed
    `find_or_initialize_by`, which this task stopped calling, and passed without their failure ever
    happening (two in flush_swallowed_exceptions_spec.rb, one in rack_attack_tracker_spec.rb).
- [x] **T76** The storm flush reads its candidate groups once → REQ-98
  - Files: lib/rails_error_dashboard/commands/flush_storm_counts.rb,
    spec/integration/batch_query_growth_spec.rb, spec/commands/flush_storm_counts_spec.rb
  - Test: the batch spec: a flush of 3 and of 9 new fingerprints, and of 3 and of 9 known ones, runs the
    same SELECTs apart from the locked re-read of a resolved group. The target chosen is today's on a
    fixture with a v2 and a v1 identity, an exact and an empty environment, and two `last_seen_at`; two
    entries that share an identity in one batch land in one group; a created group doesn't load its
    application to validate it.
  - After: T72
  - Done when: the batch spec, `rspec spec/commands` and `bin/pre-release-test all` → 0 failures; a
    capture-path task, so `bin/benchmark`'s storm-check median is recorded against rc.2's
    Done 2026-12-26: three reads a flush (wont_fix, open and resolved groups holding any hash of the batch)
    where there were three an entry, and four for a new fingerprint, which also loaded its application to
    validate. The examples are in spec/commands/flush_storm_counts_targets_spec.rb, a new file, not in
    flush_storm_counts_spec.rb.
    The batch's read is as old as the flush is long, so the UPDATE that adds repeats what the read saw of
    the row, and an entry whose group was resolved, taken back or deleted meanwhile is looked up on its
    own, as before. A resolved group that comes back is still read twice on its own (under the lock, and
    again after the count is added): REQ-98's exception, pinned by an example.
    One existing example was changed, for the maintainer to see: storm_batch_idempotency_spec.rb's "keeps
    no claim when one entry hits a transient store failure" failed the second call of
    `ErrorLog.unresolved`, the per-entry lookup this task removes. It fails the second bucket write now
    and asserts the same outcome.
    Missed at the time, repaired in `10c5214a`: flush_storm_counts_concurrency_spec.rb's INSERT race
    stubbed the per-entry lookups and `ErrorLog.create!`; the batch's read found the row first and the
    race was never run. The command calls `create!` again (block form), and the race also has an example
    with nothing stubbed.
    `bin/benchmark`, 2026-12-26: storm check 3.39 µs calm, 4.83 µs shedding, 4.67 µs with the breaker open
    (rc.2's changelog: 3.39 and 4.57). As expected: the task changes the flush, which runs in a job, not
    the check.
- [x] **T77** The crash import and the batch actions load what they share once → REQ-98
  - Files: lib/rails_error_dashboard/services/crash_capture.rb,
    lib/rails_error_dashboard/commands/batch_resolve_errors.rb,
    lib/rails_error_dashboard/commands/batch_mute_errors.rb,
    lib/rails_error_dashboard/commands/batch_unmute_errors.rb, spec/integration/batch_query_growth_spec.rb
  - Test: the batch spec: an import of 3 and of 9 crash files resolves the application once; batch
    resolve, mute and unmute of 3 and of 9 errors run the same SELECTs, with live updates on and two
    applications. The per-row transaction and the per-row result stay.
    **To confirm:** `batch_action` takes any number of ids; the page sends at most 100. A cap is a change
    in behaviour, so this task doesn't add one.
    Confirmed 2026-12-24: no cap in this work.
  - After: T70
  - Done when: the batch spec and `rspec spec/commands spec/services` → 0 failures
    Done 2026-12-26 (`7fec72fb`). What grew in a batch action was the broadcast of each updated row: with
    more than one application its row has an Application cell, and each broadcast read its application.
    `ErrorBroadcaster.rows_for_broadcast` loads them for the batch in one query, and only when a row will
    go out with that cell (not with live updates off, in a storm, or with one application). The reload of
    the error for a mute comment (REQ-100) was already gone with T69's `inverse_of`.
    The crash import's three group lookups a file are the capture path's (kept, REQ-99), and the
    application read that validates a new group is T79's.
- [x] **T78** The rake tasks that walk rows write a group of rows at a time → REQ-98
  - Files: lib/tasks/error_dashboard.rake, lib/rails_error_dashboard/commands/backfill_environments.rb,
    spec/lib/rails_error_dashboard/rake_query_growth_spec.rb
  - Test: `digest_session_ids` over 3 and 9 occurrences of two sessions runs the same number of UPDATEs;
    `BackfillEnvironments` writes one UPDATE an environment, and falls back to a row at a time when the
    group hits the unique index; `app_stats` counts an application's errors once.
  - After: none
  - Done when: the spec and `rspec spec/lib spec/commands` → 0 failures
    Done 2026-12-26 (`13b7905b`). Also `backfill_application`, which this task didn't list: it wrote one
    UPDATE a row (found by reading every loop in the rake files; it can only find rows on a database
    between the two migrations that added `application_id` and made it NOT NULL).
    **Bug found and fixed:** `backfill_application` raised FloatDomainError at its summary, after writing
    every row, when the backfill took under 5 ms (a rate of Infinity can't be rounded). The maintainer is
    told.
    Read and left: `ScrubInvalidEncoding` (each row gets its own values) and `BackfillResolvedAt` (already
    a batch at a time).

- [x] **T79** A capture validates against the rows it holds → REQ-99
  - Files: lib/rails_error_dashboard/commands/find_or_increment_error.rb,
    lib/rails_error_dashboard/commands/log_error.rb,
    lib/rails_error_dashboard/commands/record_occurrence_context.rb,
    spec/integration/capture_query_budget_spec.rb
  - Test: spec/integration/capture_query_budget_spec.rb: a new error runs exactly 4 SELECTs (5 with a user
    id), a recurrence exactly 3 (today 5 and 3); with a context feature on, storing the context loads
    neither the occurrence nor the error again. The cached-id check and the three locked lookups are
    there, with their reasons.
  - After: T76
    A file overlap only (`find_or_increment_error.rb`).
  - Done when: the spec, `rspec spec/commands` and `bin/pre-release-test all` → 0 failures; a capture-path
    task, so `bin/benchmark`'s capture median is recorded against rc.2's
    Done 2026-12-26 (`3e40d270`): a new error 4 SELECTs (5 with a user id), a recurrence 3, and a context
    one read where it took three. The application travels to the grouping command as `_application`, and
    the crash import passes its own. Both rows are still inserted with `create!` (block form): the first
    version used `new` and `save!`, and ten existing examples that stub `create!` failed.
    `bin/benchmark`, medians before (`ae6ace8b`, the capture path as in rc.2) and after: sync capture
    1.19 ms and 0.93 ms, async 108 µs and 98 µs; the storm check, untouched, read 3.39 and 3.11 µs in the
    same two runs, so about a tenth of the difference is the machine.
- [x] **T80** The models run the same statements under an older `load_defaults` → REQ-102
  - Files: app/models/rails_error_dashboard/, spec/integration/host_load_defaults_spec.rb
  - Test: measured first, in a subprocess that boots the dummy app with
    `belongs_to_required_validates_foreign_key` true: the SELECTs of a recurring capture and of a batch
    resolve of five errors, against the same under current defaults. If they are equal, REQ-102 is dropped
    with that note and this task closes with no code.
  - After: T79
  - Done when: the spec → 0 failures on the Rails 7.2, 8.0 and 8.1 rows, or the requirement is dropped
    Done 2026-12-26 (`59ad7345`). Measured first, and REQ-102 stands: under the old setting a recurring
    capture read the application twice against once, a batch action once a row against never, a storm
    flush once for each group it reopened. `ErrorLogsRecord.belongs_to` now validates a required parent
    as current defaults do, for every host. Whether an association is required is still Rails' rule
    (`belongs_to_required_by_default` is not overridden).
    Run here on Rails 8.1 only, on SQLite, PostgreSQL and MySQL: the 7.2 and 8.0 rows are CI's to run.
- [x] **T81** The guides say what Prosopite and Bullet see → REQ-103
  - Files: docs/guides/DATABASE_OPTIMIZATION.md and its Jekyll copy, docs/TROUBLESHOOTING.md,
    spec/docs/query_loops_docs_spec.rb
  - Test: spec/docs/query_loops_docs_spec.rb: the guide names each statement RED repeats on purpose, and
    each name is a method that exists; the Prosopite setting it shows (`Prosopite.allow_stack_paths`) is one
    the installed gem has.
  - After: T71, T78, T79
  - Done when: the spec and `rspec spec/docs` → 0 failures
    Done 2026-12-26 (`eab0ecce`). The spec also runs what the guide says: one capture gives Prosopite
    nothing, two from one line give it statements from four of the five allowed files, and the allow list
    silences them. The guide tells a host not to allow `rails_error_dashboard` as a whole: RED's
    middleware is a frame of every request, so that entry would silence Prosopite for the host's own app.
    Bullet was checked by hand on captures, jobs, flushes and batch actions as well as pages: nothing at
    `59ad7345`, and the same probe on main reports the batch actions.

- [x] **T82** An error's user is the host's user, whatever the model is called → REQ-104
  - Files: app/models/rails_error_dashboard/error_logs_record.rb, error_log.rb, error_occurrence.rb,
    lib/rails_error_dashboard/services/slack_payload_builder.rb,
    app/views/rails_error_dashboard/errors/_sidebar_metadata.html.erb,
    spec/integration/host_user_model_spec.rb, spec/fixtures/host_user_model_probe.rb
  - Test: spec/integration/host_user_model_spec.rb boots the dummy app, each time in a process of its own,
    as a host whose user model is named in `config.user_model` and is not called User, as one with a
    `::User` and the setting unset, and as one whose setting names a class that isn't there: `user` is
    that host's row, that host's row, and nil. In process: the Slack payload for an error with a user id
    is built in a host with no user model (today NoMethodError) and reads "User #id"; a user model with
    no `email` gives no e-mail and raises nothing; the error page shows the id.
    Agreed 2026-12-26 ("yes to all", item 4).
  - After: T80
    A file overlap only (`error_logs_record.rb`).
  - Done when: the spec, `rspec spec/models spec/lib spec/requests` → 0 failures on SQLite, PostgreSQL and
    MySQL
    Done 2026-12-26 (`aec643d4`). The Slack alert's NoMethodError was reproduced first, in the dummy app.
    `ErrorLog#user_email` is new, and the only way the Slack payload and the error page read an e-mail.
    Not changed, and still the maintainer's to decide: `Queries::UserEmails` reads `config.user_model`
    only, so the pages that list users show no e-mails in a host that left the setting unset.
    Found beside it and left: `ErrorLog#user_impact_percentage` and `#estimate_total_users` are private
    and nothing calls them.
    T80's list of every `belongs_to` walked `descendants` and failed under one seed once this task's spec
    made subclasses; it takes RED's own models only now.
- [x] **T83** The pages that list users read e-mails from the model an error's user is a row of → REQ-104
  - Files: lib/rails_error_dashboard/queries/user_emails.rb, app/models/rails_error_dashboard/error_log.rb,
    spec/queries/user_emails_spec.rb, docs/guides/CONFIGURATION.md and its Jekyll copy
  - Test: spec/queries/user_emails_spec.rb: with the setting unset and a `::User`, the lists show that
    user's e-mail (today "User #7"); the setting wins where the host has both; a class given for the
    setting, a missing class, a class that can't be asked for rows and a model that raises all label by
    id and raise nothing; no users, no lookup.
    Agreed 2026-12-26 ("yes to all", items 2 and 3).
  - After: T82
  - Done when: the spec and `rspec spec/queries spec/lib spec/requests` → 0 failures on SQLite, PostgreSQL
    and MySQL
    Done 2026-12-26. `Queries::UserEmails` had no spec of its own; it has one now. With it, as agreed,
    `ErrorLog#user_impact_percentage` and `#estimate_total_users` are removed: private, and nothing called
    them.

- [x] **T84** The chaos tests wait for their server, not for eight seconds → REQ-105
  - Files: bin/pre-release-test, spec/integration/chaos_server_wait_spec.rb
  - Test: the spec takes `wait_for_server` out of the script and runs it: it returns once a server that
    is slow to boot answers, gives up at once when the server's process has exited, and gives up at its
    deadline when a live server never answers; both servers the harness starts go through it; the
    default deadline is at least 120 seconds.
  - After: none
  - Done when: the spec and `bin/pre-release-test all` → 0 failures
    Done 2026-12-27. Six deliberate breaks, all caught. `bin/pre-release-test all`: 7 apps, 1,742
    assertions, 0 failed, where the run before it, on the release head, had failed one app at the fixed
    wait. Other fixed waits in the chaos phases were not looked for: the one that failed is fixed.

- [x] **T85** The wait for a server never gives up before its deadline → REQ-105
  - Files: bin/pre-release-test, spec/integration/chaos_server_wait_spec.rb
  - Test: the deadline example requires at least the deadline (2 seconds), where it allowed 1.5.
    `wait_for_server` compared bash's `SECONDS`, which counts whole seconds, with `-ge`, so it gave up as
    much as a second early: a 2-second deadline ended after 1.6 seconds every time on bash 5.3, and after
    1.1 seconds in the full suite on rc.3's release head (`aef612e6`), which failed it. Found under the No
    Known Gaps rule, 2026-12-27.
  - After: T84
  - Done when: the spec under several seeds, the full suite and `bin/pre-release-test all` → 0 failures,
    and the stricter example fails on `-ge`
    Done 2026-12-27. On `-ge` the example failed (1.61 seconds); on `-gt` it passed under seeds 1 to 4.
    Full suite: 8,101 examples, 0 failures, 29 pending. `bin/with-ruby bin/pre-release-test all`: 7
    apps, 1,742 assertions, 0 failed. Run it through `bin/with-ruby`, as lefthook does: the apps are
    built in /tmp, where mise uses the global Ruby, and a global Ruby without rails fails `rails new`.

- [x] **T86** The chaos tests run under the pinned Ruby however they are started → REQ-105
  - Files: bin/pre-release-test, spec/integration/chaos_pinned_ruby_spec.rb
  - Test: the spec starts the script from an empty directory with a `ruby` that reports a version the
    repo doesn't pin and a `mise` that records its calls: the script starts itself again once, through
    `mise exec`, from the gem's directory, and not at all when it is already under `bin/with-ruby`.
    On 2026-12-27 the machine's global Ruby became 4.1.0, with no rails gem, and a plain
    `bin/pre-release-test all` failed at `rails new` in every app before any test ran; lefthook passed
    because it goes through `bin/with-ruby`. Agreed 2026-12-27 ("yes to all").
  - After: T85
  - Done when: the spec under several seeds, the full suite and a plain `bin/pre-release-test all` under
    the global Ruby → 0 failures; deliberate breaks caught
    Done 2026-12-27. Before the change the spec failed (mise never called); after it, 0 failures under
    seeds 1 to 3. Two breaks caught: no `cd` to the gem's directory, and starting again without `$BASH`
    (macOS's bash 3.2 can't parse the script). Full suite: 8,103 examples, 0 failures, 29 pending. A
    plain `bin/pre-release-test all` under the global Ruby 4.1.0: 7 apps, 1,742 assertions, 0 failed.

- [x] **T87** The chaos tests stop where `rails new` fails, with its error → REQ-105
  - Files: bin/pre-release-test, a spec beside spec/integration/chaos_pinned_ruby_spec.rb
  - Test: with a `rails` that fails, `create_app` stops the app at once, prints what `rails new` printed,
    and the run fails; nothing reports "App created". Today nothing checks the subshell's status and
    `| tail -1` keeps one line, so on 2026-12-27 every app carried on, printed "✓ App created" and
    failed later at the db:migrate guard. The run was red, so nothing passed falsely, but the message
    named the wrong step. Agreed 2026-12-27 ("yes to all"), after rc.3; due before 1.0.0.
  - After: T86
  - Done when: the spec and `bin/pre-release-test all` → 0 failures; deliberate breaks caught

    Done 2026-12-29 (`bf0ef89b`): create_app checks rails new and bundle install; the run then ran `all`, 1,742 assertions.
- [x] **T88** The token expiry example issues at a pinned second → REQ-106
  - Files: spec/services/live_stream_token_spec.rb
  - Test: issue at a fixed instant, verify one second before the lifetime ends (accepted) and at the
    exact second it ends (rejected), with `travel_to` from the issue instant. The old example issued on
    the real clock and failed on main when the second turned before its first `travel` (run
    41114542069); a probe issuing at x.999 s reproduced it.
  - After: T86
  - Done when: the spec alone and under several seeds, and the full suite → 0 failures; the exact-second
    check fails with both expiry guards loosened (the verifier's `expires_at` and the payload's `<`)
    Agreed 2026-12-27 ("yes to all", item 1).
    Done 2026-12-27. Seeds 11, 22, 33, 44 and alone: 0 failures; full suite 8,103 examples, 0 failures.
    Either expiry guard loosened alone changes nothing a caller sees (the other still rejects); both
    loosened fail the exact-second check, which the old example (+1 s) would have missed.

- [x] **T89** The nested-inspect example checks the flag, not the wall clock → REQ-106
  - Files: spec/services/variable_serializer_spec.rb
  - Test: the flag set by any call to the nested object's `inspect` is the check. The 25 ms limit beside
    it failed on a slow runner with the flag unset (run 42094206785), and its message said the inspect
    ran.
  - After: T86
  - Done when: the spec and the full suite → 0 failures; the example fails when `serialize_struct` calls
    the Struct's own `inspect`
    Agreed 2026-12-27 ("yes to all", item 2).
    Done 2026-12-27. The example fails when `serialize_struct` calls `value.inspect`; 0 failures
    otherwise. The other wall-clock assertions outside spec/benchmark were read and kept: the bounded
    waits and `host_conditions_spec.rb:481` follow REQ-89's halfway rule (0.05 s is half the 0.1 s
    bounded wait an immediate enqueue must be told from), the ReDoS guard takes the best of three
    under 50 ms against seconds of backtracking, and the migration and backtrace limits are 5 to 15 s.

- [x] **T90** The throttler's minutes examples record at a pinned second → REQ-106
  - Files: spec/lib/rails_error_dashboard/services/baseline_alert_throttler_spec.rb
  - Test: record at a fixed instant; 45 minutes on reads exactly 45 (it allowed 44 or 45, fitted to the
    fraction `travel` drops), 90 and 119 seconds read 1, and every travel is a block, so a failing
    example leaves no clock moved for the next.
  - After: T86
  - Done when: the spec and the full suite → 0 failures; the examples fail with minutes rounded instead
    of truncated
    Done 2026-12-27. With `.round` the 119-second check fails; 0 failures otherwise. The other relative
    `travel` calls in the suite were read: each has a margin of a minute or more, runs inside a frozen
    clock, or asserts something a later clock only makes truer.

- [x] **T91** Find why Chrome did not start within 30 seconds in the system tests, and fix that → REQ-106
  - Files: to be found (.github/workflows/test.yml, spec/support/capybara.rb)
  - Test: first measure. Record how long Chrome takes to print its websocket URL on every CI system-test
    run, and on which launch of the job, then decide from the figures. `Ferrum::ProcessTimeoutError`
    failed 40005664940 (attempt 1, 2026-10-23), 42090330102 and 42097876566 (main) on 2026-11-05; all
    went green later with nothing changed, and the limit has been 30 s since. Raising the limit again is
    not a fix unless the measurements show the start itself is that slow and why.
  - After: none
  - Done when: the cause is named with evidence from the measurements, the fix addresses it, and the
    system tests pass on CI
    Agreed 2026-12-27 ("yes to all", item 3). Blocks the rc.3 release.
    Done 2026-12-27. Two causes. (1) A cold disk: on 24 fresh ubuntu-latest runners (probe run
    52123363917) reading Chrome's 457 MB took 3.1 to 12.1 s; a cold first start took up to 10.5 s and
    its first page up to 2.9 s; after the read a start took 0.3 to 1.8 s. All three failures were the
    job's first launch. `bin/read-chrome` now reads Chrome in a timed step before the system specs
    (test.yml) and before the pre-publish run (release.yml). (2) `driven_by :cuprite` had registered
    Rails' own driver over RED's since February 2026, so none of capybara.rb's options reached Chrome;
    the driver is `:red_cuprite`, spec/system/browser_options_spec.rb checks its options (it fails on
    main), `process_timeout: 15` and `timeout: 5` are set from the measurements, and
    FERRUM_PROCESS_TIMEOUT is gone. With the real 1400x900 window, nine keyboard examples clicked an
    error row through `find("body").send_keys`; they and the search example press keys on the focused
    element now, and breaking the modifier guard or the / shortcut fails them. System specs 173, 0
    failures under three seeds; full suite 8,104, 0 failures; CI System Tests green, with read-chrome
    reading 456 MB in 7.6 s (run 52125386596).

- [x] **T92** The collision benchmark example runs on MySQL now that MySQL has the unique index
  - Files: spec/benchmark/scenarios_spec.rb
  - Test: `scenarios_spec.rb:188` skips on MySQL because "MySQL has no partial indexes", but #387 gave
    MySQL the unique index. Find whether a reopen can collide on MySQL now: if it can, run the example
    there; if it can't, say why in the skip.
  - After: none
  - Done when: the example passes on MySQL, or its skip names the true reason
    Agreed 2026-12-27 ("yes to all", item 5); due before 1.0.0.

    Done 2026-12-29 (`d17d5b5c`): the reopen collides on MySQL since #387; the example runs there.
- [x] **T93** A failed download of actionlint doesn't turn the audit job red
  - Files: .github/workflows/ci.yml
  - Test: the download retries on a 5xx or a dropped connection, and still fails on a checksum mismatch.
    A 504 (42454763206) and a `curl: (56)` (42471968271) turned `audit` red with nothing wrong in RED.
  - After: none
  - Done when: actionlint passes on the workflow and the audit job is green
    Agreed 2026-12-27 ("yes to all", item 5); due before 1.0.0.

    Done 2026-12-29 (`78223e92`): curl retries; and the changes gates no longer pipe into `grep -q` (a pipefail race, SC2337).
- [ ] **T94** Decide how CI resolves gems, so a gem release can't turn main red unseen
  - Files: .github/workflows/test.yml, .github/workflows/ci.yml, .gitignore
  - Test: `Gemfile.lock` is git-ignored, so every run resolves the newest gems; Cuprite 0.21 turned main
    red with no commit (45803437179). Resolving fresh is how a host gets RED, so it has value. Bring the
    maintainer the options (a committed lock for the main rows plus one row that resolves fresh, or a
    scheduled fresh run), with what each catches, and do the one chosen.
  - After: none
  - Done when: the maintainer has chosen and the change is in, with CI green
    Agreed 2026-12-27 ("yes to all", item 5); due before 1.0.0.

    Chosen 2026-12-29: keep resolving fresh; a scheduled run on main each day → REQ-123.
- [x] **T95** Find every example that fails at some time of day, and fix each → REQ-106
  - Files: to be found
  - Test: run the suite in a process whose clock starts at 00:00:30 UTC, at 00:59:59 UTC and at 23:59:59
    UTC (libfaketime or the like, so the clock still runs and examples' own time travel still works; not
    a global hook, which overrode it before), and fix each example that fails at its cause. #407 fixed
    two that failed in the first hour of the UTC day (51867963890); no search for others was made.
  - After: none
  - Done when: the suite passes at each of those times
    Agreed 2026-12-27 ("yes to all", item 5); due before 1.0.0. Moved before rc.3 2026-12-30 ("yes to
    all"): libfaketime from Homebrew, loaded with DYLD_INSERT_LIBRARIES into mise's Ruby on macOS.
    Done 2026-12-30 on SQLite: 8,413 examples, 0 failures at 00:00:30, 00:59:59 and 2026-12-31 23:59:59 UTC, and at 23:56:30 and 00:56:30 (crossing midnight and 01:00 mid-suite); seeds 9501-9505. Control: with #407's two noon travels removed, 2 failures at 00:00:30 and 23:59:59, 0 at noon. The first run hung on libfaketime (no macOS hook for pthread_cond_timedwait when the faked clock is ahead); a 20-line hook fixed it. PostgreSQL and MySQL: T134. The harness: T135.

- [x] **T96** A stub of a model's columns leaves nothing behind → REQ-107
  - Files: spec/support/column_stubs.rb, spec/integration/column_stub_cleanup_spec.rb, and the eleven spec
    files that stubbed column_names
  - Test: one example loads a record while two columns are hidden; the next, in defined order, loads a
    record with two columns selected and gets exactly those two. Without the cleanup the two hidden
    columns come back, as on main. A third example fails on any raw `receive(:column_names)` under spec/.
  - After: none
  - Done when: the spec, the minimal reproduction from `rspec --bisect`, seeds 63752 and 50647, and the
    full suite → 0 failures; removing the cleanup fails the second example
    Found 2026-12-27 when main went red after #412. The minimal reproduction fails the same way on
    `7f7022b4`, before #412: #412's examples changed the order, not the cause.
    Done 2026-12-27. Without the reset the second example gets the two hidden columns back, as on main;
    with it, 0 failures. Minimal reproduction 2 examples, 0 failures; seeds 63752 and 50647 7,934
    examples, 0 failures; full suite 8,106 examples, 0 failures, 29 pending.

- [x] **T97** A query count hears only the thread it measures → REQ-106
  - Files: spec/support/query_growth.rb, spec/integration/query_growth_threads_spec.rb
  - Test: while a block is measured, another thread reconnects an idle connection of a second pool, as
    Rails 8.1's reaper does every 20 seconds, and runs a statement; the measurement holds only the
    block's own statement. A second example: the block's own statements through another pool still count.
  - After: none
  - Done when: the spec on SQLite and PostgreSQL, every spec that uses QueryGrowth.measure, and the full
    suite on both → 0 failures; without the fix the first example fails on both
    Found 2026-12-28 when main went red after #401: Tests run 52339086414, job "postgresql / Ruby 3.4 /
    Rails 8.1", `dashboard_query_growth_spec.rb` "Error page, one occurrence" ran nine statements more
    at size 2 than at 5, all of them a PostgreSQL connection's setup. The same seed, 13009, passed
    locally on PostgreSQL. Not caused by #401 (webmock is not in that path): a reaper tick landed
    inside one measurement. The subscriber heard every thread; Prosopite, which the count sits beside,
    scans one.
    Done 2026-12-28. Without the fix the first example counts the other thread's statement on SQLite and
    the nine setup statements too on PostgreSQL; with it, 0 failures. The 306 examples that use
    QueryGrowth.measure → 0 failures on both; full suite on SQLite 8,109 examples, 0 failures, 29 pending;
    on PostgreSQL with seed 13009, 7,933 examples, 0 failures, 29 pending.

- [x] **T98** Examples run outside the Rails executor under rspec-rails 8.1 → REQ-108
  - Files: spec/dummy/config/application.rb, spec/integration/example_executor_spec.rb
  - Test: an example finds no executor running and the query cache off, and a request it makes runs inside
    an executor that the request itself started. Both fail under rspec-rails 8.1.1 or later while the dummy
    app leaves `executor_around_test_case` at load_defaults' true.
  - After: none
  - Done when: the spec, the eight examples that failed on #372, and the full suite on SQLite and on
    PostgreSQL → 0 failures under rspec-rails 8.1.2, and #372's CI is green on every row
    Found 2026-12-29 on #372 (head 77b3c075): six examples failed on every Tests row and eight on
    PostgreSQL. Decision "Examples run outside the Rails executor" in design.md.
    Done 2026-12-29. Without the setting both examples fail on SQLite and PostgreSQL (an executor running
    and the query cache on; a second request's first answers from the first one's cache); with it, they
    and the eight that failed on #372 → 66 examples, 0 failures on both. Full suite under rspec-rails
    8.1.2: SQLite 8,111 examples, 0 failures, 29 pending; PostgreSQL 7,935 examples, 0 failures, 29
    pending.

- [x] **T99** The guide names the batched reads and its allow-list silences them → REQ-95, REQ-96, REQ-98, REQ-103
  - Files: docs/guides/DATABASE_OPTIMIZATION.md, spec/docs/query_loops_docs_spec.rb
  - Test: past the batch size (1,001 rows for the pages, 2,000 for a job), each of the eight paged pages
    and retention gives Prosopite a report from its own file, counts every row, and gives nothing once the
    guide's paths are allowed. The table names a method in every file the allow-list matches, and the
    list matches no other file of the gem. The guide no longer says the dashboard or the jobs run the same
    statements whatever the data.
  - After: none
  - Done when: the docs spec on SQLite and PostgreSQL and the full suite on both → 0 failures; removing a
    path from the guide's list fails its example
    Found 2026-12-29 by the pre-release audit (eight pages raise under Prosopite at 1,000 rows on
    PostgreSQL; retention reports past one batch). Agreed 2026-12-29 ("yes to all"): no change to RED's
    code, Prosopite stays a development and test gem (option D).
    Done 2026-12-29. With the old list each of the eight pages and retention was still reported; with the
    guide's 18 paths, nothing. Taking one path out fails two examples. Docs specs 212 examples, 0
    failures; full suite on SQLite 8,114 examples and on PostgreSQL 7,938, 0 failures, 29 pending.

- [x] **T100** The baseline calculation works through error types in slices → REQ-109
  - Files: lib/rails_error_dashboard/services/baseline_calculator.rb, its spec
  - Test: with the slice size made small, the buckets held at once stay within one slice while the number
    of pairs grows, and every baseline equals what one pass over all pairs gives; it fails on main
  - After: none
  - Done when: the spec on SQLite and PostgreSQL, the baseline and query-growth specs, and a 1M-occurrence
    run on PostgreSQL whose peak is far below main's +1,107 MB → 0 failures
    Found 2026-12-29 by the pre-release performance test; agreed the same day ("yes to all", item 1).
    Done 2026-12-29 (`91dd13b2`): 50 error types a time. At 1M occurrences and 3,000 pairs on PostgreSQL,
    peak +1,164 MB before and +57 MB after, the same 9,000 baselines; 7 SELECTs per slice. The guide lists
    the calculator's reads. The memory example failed before (70 buckets held against 20).
- [x] **T101** Storm flushes take their groups in one order, and a failed drain says what it lost → REQ-110
  - Files: lib/rails_error_dashboard/commands/flush_storm_counts.rb,
    lib/rails_error_dashboard/services/storm_protection/gate.rb, their specs
  - Test: two flushes of the same groups in opposite buffer order, run at once on PostgreSQL, both finish
    with every count stored (they deadlock on main); a drain whose flush fails logs the counts it lost
  - After: none
  - Done when: the specs on PostgreSQL and SQLite, the storm and capture specs → 0 failures
    Found 2026-12-29 by the pre-release performance test; agreed the same day ("yes to all", item 2).
    Done 2026-12-29 (`154e0000`): entries sorted by the stored group's hash, then environment. The five
    lock-order cases deadlocked on main (`PG::TRDeadlockDetected`) and pass; a drain that loses counts
    logs how many. Cases read but not reproduced are T108.
- [x] **T102** Releases and co-occurring errors load only the rows they show → REQ-111
  - Files: lib/rails_error_dashboard/queries/release_timeline.rb,
    lib/rails_error_dashboard/queries/co_occurring_errors.rb, their specs
  - Test: each returns what it returns on main, and the ErrorLog records it builds don't grow with the
    groups in the window (Releases) or the frequent neighbours (co-occurring: at most the ones shown)
  - After: none
  - Done when: the specs and the dashboard query-growth spec on SQLite and PostgreSQL → 0 failures
    Found 2026-12-29 by the pre-release performance test; agreed the same day ("yes to all", item 3).
    Done 2026-12-29 (`ae4169bf`, `0f746e90`): Releases at 365 days and 50,000 groups 1,417 ms and +402 MB
    before, 153 ms and +28 MB after; co-occurring with 3,000 neighbours +84 MB before, +9 MB after; same
    answers. Found on the way and fixed (`f9f3d5f8`): a release stored with invalid bytes listed no SHAs.
## Before rc.3 (the pre-release performance test's findings, 2026-12-29)
The maintainer moved T103 to T108 before rc.3 on 2026-12-29 ("fix everything before rc 3") and agreed the
designs ("yes to all"); T109 and T110 are new the same day. Each is test-first: the test fails on main,
passes with the fix, and fails again with the fix deliberately broken, on SQLite and PostgreSQL (MySQL where
the code is adapter-specific). No migration.

T87, T92, T93, T94 and T95 also go in before rc.3 (maintainer, 2026-12-29, "yes to all"), after the
tasks below. T94 waits for the maintainer's choice of how CI resolves gems.

- [x] **T110** Two processes creating one application both get the stored row → REQ-112
  - Files: lib/rails_error_dashboard/commands/find_or_create_application.rb, its spec,
    spec/integration (a concurrency spec on PostgreSQL)
  - Test: two first storm flushes at once on PostgreSQL (two threads, two connections, a barrier before the
    INSERT) both store every count; two first sync captures at once with a second application in the
    database both land under their own application; the lookup inside an outer transaction on MySQL returns
    the other process's row; each fails on main
  - After: none
  - Done when: the specs on SQLite, PostgreSQL and MySQL, the storm and capture specs → 0 failures
    Done 2026-12-29 (`d34f6fd4`): 30 of 30 rounds failed before on PostgreSQL and MySQL, 0 after.
- [x] **T109** The window counts' untracked remainder is filtered in SQL → REQ-113
  - Files: lib/rails_error_dashboard/queries/event_volume.rb, its spec
  - Test: the same answers as main for every window method; the rows the query returns stay at the
    untracked groups while the tracked groups in the window grow (fails on main)
  - After: none
  - Done when: the EventVolume, dashboard query-growth and analytics specs on SQLite, PostgreSQL and MySQL →
    0 failures, and Overview's memory at 50,000 groups measured
    Done 2026-12-29 (`4c9d9cb7`): Overview with 100 of 50,000 untracked 66.8 MB to 2.9 MB; all untracked on MySQL +36 ms, accepted.
- [x] **T103** Cascade patterns below the shown probability are deleted after 30 days undetected, and
  detection reads its window in slices → REQ-114, REQ-115
  - Files: app/jobs/rails_error_dashboard/retention_cleanup_job.rb,
    lib/rails_error_dashboard/services/cascade_detector.rb, lib/rails_error_dashboard/queries/error_cascades.rb
    (the 0.5 becomes a named constant), their specs
  - Test: (a) retention deletes a pattern under 0.5 or with no probability last detected 31 days ago, and
    keeps one at 0.5, one under 0.5 detected 29 days ago, and the page's patterns; (b) with the slice made
    small, detection finds the same patterns, counts and average delays as one pass (pairs across a slice
    boundary included, once), and the rows and delays it holds stay within one slice while the window grows
    (fails on main)
  - After: none
  - Done when: the specs on SQLite and PostgreSQL → 0 failures; detection at 20,000 occurrences an hour
    measured against main's +290 MB
    History: found 2026-12-29 (64,535 patterns from one heavy hour; `MIN_CASCADE_PROBABILITY` read by
    nothing). For rc.3 the model's two copies of 0.7 and 3 already read the detector's constants
    (`43e5bc2f`).
    Part (a) lands after T115 (2026-12-30).
    Part (b) done 2026-12-29 (`fb34bb8c`, `4dea0b0c`, `a6ea6ed8`): 24 h at 20,000 occurrences an hour +3,192 MB to +23 MB, same pairs. Part (a) chosen 2026-12-29: delete at the end of each detection and in retention whatever `retention_days` is; detection and the delete lock both groups by id (T108 (b)).
- [x] **T104** A storm flush commits in chunks of about 100 groups, each applied exactly once → REQ-116,
  REQ-110
  - Files: lib/rails_error_dashboard/commands/flush_storm_counts.rb,
    app/models/rails_error_dashboard/storm_flush_batch.rb, their specs
  - Test: on PostgreSQL a sync capture of a group in a 1,000-group flush returns within one chunk's time
    (fails on main, about 2 s); a flush that fails in its third chunk and is retried stores every count
    once; a replayed flush stores nothing; a batch applied whole under rc.2's one-row digest is skipped;
    two flushes in opposite order still don't deadlock (REQ-110's examples)
  - After: none
  - Done when: the storm, ledger, lock-order and capture specs on SQLite and PostgreSQL → 0 failures, and
    the capture's wait behind a 1,000-group flush measured
    Done 2026-12-29 (`35c2e99a`): a capture behind a 1,000-group flush waited 4.80 s, now 0.35 to 0.48 s.
- [x] **T105** The search count stops at 1,001 and paging goes on past it → REQ-117
  - Files: app/controllers/rails_error_dashboard/errors_controller.rb, lib/rails_error_dashboard/queries/errors_list.rb,
    the list view and its eleven locales, their specs
  - Test: 1,001 matches show "1,000+" and page 41 shows rows 1,001 on; 999 matches show the exact count and
    page numbers; the count statement has a LIMIT 1001 (fails on main)
  - After: none
  - Done when: the error list and search specs and a system spec on SQLite and PostgreSQL → 0 failures, and
    the all-matching search at 50,000 groups measured against main's 1,133 ms
    Done 2026-12-29 (`96262d89`): an all-matching word at 50,000 groups 1,104 ms to 91 ms.
- [x] **T106** The breadcrumb and system-health pages read only rows that can hold what they show → REQ-118
  - Files: the eight queries of T99, docs/guides/DATABASE_OPTIMIZATION.md and `_guides/database-optimization.md`
    if their table changes, their specs
  - Test: each page shows what it shows on main for rows written by the sync and async capture paths, and
    reads none of the rows without its category or key (fails on main)
  - After: none
  - Done when: their specs and query_loops_docs_spec on SQLite, PostgreSQL and MySQL → 0 failures; each page
    measured at 50,000 groups; a page still over 1 s goes to the maintainer with options before more code
    Filter done 2026-12-29 (`b15be656`): rare categories 1.6 to 1.9 s down to 0.25 to 0.6 s; N+1 5.3 s, Database 1.8 s, Cache 1.3 s, Job 1.0 s still over 1 s. Chosen 2026-12-29: the scrub checks only loaded columns, `normalize_sql` is remembered per statement for a page load, LLM Health reads one pattern; then measure, and a page still over 1 s goes to the maintainer.
    Done 2026-12-30 (`a55dc353`, `81169d9b`, `e7b8e2b0`): N+1 5.1 to 1.56 s, Database Health 1.75 to 0.87 s, Cache 1.34 to 0.60 s, Job 1.10 to 0.56 s. N+1 at 1.56 s accepted by the maintainer 2026-12-30; the memo stays at 50,000 entries.
- [x] **T107** Occurrence retention writes a batch's buckets in one statement → REQ-119
  - Files: app/jobs/rails_error_dashboard/retention_cleanup_job.rb, its spec
  - Test: the statements per batch are the same for 1 bucket and for 1,000 (fails on main); the window
    totals before and after retention are equal, with buckets that already hold counts; a failed write
    rolls the batch back and stops the pass, as now
  - After: none
  - Done when: the retention and EventVolume specs on SQLite, PostgreSQL and MySQL → 0 failures, and
    100,000 rows timed against main's 35 s
    Done 2026-12-29 (`5a0104e8`, `f572425a`, `19e836ec`): 100,000 rows on PostgreSQL 84.9 s to 9.1 s; MySQL 8.0.19+ uses the row alias.
- [x] **T108** Storm flushes keep one lock order through an upgrade and a dashboard change mid-flush → REQ-110
  - Files: lib/rails_error_dashboard/commands/flush_storm_counts.rb, and any code that writes several groups
    in one transaction
  - Test: on PostgreSQL, with T104's chunks: a group moving from its v1 to its v2 hash between another
    flush's read and its lock; a group resolved, or deleted, on the dashboard mid-flush; and the audit's
    candidates (batch resolve, assign, mute and delete in errors_controller, merges, retention's
    delete_with_dependents, the backfill commands) each run against a flush of the same groups
  - After: T104
  - Done when: each case reproduced and fixed test-first, or shown impossible with the reason written here
    → 0 failures on PostgreSQL
    History: found 2026-12-29 by reading the code during T101, not reproduced. A deadlock in a job rolls
    back and retries; at exit the loss is logged (T101).

    Done 2026-12-29 (`63776531`, `48b2bc0b`, `d8b5b2ef`, `012dcde2`): nine deadlocks reproduced and fixed by locking groups by id (design: "A storm flush locks its groups by id"). Single-row dashboard actions, batch resolve and mute, the encoding scrub, the throttler and the rake tasks can't deadlock (one row a statement or a transaction). Left, chosen 2026-12-29: (a) a capture holding two groups retries once on Deadlocked; (b) cascade detection locks both groups by id; (c) the guide says `isolate_capture_writes = false` lets two captures in one host transaction deadlock a flush; (d) snooze with a reason updates the group before it inserts the comment.
    (a) to (d) done 2026-12-30: (a) `a348715d`, (b) `ddde9f3d`, (c) `30b939b7`, (d) `13f45cc1`. A batch delete losing a deadlock is T122.
- [x] **T111** Times the database returns as text are read as UTC → REQ-120
  - Files: lib/rails_error_dashboard/queries/event_volume.rb, swallowed_exception_summary.rb,
    release_timeline.rb, their specs
  - Test: in a zone west and one east of UTC, an untracked event, a release's first and last seen and a
    swallowed exception's last seen near midnight UTC land on the day and hour they do on PostgreSQL; each
    fails on SQLite on main where the code is affected
  - After: T109
  - Done when: the specs on SQLite, PostgreSQL and MySQL → 0 failures
    Done 2026-12-29 (`eafd0601`).
- [x] **T112** A capture whose application lookup fails isn't filed under another application → REQ-112 (superseded by T128, landed)
  - Files: lib/rails_error_dashboard/commands/log_error.rb, spec/commands/log_error_application_lookup_spec.rb
  - Test: to be written once the maintainer chooses: on a lookup error other than a connection timeout,
    `LogError#find_or_create_application` falls back to `Application.first`, which in a database shared by
    several applications files the error under another one (REQ-21's spec pins the fallback today)
  - After: the maintainer's choice
  - Done when: chosen, and the change is in with its test on SQLite, PostgreSQL and MySQL
    Found 2026-12-29 by T110's agent.

    Chosen 2026-12-29: read the application by name; `Application.first` only when it is the only one; otherwise give the capture up with its failure line.
    Done 2026-12-29 (`5cc69ab5`). Follow-up done 2026-12-30 (`71526b1d`), then superseded the same evening by T128's lookup without the cache. Follow-up chosen 2026-12-30: with no application stored at all, create it once under its real name, and give up only if that fails; test: a lookup failure on an empty applications table stores the capture under its real name, and a failing create gives it up; fails before.
- [x] **T113** RED's own cache traffic stays out of a capture's breadcrumbs → REQ-121
  - Files: lib/rails_error_dashboard/subscribers/breadcrumb_subscriber.rb, its spec
  - Test: a sync capture with breadcrumbs on stores no crumb for RED's cache keys and keeps the host's; fails on main
  - After: none
  - Done when: the breadcrumb and capture specs on SQLite and PostgreSQL → 0 failures
    Done 2026-12-29 (`c2b28569`). RED's own transaction statements are T117.
- [x] **T114** A flush that reopens a group another open group's identity holds stores its counts → REQ-122
  - Files: lib/rails_error_dashboard/commands/flush_storm_counts.rb, its spec
  - Test: a resolved group and a stale open group with one identity (NULL group_window), flushed: every count
    stored, no rollback; fails on main on PostgreSQL and MySQL
  - After: none
  - Done when: the storm specs on SQLite, PostgreSQL and MySQL → 0 failures
    Done 2026-12-29 (`22c92127`). The same collision when a flush sets an environment is T116.
- [x] **T115** Find out what cascade probability and frequency mean, and bring the maintainer a design → REQ-114 (superseded by T115b, landed)
  - Files: to be found (CalculateCascadeProbability, UpsertCascadePattern, IncrementCascadeDetection)
  - Test: none until decided. Found by T103: probability can pass 1.0 (one parent with several children
    counts once each; a spec expects 2.0), and a known pattern's frequency rises by 1 a run while a new one
    gets the full count, so which patterns fall under 0.5 depends on history
  - After: none
  - Done when: the maintainer has chosen, and the change is in with its tests
    Chosen 2026-12-30 ("yes to all"): a running share (design: "Cascade probability is a running share of
    the parent's occurrences"), with that record's tests, then T103 (a)'s delete (`f5968e99`), which then
    calls `DeleteCascadePatterns` from `RetentionCleanupJob.delete_cascade_patterns_of`. Waits for the
    maintainer on the record's open points (i) and (ii).
    Researched and decided 2026-12-30 (evening): N gets its own column and runs record `counted_until`; built as T115b.

## Before rc.3, second round (2026-12-30)
The maintainer agreed these on 2026-12-30 ("yes to all"). Each defect is reproduced first, then fixed
test-first: the test fails before the fix, passes after, and fails again with the fix deliberately broken,
on SQLite and PostgreSQL (MySQL where the code is adapter-specific). No migration.

- [x] **T116** A flush that gives a group the entry's environment stores its counts when an open group holds
  that identity → REQ-125
  - Files: lib/rails_error_dashboard/commands/flush_storm_counts.rb, its spec
  - Test: an environment-less open group and an open group holding the identity with the entry's
    environment, flushed: every count stored, no rollback; fails before on PostgreSQL and MySQL
  - After: none
  - Done when: the storm specs on SQLite, PostgreSQL and MySQL → 0 failures
    Done 2026-12-30 (`771e94e8`): 0 of 500 counts stored before, 500 of 500 after, SQLite, PostgreSQL, MySQL.
- [x] **T117** RED's own transaction statements stay out of a capture's breadcrumbs → REQ-121
  - Files: lib/rails_error_dashboard/subscribers/breadcrumb_subscriber.rb, its spec
  - Test: reproduce first: a sync capture with breadcrumbs on stores no BEGIN, SAVEPOINT, RELEASE, COMMIT or
    ROLLBACK of RED's own writes, and keeps the host's own transaction statements as today
  - After: none
  - Done when: reproduced (or shown impossible, with the reason here), and the breadcrumb and capture specs
    on SQLite and PostgreSQL → 0 failures
    Done 2026-12-30 (`5e1e4efa`): 8 of 40 slots before, 0 after. Its mechanism is replaced by T130's scope.
- [x] **T118** Muting with a comment stores both or neither → REQ-128
  - Files: lib/rails_error_dashboard/commands/mute_error.rb, its spec
  - Test: the group's update fails: no comment is left; run once inside an outer transaction of the test's
    own (lessons.md: the suite's transaction hides a missing savepoint)
  - After: none
  - Done when: the mute specs on SQLite and PostgreSQL → 0 failures
    Done 2026-12-30 (`30c2ad8d`). BatchMuteErrors is T129; long text is T132.
- [x] **T119** A batch delete doesn't fail on a foreign key when a capture writes to its groups → REQ-127
  - Files: lib/rails_error_dashboard/commands/batch_delete_errors.rb and `delete_with_dependents`, their specs
  - Test: reproduce first on PostgreSQL: a capture adds an occurrence or a comment to a group between the
    delete of its dependents and the delete of the group; the delete succeeds and leaves nothing behind
  - After: none
  - Done when: reproduced (or shown impossible, with the reason here), and the delete and retention specs on
    SQLite and PostgreSQL → 0 failures
    Reproduced 2026-12-30 (50 of 50 rounds); the held fix `38a412df` is reworked by T123's claim.
- [x] **T120** Cascade follow-ups → REQ-129, REQ-114, REQ-130
  - Files: app/views/rails_error_dashboard/errors/_error_cascades.html.erb and the eleven locales,
    docs/guides/ADVANCED_ERROR_GROUPING.md and its `_guides/` copy, lib/tasks (retention_cleanup), the
    cascade detector, their specs
  - Test: the card says what is measured, in all eleven locales (i18n-check clean); a docs spec pins the
    guide's slice wording; the rake task deletes hidden patterns and its preview counts them (after T103 (a));
    on SQLite under Rails 7.2 and 8.0, a detection chunk and a capture at once both complete (reproduce first)
  - After: T103 (a) for the rake task
  - Done when: each part's specs on SQLite and PostgreSQL → 0 failures, and REQ-130 reproduced and fixed or
    shown impossible with the reason here
    Card and guides done 2026-12-30 (`82d09569`, `92af0e8b`). REQ-130 is T126; the rake task lands with T103 (a); the rest of the wording is T133.
    Rake task done 2026-12-31 (`50441666`): it always finishes stopped deletes and deletes hidden patterns, and its preview counts both (also REQ-133).
- [x] **T121** The pager and the unresolved count use thousands separators → REQ-117 (superseded by T121b, landed)
  - Files: the error list view and its helper, their specs
  - Test: 1,234 matches show "1,234" in the pager's total and "1,201 to 1,225" on its page; the unresolved
    count shows its separator; in a locale whose separator differs, that locale's
  - After: none
  - Done when: the error list specs and a system spec on SQLite and PostgreSQL → 0 failures
    Pager and unresolved count done 2026-12-30 (`6c5460b0`); widened to every count by REQ-142 (T121b).
- [x] **T122** A batch delete that loses a deadlock to a capture tries once more → REQ-126
  - Files: lib/rails_error_dashboard/commands/batch_delete_errors.rb, its spec
  - Test: on PostgreSQL a capture holding a group deadlocks the delete once: the delete succeeds; twice:
    `success: false`; fails before (`success: false` on the first)
  - After: T119 (same command)
  - Done when: the delete specs on SQLite and PostgreSQL → 0 failures
    Held fix `d21a3fdd` is reworked by T123; its count by T125.

## Before rc.3, third round (2026-12-30, evening)
Chosen by the maintainer after the research in `.shipkit/research/rc3-round2/`. rc.3 waits for every task here and in the rounds above
("we need to complete all above 17 tasks and only then release rc3"). Each is test-first: fails before, passes
after, fails with the fix broken, on SQLite and PostgreSQL, MySQL where adapter-specific; the full suites on both
and chaos on the combined branch before a push.

- [x] **T115b** (T115 redefined) Cascade probability with its own N and `counted_until` → REQ-124, REQ-131, REQ-114
  - Files: a migration and spec/dummy/db/schema.rb, cascade_detector.rb, upsert_cascade_pattern.rb,
    calculate_cascade_probability.rb, increment_cascade_detection.rb, queries/error_cascades.rb, the card and eleven
    locales, cascade_detection_job.rb, the guides and UPGRADING.md, spec/db/migrations/round_trip_spec.rb, their specs
  - Test: the cases of `cascades.md` (1440/1440 hourly, 3/10 with lookback 24, a rerun after one chunk 3/3, a run
    inside another, an rc.2 row hidden then restarted, unmigrated detection logs once); the chance rule's planted
    cascade among random errors; detection at 20,000/h measured; each fails before
  - After: none
  - Done when: the cascade, migration and schema-parity specs on SQLite, PostgreSQL and MySQL → 0 failures
- [x] **T103a** lands on T115b (`f5968e99`), also deleting `counted_until IS NULL` after 30 days → REQ-114
- [x] **T123** Deletes claim their groups first (reworks the held T119 `38a412df` and T122 `d21a3fdd`) → REQ-133, REQ-127, REQ-126, REQ-134
  - Files: retention_cleanup_job.rb, batch_delete_errors.rb, find_or_increment_error.rb, their specs
  - Test: a survivor is never stripped (PostgreSQL, MySQL); capture wait at 200,000 occurrences; a crash's claim is
    finished by retention with `retention_days` nil; a capture refused by a claimed group is stored; T119's and
    T122's examples
  - After: none
  - Done when: the delete, retention, storm and capture specs on SQLite, PostgreSQL and MySQL → 0 failures
- [x] **T124** Orphans and double counts in retention and occurrence contexts → REQ-135, REQ-136
  - Files: retention_cleanup_job.rb, the occurrence and context writes in log_error.rb, their specs
  - Test: two retention runs count one event once; no bucket outlives a deleted group; no context outlives its
    occurrence; reproduced first on PostgreSQL and MySQL
  - After: T123
  - Done when: the specs on SQLite, PostgreSQL and MySQL → 0 failures
- [x] **T125** A failed batch delete reports what it deleted → REQ-126
  - Files: batch_delete_errors.rb, retention_cleanup_job.rb, their specs
  - Test: 1,500 ids failing after the first 1,000 return count 1,000 and one plugin event (fails before: 0)
  - After: T123
  - Done when: the specs on SQLite and PostgreSQL → 0 failures
- [x] **T126** One write transaction for SQLite before Rails 8 (replaces the held `fc98ae5d`) → REQ-130
  - Files: error_logs_record.rb, every RED write transaction, the guides, their specs
  - Test: the held branch's sqlite_busy specs and load probes on Rails 7.2 and 8.1; a spec listing RED's
    `.transaction` calls; the host's busy timeout put back
  - After: T123, T124 (same writers)
  - Done when: the specs on SQLite under Rails 7.2, 8.0 and 8.1, and PostgreSQL → 0 failures
- [x] **T127** Chaos runs use their own ports → REQ-140
  - Files: bin/pre-release-test, bin/full-integration-test, test/pre_release/, CLAUDE.md's gotcha, .claude/skills/chaos/SKILL.md
  - Test: two `full_http` runs at once in two worktrees both pass (fail today); a listener on 3098 survives a run
  - After: none
  - Done when: `bin/pre-release-test all` passes alone and twice at once
- [x] **T128** One application lookup without the cache, and the crash import keeps what the store refused → REQ-112, REQ-137
  - Files: find_or_create_application.rb, log_error.rb, flush_storm_counts.rb, crash_capture.rb, the dump code, the
    breadcrumb subscriber's key list, the guides, their specs
  - Test: a raising cache stores every capture and storm count under the right application; a shared cache can't
    file B under A; 5 crash files with the database down are imported on the next boot; one crash counted once
  - After: none
  - Done when: the specs on SQLite, PostgreSQL and MySQL → 0 failures
- [x] **T129** BatchMuteErrors stores row and comment together → REQ-128
  - Files: batch_mute_errors.rb, its spec
  - Test: a refused comment leaves the row unmuted, inside an outer transaction too (fails before)
  - After: none
  - Done when: the specs on SQLite, PostgreSQL and MySQL → 0 failures
- [x] **T130** One scope keeps RED's own activity off the trail → REQ-121, REQ-139
  - Files: breadcrumb_collector.rb, breadcrumb_subscriber.rb, error_logs_record.rb, log_error.rb,
    capture_write_guard.rb, application_job.rb, the dashboard controllers, rate_limiter.rb, user_model_detector.rb,
    their specs
  - Test: Solid Cache, Solid Queue, the user count and RED's inline job leave no RED crumb; host callbacks' activity
    stays; the deferred capture keeps the host's statements; T113's and T117's specs pass on the new mechanism
  - After: none
  - Done when: the breadcrumb and capture specs on SQLite and PostgreSQL → 0 failures
- [x] **T131** Dashboard pages treat a cache error as a miss → REQ-138
  - Files: a cache helper, analytics_stats.rb, dashboard_stats.rb, rate_limiter.rb, the live-update cache calls, their specs
  - Test: a raising store: analytics answers 200, pages answer with rate limiting on (fail before)
  - After: T130 (rate limiter)
  - Done when: the specs on SQLite and PostgreSQL → 0 failures
- [x] **T132** Long text never answers 500 → REQ-141
  - Files: the dashboard forms, errors_controller.rb, the mute command, eleven locales, their specs
  - Test: each field over its limit on PostgreSQL, SQLite and MySQL answers with the message (fails before)
  - After: T129
  - Done when: the specs on SQLite, PostgreSQL and MySQL → 0 failures
- [x] **T121b** (T121 widened) RED's own number format everywhere → REQ-142, REQ-117
  - Files: the eleven locales, i18n_store.rb, the private backend, helpers, views, the pager helper, their specs
  - Test: 1,234 on each listed page in English, German and French; `%{id}` stays raw; plural forms unchanged; a
    static spec rejects number_with_delimiter in views
  - After: none
  - Done when: the specs and a system spec on SQLite and PostgreSQL → 0 failures
- [x] **T133** "Often follows" everywhere → REQ-129
  - Files: the generator's initializer template, the guides and their Jekyll copies, locale strings, code comments, a docs spec
  - Test: the docs spec rejects the old phrases (fails before)
  - After: T115b
  - Done when: the docs and i18n specs → 0 failures

- [x] **T141** One group whether an error arrives live or as text through a symlink → REQ-143
  - Files: lib/rails_error_dashboard/services/error_hash_generator.rb, its spec, spec/integration (a symlinked root), design.md's recipe note
  - Test: from a checkout under a symlink, live and text captures of one error share a hash (fails today: G5); a live
    capture's hash is unchanged for app/, a symlinked folder and a script through current/; a client-reported path
    never reaches the filesystem; the realpath cache is bounded and a raising realpath falls back; then
    `bin/pre-release-test full_sync` from a /tmp checkout passes, which is the only way its red record clears
  - After: none
  - Done when: the hash and capture specs on SQLite and PostgreSQL, and full_sync from /tmp → 0 failures
- [x] **T136** CI's separate-database app runs async → REQ-144
  - Files: bin/full-integration-test, its spec
  - Test: a spec fails while the script calls a BSD-only `sed -i ''`; CI's log shows async_logging true for that app
  - After: T127 (same script)
  - Done when: CI's integration job passes with the app async
- [x] **T137** RED's jobs are never deferred to the host's commit → REQ-145
  - Files: app/jobs/rails_error_dashboard/application_job.rb, its spec
  - Test: with enqueue_after_transaction_commit on, Rails 7.2 and 8.0, RED's job enqueued in a host transaction
    puts nothing on the trail and reaches the queue at once (fails today, PostgreSQL)
  - After: T130
  - Done when: the specs on Rails 7.2, 8.0, 8.1, SQLite and PostgreSQL → 0 failures
- [x] **T138** The error page keeps the session's language → REQ-146
  - Files: app/controllers/rails_error_dashboard/application_controller.rb, its spec
  - Test: "fr" chosen, a 400 page renders in French with lang="fr" (fails today)
  - After: T130 (same controller)
  - Done when: the specs on SQLite and PostgreSQL → 0 failures
- [x] **T139** Research: groups that change on every deploy, and stored deploy paths → REQ-147
  - Files: none (research); `.shipkit/research/rc3-round2/`
  - Test: reproduce on a releases/<ts> layout; options with regrouping impact measured, brought to the maintainer
  - After: T141
  - Done when: the maintainer has chosen, before 1.0.0
- [x] **T140** Crash files are per application and written whole → REQ-148
  - Files: lib/rails_error_dashboard/services/crash_capture.rb, configuration.rb (default path), the guides, its spec
  - Test: two apps on one machine import only their own crash files; a reader during a write never sees half a
    file; two crashes with the same pid leave two files, and two set aside leave two .failed (REQ-148 amended);
    reproduced first
  - After: T128
  - Done when: the specs on SQLite, PostgreSQL and MySQL → 0 failures
- [x] **T142** One AI request and a streamed answer on Rails 7.2 → REQ-149
  - Files: app/controllers/rails_error_dashboard/errors_controller.rb (ai_help), spec/requests/ai_help_streaming_spec.rb, errors_show_quick_actions_spec.rb
  - Test: real Puma and a fake provider: one request, first words before the provider finishes (2 requests and no streaming on 7.2 before)
  - After: none
  - Done when: the specs on Rails 7.2, 8.0, 8.1 with SQLite, PostgreSQL and MySQL → 0 failures, and CI's 7.2 rows green
- [x] **T143** RED boots without Active Job → REQ-150
  - Files: app/jobs/rails_error_dashboard/, lib/rails_error_dashboard/engine.rb, the job callers, a boot spec
  - Test: a `rails new --minimal` app (no active_job/railtie) boots in production and development with RED installed, and a
    capture is stored sync (fails today); the async setting is refused or ignored with one log line
  - After: T137 (application_job.rb)
  - Done when: the boot spec and chaos's API app → 0 failures
- [x] **T144** Runtime paths are never read as glob patterns → REQ-151
  - Files: crash_capture.rb, install_generator.rb, i18n_store.rb, solid_queue_config_check.rb, application_controller.rb (Pagy locales), their specs
  - Test: each reader under a directory named `[eu]` and `{eu}` finds its files (fails before); an installer re-run copies nothing twice
  - After: T140
  - Done when: the touched specs on SQLite, PostgreSQL and MySQL → 0 failures
- [x] **T145** Concurrent storm flushes of one episode both count → REQ-152
  - Files: flush_storm_counts.rb, the storm event model, their specs
  - Test: two flushes at once lose no episode count on PostgreSQL and MySQL (fails before)
  - After: T126
  - Done when: the specs on SQLite, PostgreSQL and MySQL, Rails 7.2 and 8.1 → 0 failures
- [x] **T146** Storm flushes opening new groups don't deadlock on MySQL → REQ-153
  - Files: event_count.rb (accumulate), its specs
  - Test: 200 flushes on 4 connections that open their groups together: no refusal on MySQL (70 before)
  - After: T145
  - Done when: the specs on SQLite, PostgreSQL and MySQL, Rails 7.2 and 8.1 → 0 failures
- [x] **T147** Frames under a release directory are relative to it (option 2) → REQ-147, REQ-154
  - Files: error_hash_generator.rb, backtrace_processor.rb, the frame readers (View Source, repository links, categories), crash_capture.rb, the async job's arguments, their specs, docs
  - Test: the research's six-error repro on releases/<ts>, releases/<n> and app-<sha>: 0 new groups on a later deploy (5 before); a fixed-path live hash unchanged; engine lib/ crashes keep their group; a job queued on one release and stored on the next keeps the old release's paths
  - After: T141
  - Done when: the specs on SQLite, PostgreSQL and MySQL → 0 failures, and chaos
- [x] **T148** A capture survives two deadlocks during a delete on MySQL → REQ-155
  - Files: log_error.rb, find_or_increment_error.rb, their specs
  - Test: measure at a realistic delete rate, then the 25 s stress loses 0 captures on MySQL (1-10 before)
  - After: T123
  - Done when: the specs on all three → 0 failures
- [x] **T149** A backdated capture finds its group → REQ-156
  - Files: find_or_increment_error.rb (window_for_attributes), its spec
  - Test: a backdated capture joins its group on PostgreSQL (lost before)
  - After: none
  - Done when: the specs on all three → 0 failures
- [x] **T150** A partial batch delete says how many went → REQ-157
  - Files: errors_controller.rb, the eleven locales, its spec
  - Test: the flash names the count after a failure part way (fails before)
  - After: T125
  - Done when: the specs on all three → 0 failures
- [x] **T151** expire_errors reports a partial failure → REQ-158
  - Files: retention_cleanup_job.rb, its spec
  - Test: after a failure past the first batch it returns the count and clears the cache (fails before)
  - After: T125
  - Done when: the specs on all three → 0 failures
- [x] **T152** Claims a retention run finishes count as the delete's → REQ-159
  - Files: batch_delete_errors.rb, retention_cleanup_job.rb, their specs
  - Test: a delete whose claim retention finishes counts and announces all its groups (fails before)
  - After: T123
  - Done when: the specs on all three → 0 failures
- [x] **T153** The release timeline and webhooks ignore claimed groups → REQ-160
  - Files: the release timeline query, the webhook payload builder, their specs
  - Test: a claimed group adds no new error to the timeline and no deleting: hash to a payload (fails before)
  - After: T123
  - Done when: the specs on all three → 0 failures
- [x] **T154** A connection lost mid-query keeps the crash file → REQ-161
  - Files: crash_capture.rb, its spec
  - Test: ConnectionFailed during an import keeps the file and stops (fails before)
  - After: T140
  - Done when: the specs on all three → 0 failures
- [x] **T155** Crash files are 0600 → REQ-162
  - Files: crash_capture.rb, the guides, its spec
  - Test: a written crash file is mode 0600 (0644 before); the guide's shared-directory note
  - After: T140
  - Done when: the specs on SQLite → 0 failures
- [x] **T156** A capture's cache reads are bounded → REQ-163
  - Files: the live-update cache calls, dashboard_cache.rb, their specs
  - Test: with a store that hangs, a sync capture with live updates on waits at most the bound (4 s before)
  - After: T131
  - Done when: the specs on all three → 0 failures
- [x] **T157** The upgrade notes name the 7.2 job change → REQ-164
  - Files: docs/UPGRADING.md and its Jekyll copy, a docs spec
  - Test: the note is there (fails before)
  - After: T137
  - Done when: spec/docs → 0 failures
- [x] **T158** Research: SQLite's default write wait before Rails 8 → REQ-165
  - Files: none (research); .shipkit/research/rc3-round2/
  - Test: T126's load harness at 0.1, 0.25, 0.5 and 1 s, and the immediate-mode recipe; options with host-visible cost
  - After: T126
  - Done when: the maintainer has chosen
- [x] **T159** Chat and issue text formats counts → REQ-166
  - Files: the channel message builders, the issue comment builder, their specs
  - Test: 1,234 in each human-readable text, the raw field unchanged (fails before)
  - After: T121b
  - Done when: the specs on all three → 0 failures
- [x] **T160** The retention task previews everything it prunes → REQ-167
  - Files: lib/tasks/error_dashboard.rake, its spec, the docs
  - Test: every pruned table is counted in the preview, and the job runs after a yes even when only those have rows (fails before)
  - After: T120
  - Done when: the specs on all three → 0 failures
- [x] **T161** A crash file that can't be deleted is imported once → REQ-168
  - Files: crash_capture.rb, its spec, the guides
  - Test: three boots with an undeletable crash file give occurrence_count 1 (3 before)
  - After: T155
  - Done when: the specs on SQLite, PostgreSQL and MySQL → 0 failures
- [x] **T162** Research: a hung Action Cable on the capture thread → REQ-169
  - Files: none (research)
  - Test: a capture's wait with a pubsub that sleeps 1 s or refuses; options with cost and risk
  - After: T156
  - Done when: the maintainer has chosen
- [x] **T163** Live updates pause after a failed publish, and never loop → REQ-169 amended, REQ-170
  - Files: error_broadcaster.rb, the capture's broadcast call, REAL_TIME_UPDATES.md and its copy, their specs
  - Test: a refused publish sets the 60 s pause (it doesn't today); a Solid Cable writer failure stores 1 occurrence, not 601
  - After: T156
  - Done when: the specs on SQLite, PostgreSQL and MySQL → 0 failures
- [x] **T164** An engine's app/ crash frame keeps the engine's name → REQ-171
  - Files: crash_capture.rb (from_attributes), backtrace_processor.rb if needed, their specs
  - Test: an engine's and the host's app/models/x.rb crash with the same class and message make two groups (one today);
    an existing crash group of the host's app/ file is unchanged
  - After: T147
  - Done when: the specs on SQLite, PostgreSQL and MySQL → 0 failures
- [x] **T165** One retry limit per capture → REQ-172
  - Files: find_or_increment_error.rb, log_error.rb, their specs
  - Test: a capture whose group and occurrence writes both deadlock starts no retry after capture_connection_timeout
    from the first refusal (0.2 s today)
  - After: T148
  - Done when: the specs on SQLite, PostgreSQL and MySQL → 0 failures
- [x] **T166** The guides state the accepted limits → REQ-173
  - Files: docs/guides (batch operations, notifications/issue tracking, database options), docs/UPGRADING.md,
    docs/TROUBLESHOOTING.md and their Jekyll copies, a docs spec
  - Test: a docs spec pins each limit's sentence (fails before)
  - After: T148, T152, T153, T158
  - Done when: spec/docs → 0 failures
- [x] **T167** Research: rows created without a hash → REQ-174
  - Files: none (research), or the guides if the answer is "none in practice"
  - Test: every caller of ErrorLog.create/insert and of the callback's path, read and probed; each named with whether it sets a hash
  - After: T164
  - Done when: the limit is documented, or options are with the maintainer
- [x] **T168** Engine frames keep the engine's name, and the readers use it → REQ-175
  - Files: backtrace_processor.rb, backtrace_parser.rb, source_code_reader.rb, github_link_generator.rb, their specs, the guides
  - Test: an engine beside the app (no release directory) stores `<engine>:app/...`-style frames; View Source shows the
    engine's file, never the host's same-named one; links point at the engine; every live and stored hash unchanged
  - After: T164
  - Done when: the specs on SQLite, PostgreSQL and MySQL → 0 failures, and chaos
- [x] **T169** A crash is stored under the environment that raised it → REQ-176
  - Files: crash_capture.rb, its specs, PUBLIC_API.md, FEATURES.md, UPGRADING.md and their copies
  - Test: a crash file records its environment and the import stores it; an old file takes the importer's (9 of 10 failed before)
  - After: T167
  - Done when: the specs on SQLite, PostgreSQL and MySQL → 0 failures
- [x] **T170** The crash recipe is a 1.x promise → REQ-177
  - Files: docs/PUBLIC_API.md, spec/docs/crash_recipe_stability_spec.rb
  - Test: the page says the crash recipe is stable for all of 1.x (fails before)
  - After: T169
  - Done when: spec/docs → 0 failures
- Reworks of held branches, before they land (done 2026-12-31, all landed on fix/rc3-known-defects): T132 (REQ-141 amended: no form limit on links, the column's limit,
  the NUL byte, the issue number and the dump note); T130 (the two lambdas wrapped); T128 (the two name chains,
  the atomic crash write moves to T140); T115b (upgrade-note line, REQ-131 note); REQ-137's note in the guide.
- [x] **T135** The time-of-day harness is a script in the repo → REQ-106
  - Files: bin/time-of-day-test (from T95's wrapper and pthread_cond_timedwait hook), a spec for it, the testing guide
  - Test: the script refuses to run when libfaketime is missing; its probe proves `Thread#join(0.1)` takes 0.1 s at a
    start ahead of and behind the real clock before the suite starts; the #407 control (two noon travels removed)
    fails at 00:00:30 and passes at noon
  - After: none
  - Done when: `bin/time-of-day-test` reproduces T95's three SQLite runs → 0 failures
- [x] **T134** The suite at those times on PostgreSQL and MySQL, with the database server's clock faked too → REQ-106
  - Files: bin/time-of-day-test, to be found
  - Test: a PostgreSQL and a MySQL server of their own (never the machine's running services), started under the
    same faked clock as Ruby, so SQL now() and Ruby agree (proved first); the suite at 00:00:30, 00:59:59 and
    23:59:59 UTC on each; every example that fails is fixed at its cause
  - After: T135, batch 1 of the third round (the machine's load)
  - Done when: the suite passes at each time on PostgreSQL and MySQL

## Found at the rc.3 release (2027-01-01)

- [x] **T171** The upgrade test starts from the newest prerelease too → REQ-178
  - Files: test/pre_release/lib/upgrade_from.sh (new), bin/pre-release-test, .github/workflows/ci.yml,
    spec/integration/upgrade_from_spec.rb (new), spec/ci/workflows_spec.rb, .claude/skills/release/SKILL.md
  - Test: with `gem` stubbed, the newest prerelease is chosen when it is newer than the newest stable release and
    none when it is older; a failed lookup fails the run; `1.0.0.pre.rc.2` is accepted as a start and `latest` or
    `1.0` are refused; ci.yml's upgrade job runs `full_upgrade` and `full_upgrade_prerelease` under its required
    name, and runs for a pull request that changes the upgrade test (each fails before)
  - After: none
  - Done when: the new specs and spec/ci -> 0 failures; `bin/pre-release-test full_upgrade_prerelease` upgrades
    rc.3 to the working copy locally; the pull request's Upgrade Path runs both. Due before 1.0.0.
  - Done 2027-01-01 in #421: 12 failures before, 101 examples, 0 failures after; four deliberate breaks caught;
    full suites SQLite 9,324, PostgreSQL 9,287, MySQL 9,289, Rails 7.2 9,350, 0 failures; the PR's Upgrade Path ran
    0.18.1 -> branch and 1.0.0.pre.rc.3 -> branch, 168 of 168 each.

- [x] **T172** A capture in a host transaction runs no statement there → REQ-179
  - Files: lib/rails_error_dashboard/services/system_health_snapshot.rb, lib/rails_error_dashboard/commands/log_error.rb, lib/rails_error_dashboard/services/capture_write_guard.rb, lib/rails_error_dashboard/services/storm_protection/gate.rb, lib/rails_error_dashboard/queries/job_health_summary.rb, docs/guides/CONFIGURATION.md, spec/services/system_health_snapshot_spec.rb, spec/integration/host_conditions_spec.rb, a new spec under spec/integration/, test/pre_release/chaos/phase_q_host_conditions.rb
  - Test: on SQLite, PostgreSQL and MySQL, a capture inside a host transaction with system health on runs no RED statement before the commit, and the stored row has the queue counts (fails before on each); on PostgreSQL the host's transaction commits with Solid Queue loaded and not the adapter, with its tables missing, and with a permission error on the adapter in use; Job Health names the adapter in use; a storm flush due inside a host transaction runs no statement there and keeps its counts through a rollback; a `joinable: false` transaction counts as open for the counts
  - After: researched 2027-01-01 (spec.md, REQ-179): the adapter in use (`ActiveJob::Base.queue_adapter_name`, with plain Sidekiq by `defined?(::Sidekiq::Stats)`), no count while a transaction is open (the cache served, a skip never cached), the counts taken when the capture is written, under `CaptureWriteGuard.lease`, stopping at the first failure. Queue-stats specs need `use_transactional_tests = false`
  - Done when: its specs on SQLite, PostgreSQL and MySQL → 0 failures; `bin/benchmark` keeps the snapshot and capture budgets. Due before 1.0.0.
  - Done 2027-01-02 (this pull request): spec/integration/capture_in_host_transaction_spec.rb,
    19 examples, 18 of 18 failing before on PostgreSQL; the report sends no BEGIN (own_work_breadcrumbs_spec); Job Health
    shows N/A for a missing count; the storm gate's and the swallowed-exception tracker's enqueues wait for the
    transaction. The Rails 7.2 suite first failed one example: a missing table fails there on the schema lookup before
    any COUNT, so the spec now matches every statement on a queue table. bin/benchmark: snapshot 13.6 -> 14.1 µs,
    async capture 103 -> 103 µs, storm check 3.11 -> 3.19 µs. full_host_conditions 39/39 on each database. Full suites
    on 9ef04c17, before the rebase onto #422: SQLite 9,352, PostgreSQL 9,315, MySQL 9,317, Rails 7.2 9,378 examples, 0 failures; RuboCop 957 files.
- [x] **T173** Flash messages show → REQ-180
  - Files: app/views/layouts/rails_error_dashboard.html.erb, a system spec
  - Test: a system spec sees the toast after Send Test Error and after a refused batch action (fails before)
  - After: none
  - Done when: spec/system → 0 failures. Due before 1.0.0.
  - Done 2027-01-01 (1148d793): spec/system/flash_toast_spec.rb, 4 examples, 3 of 3 failing before. The alert is
    proved through a feature-off redirect (Job Health with system health off), which sets `flash[:alert]` as a
    refused batch does, rather than through the batch form. Also fixed in the same lines: the message was put
    into `innerHTML` (a flash can carry an exception's message), and two toasts in one millisecond shared an id;
    a toast now shows without Bootstrap's script too. Deliberate breaks: the definition back inside the
    DOMContentLoaded handler, the message as HTML, no fallback `show` class, each failing its examples. Full
    suites on 1148d793: SQLite 9,329, PostgreSQL 9,292, MySQL 9,294, Rails 7.2 9,355 examples, 0 failures;
    RuboCop 957 files clean; the new spec with spec/integration and spec/services under seeds 1701 and 40417,
    2,163 examples, 0 failures.
- [ ] **T174** The Releases page and the README agree → REQ-181
  - Files: lib/rails_error_dashboard/queries/release_timeline.rb or README.md, per the maintainer's choice
  - Test: with only `git_sha` set, what the README says is what the page shows (fails before)
  - After: the maintainer's choice
  - Done when: its spec → 0 failures. Due before 1.0.0.
- [x] **T175** Send Test Error goes through the app's capture path → REQ-182
  - Files: app/controllers/rails_error_dashboard/errors_controller.rb, its request spec
  - Test: under `async_logging`, the button enqueues the capture job and logs no capture failure (fails before)
  - After: research first (maintainer, 2027-01-01): with the capture queued, the button's second click within 24
    hours gets no notification unless the job is told to send one; today that works only through the
    synchronous fallback. Its own pull request, not T173's
  - Done when: its spec → 0 failures. Due before 1.0.0.
  - Done 2027-01-02 (#425): the button's context is built with ErrorContext, so under async_logging the capture
    job is enqueued and no capture failure is logged; a private key, LogError::TEST_ERROR_NOTIFY, makes the write
    notify a second click, now or in the job; the flash says the test error is queued (11 locales), and
    QUICKSTART says so. spec/requests/test_error_spec.rb: 13 examples, 6 new; 10 deliberate breaks.
- [ ] **T176** Rack::Attack events are written when idle and at a graceful stop, or the guide says they aren't → REQ-183
  - Files: lib/rails_error_dashboard/services/rack_attack_tracker.rb and engine.rb, or docs/guides/CONFIGURATION.md
  - Test: per the maintainer's choice; the guide's promise and a Puma stop with events pending agree (fails before)
  - After: research the alternatives first; the maintainer's choice
  - Done when: its spec and a chaos check → 0 failures. Due before 1.0.0.
- [ ] **T177** Browser details without the `browser` gem, and no warning per view → REQ-184
  - Files: app/helpers/rails_error_dashboard/user_agent_helper.rb, its spec
  - Test: without the gem, a Chrome user agent shows its browser and logs nothing (fails before)
  - After: none
  - Done when: its spec → 0 failures. Due before 1.0.0.
- [ ] **T178** Research: the broadcast error on a crash import → REQ-185
  - Files: .shipkit/research/
  - Test: none; a reproduction or a recorded attempt that couldn't reproduce it
  - After: none
  - Done when: the maintainer has read it. Due before 1.0.0.
- [ ] **T179** The docs and the installer say what RED does → REQ-186
  - Files: README.md, docs/FEATURES.md, docs/QUICKSTART.md, docs/UPGRADING.md, the install generator, the Jekyll
    copies; lib/rails_error_dashboard/value_objects/error_context.rb for the user agent
  - Test: spec/docs examples for each changed promise (each fails before)
  - After: none
  - Done when: spec/docs → 0 failures. Due before 1.0.0.
- [ ] **T180** v2 keeps the text around an apostrophe inside a word, and v1 doesn't change → REQ-187
  - Files: lib/rails_error_dashboard/services/error_hash_generator.rb, services/storm_protection/gate.rb,
    commands/flush_storm_counts.rb (its rc.1 fallback keeps v1's text), design.md and an amendment to decision
    0010, docs/PUBLIC_API.md, docs/UPGRADING.md and its Jekyll copy, spec/services/error_hash_generator_v2_spec.rb,
    spec/commands/log_error_identity_v2_spec.rb, a storm flush spec
  - Test: two validation messages that differ only in the second field get two v2 fingerprints, and
    `User.find` and `Product.find` in one method two groups (fail before); "undefined method 'name' for nil"
    keeps its v2; for a message with an apostrophe, v1 equals a literal value recorded from rc.1's code (the REQ-5
    example compares with `.call`, which shares the normaliser, so it can't see a v1 change), and a group stored
    under it is found and moved to v2 by a capture and by a storm flush; the gate puts no two v2 groups in one
    entry
  - After: research the alternatives first, on messages taken from real Rails, PostgreSQL, MySQL and SQLite
  - Done when: its specs → 0 failures; `bin/benchmark` records the capture and storm-check medians, the storm
    check under 15 µs. Due before 1.0.0.
  - Draft: a v2-only quote pattern, `/(?<!\w)'[^']*'(?!\w)/`: on 13 sample message pairs it fixed both cases,
    for 0.1 µs a message more; a quoted value with an apostrophe inside (`'O'Brien'`) still splits.
- [ ] **T181** v2 replaces a UUID as a whole → REQ-188
  - Files: as T180
  - Test: one message with two different UUIDs gives one v2 fingerprint (fails before), in lower and upper case;
    v1 equals rc.1's recorded value; spec/docs checks that `docs/PUBLIC_API.md` names UUIDs, and what still splits
  - After: T180 (the same lines)
  - Done when: its specs → 0 failures; the benchmark as T180. Due before 1.0.0.
  - Draft: `ErrorNormalizer::PATTERNS[:uuid]`, replaced first.
- [x] **T182** A failed job stores references to records, not their columns → REQ-189
  - Files: lib/rails_error_dashboard/value_objects/error_context.rb, spec/value_objects/error_context_spec.rb, a new spec under spec/integration/ with a real model, docs/UPGRADING.md, _getting_started/upgrading.md
  - Test: a job given a user with a phone number fails; the row's `request_params` holds the user's GlobalID and not the phone number, in sync and async capture (fails before), also inside a hash or an array argument; an unsaved record (`perform_now`) stores its class name and the capture is kept; an object that isn't plain data (a Struct, a PORO) stores its class name; an Active Record relation is not loaded; plain arguments (strings, numbers, symbols, times, nested hashes and arrays) stay readable
  - After: researched 2027-01-01: a bounded walk, not `ActiveJob::Arguments.serialize` (its `_aj_*` keys, and custom serializers would run app code in the capture path) and not Sentry's (it walks any Enumerable, which loads a relation, and keeps an unsaved record whole): Hash and Array only, depth-capped as `EncodingSanitizer.scrub_deep` is; an object with `to_global_id` becomes its GlobalID string, or its class name when that raises (no id); nil, true, false, Numeric, String, Symbol and times stay as they are; anything else becomes its class name
  - Done when: its specs → 0 failures on SQLite, PostgreSQL and MySQL; UPGRADING says that rows stored before keep what they have until they are deleted. Due before 1.0.0.
  - Done 2027-01-02 (this pull request): a bounded walk over the arguments: a record is its GlobalID, an unsaved
    one or any other non-plain object its class name, a duration, a range of plain values and a class stay
    readable; 11 new examples failing before, 9 deliberate breaks; a real model in
    spec/integration/job_argument_references_spec.rb, sync and async. The walk: 0.012 ms for a record, a hash and
    an array; 0.37 ms for 100 records. UPGRADING says rows stored before keep what they have.
- [x] **T183** A failed Sidekiq job is stored as its own error → REQ-190
  - Files: lib/rails_error_dashboard/error_reporter.rb, lib/rails_error_dashboard/engine.rb, lib/rails_error_dashboard/integrations/sidekiq_job_context.rb (new), lib/rails_error_dashboard/value_objects/error_context.rb, spec/lib/rails_error_dashboard/error_reporter_spec.rb, spec/integrations/sidekiq_job_context_spec.rb (new), spec/value_objects/error_context_spec.rb, test/pre_release/ (a phase and template with a real Sidekiq process), bin/pre-release-test, docs/FEATURES.md and its Jekyll copy
  - Test: with a real Sidekiq and Redis, two unrelated retried jobs, plain and through Active Job, give two groups of their own classes and first app frames (fails before); `retry: false` is unchanged; on Sidekiq 7.3 and newer an interrupted iterable job's `Skip` stores nothing; on 7.2.4 a retried failure is stored as its own error; a job killed at shutdown (`Sidekiq::Shutdown`) stores nothing; a plain job stores its class, id, queue and retry count; no failure is stored twice; with Sidekiq not loaded nothing changes
  - After: researched 2027-01-01 (spec.md, REQ-190; /tmp/red-research/t183/NOTES.md): unwrap `Sidekiq::JobRetry::Handled` (and, before 7.3.0, `Skip`) to its cause at the top of `ErrorReporter#report`, compared by class name; return for `Skip` on 7.3.0 and newer and for `Sidekiq::Shutdown`; a Sidekiq server middleware, prepended, registered only when Sidekiq is loaded and only in the Sidekiq process, that puts job_class, jid, queue and retry_count (not the whole job) in `ActiveSupport::ExecutionContext` and skips jobs with a "wrapped" key; `Sidekiq::Context.current` for a class that doesn't load. A second pre-release run on Sidekiq 7.2.4
  - Done when: its specs and the pre-release phase → 0 failures, on Sidekiq 8.1 and 7.2.4. Due before 1.0.0.
  - Done 2027-01-02 (this pull request): ErrorReporter#report takes the cause of Handled (and of Skip before
    7.3.0) and stores nothing for Skip from 7.3.0 or Shutdown; a server middleware puts a plain job's class, id,
    queue and retry count in the execution context; an error the job reported itself isn't stored twice.
    bin/pre-release-test full_sidekiq (a real Sidekiq on Redis database 14): 10 of 43 before, 43 of 43 after, on
    Sidekiq 8.1.8 and 7.2.4 with Rails 8.1; CI runs it on both (test.yml, job sidekiq). An Active Job's user agent
    names its adapter (M8).
- [ ] **T184** v2 replaces the values in PostgreSQL's DETAIL line → REQ-191
  - Files: as T180
  - Test: three `RecordNotUnique` messages that differ only in the key's value give one v2 fingerprint, two
    constraints give two, a not-null violation's failing rows give one (fail before); an expression index's
    `Key (lower(email::text))=(...)`; v1 unchanged
  - After: T180; the messages taken from a real PostgreSQL (unique, foreign key, not null, check, exclusion)
  - Done when: its specs → 0 failures; the benchmark as T180. Due before 1.0.0.
- [ ] **T185** PostgreSQL's DETAIL values are redacted as params are → REQ-192
  - Files: lib/rails_error_dashboard/services/sensitive_data_filter.rb, spec/services/sensitive_data_filter_spec.rb,
    the guide that lists the shapes the filter recognises
  - Test: a stored unique-violation message hides a filtered column's value and keeps an unfiltered one's; a
    failing row's list is redacted whole; a cause chain's message too (fails before)
  - After: none
  - Done when: its specs → 0 failures. Due before 1.0.0.
- [ ] **T186** A page's JavaScript error fails its system spec → REQ-193
  - Files: spec/support/capybara.rb, spec/system/browser_options_spec.rb, whatever each uncovered error needs
  - Test: an example that raises a JavaScript error on a dashboard page fails (passes before); every system spec
    passes with the option on
  - After: T173 merged (the flash error would fail every page with a flash)
  - Done when: spec/system → 0 failures on SQLite, and the system specs' CI row green. Due before rc.4.
- [x] **T196** Records a host passes in a capture's context are stored as references → REQ-203
  - Files: lib/rails_error_dashboard/value_objects/error_context.rb, spec/value_objects/error_context_spec.rb, spec/integration/job_argument_references_spec.rb, docs/UPGRADING.md, _getting_started/upgrading.md
  - Test: `Rails.error.report` with a record in `params`, `additional_context` and `metadata` (and inside a hash or an array there) stores its GlobalID and not its columns, sync and async (fails before); an unsaved record and a Struct store their class names; `ActionController::Parameters` and plain hashes keep their values; the HTTP request's own params are unchanged
  - After: T182 (the walk, in #426)
  - Done when: its specs → 0 failures on SQLite, PostgreSQL and MySQL; UPGRADING names the change. Due before rc.4.
  - Done 2027-01-02: reproduced first (19 of 73 examples failed: a record in each key stored its phone number, and
    unpermitted Parameters or a bare record lost the error). ErrorContext walks the three keys with T182's walk,
    now reference_deep; a value that isn't a hash goes under its key, metadata's is dropped as API_REFERENCE says.
    9 deliberate breaks; SQLite, PostgreSQL and MySQL. Then, with async_logging on, LogError.call_async walks them
    before it redacts and queues: a record deleted before RED's job ran lost the error, and permitted Parameters
    reached the queue unfiltered (3 examples failing before, 4 deliberate breaks).
    A record given to LogError.call as current_user or user is queued as its id, resolved as a sync capture does:
    a deleted one lost the error too (2 examples failing before, 4 deliberate breaks).
    The id is resolved before every capture is queued, so Current.user's is kept through ManualErrorReporter and
    LogError.call, where the job found Current empty and stored none (1 example failing before, 6 deliberate breaks).
- [x] **T197** A Sidekiq process with fewer connections than threads is warned about → REQ-204
  - Files: lib/rails_error_dashboard/integrations/sidekiq_job_context.rb, lib/rails_error_dashboard/engine.rb, spec/integrations/sidekiq_job_context_spec.rb, docs/PRODUCTION.md, docs/TROUBLESHOOTING.md, _reference/troubleshooting.md, _getting_started/production.md
  - Test: a Sidekiq server starting with a concurrency above the pool's size logs one warning naming both numbers (fails before); equal or larger pool, no warning; outside a Sidekiq server or without Sidekiq, nothing; the check never raises; spec/docs checks that PRODUCTION and TROUBLESHOOTING say it
  - After: T183 (the middleware's registration, in #426)
  - Done when: its specs → 0 failures. Due before rc.4.
  - Done 2027-01-02: a Sidekiq :startup block compares config.total_concurrency (every capsule) with the size of
    the pool RED writes to, and logs one line through Logger.boot_warning; the cost it names
    follows async_logging and isolate_capture_writes. 10 deliberate breaks; seen in real Sidekiq 7.2.4 and 8.1.8
    processes, with a separate error database too. spec/docs/sidekiq_pool_docs_spec.rb checks both pages.
    Logger.boot_warning is new: seen by default, and silent at log_level :silent, which the configuration's
    warnings, OTel's and the unloaded frameworks' ignored too (boot_warnings_spec; 9 deliberate breaks).
- [x] **T203** Every line RED logs follows log_level → REQ-210
  - Files: each file in lib/ and app/ with a direct Rails.logger call, lib/rails_error_dashboard/logger.rb, a guard spec under spec/lint/, lib/generators/rails_error_dashboard/install/templates/initializer.rb, docs/guides/CONFIGURATION.md and its Jekyll copy, their specs
  - Test: the guard spec fails on any direct Rails.logger call in lib/ or app/ (fails before); per area, a failure's line is written by default and nothing at :silent (fails before); a line written by default before still is
  - After: T197 (Logger.boot_warning)
  - Done when: spec/lint, spec/docs and the changed specs → 0 failures. Due before rc.4.
  - Done 2027-01-02: 118 direct calls, and Solid Queue's check, which took Rails.logger as an argument, go through RED's
    logger. Logger.notice is new, with the maintainer's yes: for a line that isn't a failure but is seen by default, at
    warn or info level, nothing at :silent; 18 lines use it, deprecations included. Five debug lines now need
    enable_internal_logging (UPGRADING says so). spec/integration/log_level_failure_lines_spec.rb has an example for
    each line that changed level or became a notice and at least one an area; spec/lint/rails_logger_spec.rb lists 119
    places on the code before and none now. 48 deliberate breaks. AuditLogPlugin keeps its default logger, the host's.

## After the gate
Release steps, not tasks: each needs the maintainer's yes.

- Turn on "required reviewers" for the `rubygems` environment, with the maintainer as reviewer. Read the
  setting back.
- Run `bin/pre-release-test all` and the upgrade matrix on the rc.2 head.
- Merge a commit whose body has `Release-As: 1.0.0-rc.2`. The release PR body notes that a manual
  `gem push` now needs MFA.
- Merge the release PR, approve the `rubygems` deployment, and check RubyGems, the tag and the GitHub
  release, marked prerelease.
- Dispatch the demo's update workflow with `1.0.0.pre.rc.2`.
- If anything missed 2026-12-11, cut rc.3 by 2026-12-17 the same way.
- After about two quiet weeks, 1.0.0 with `Release-As: 1.0.0`, by 2026-12-31.
