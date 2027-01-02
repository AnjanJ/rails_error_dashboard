# Spec: 1.0 hardening (1.0.0-rc.2)

> Spec accepted at commit `4afd12db` on spec/hardening-1-0-rc2.
> Status: open
> Paths: lib/,app/,db/migrate/,config/locales/,spec/,test/pre_release/,bin/pre-release-test,bin/smoke-test,docs/,README.md,rails_error_dashboard.gemspec,_getting_started/,_guides/,_reference/,_features/,.github/workflows/,.shipkit/decisions/,.shipkit/research/,.shipkit/specs/_shipped/release-1-0-rc1/,.shipkit/specs/_shipped/deploy-shape-benchmark/

## Purpose
Fix every finding of the independent 1.0.0-rc.1 review that held up on verification, before 1.x freezes
the behaviour. The review's evidence and the maintainer's answers are in `intake.md`. 1.0.0-rc.2 ships by
2026-12-11; work not ready by then ships in an rc.3 by 2026-12-17. 1.0.0 follows two quiet weeks, by
2026-12-31.

## User stories
- As a Rails developer deploying with Capistrano, I want an error to stay one group across releases, so
  that every deploy doesn't reset triage and send fresh alerts.
- As a Rails developer, I want two different bugs in one file to be two groups, so that fixing one doesn't
  hide the other.
- As a Rails developer, I want an error reported inside a transaction or a read-only block to be kept, and
  RED never to wait on a starved connection pool, so that RED records what happened without slowing my app.
- As an operator, I want to know when RED fails to store an error, without my log getting my users'
  personal data or a flood of lines, so that a broken error store doesn't go unnoticed.
- As an on-call engineer, I want an alert that failed to send to be retried, so that one Slack outage
  doesn't cost me the alert.
- As a team lead, I want the dashboard to record who resolved or muted an error from our login, not from a
  text box, so that the audit trail can be trusted.
- As an operator with a busy error, I want to keep its occurrences for a set number of days if I choose,
  so that the table stays a manageable size.

## Requirements (EARS)

### Grouping v2
- **REQ-1.** The fingerprint shall use the first app frame's path relative to `Rails.root`, so one file
  loaded from two release directories gives one fingerprint.
- **REQ-2.** When choosing the first app frame, the fingerprint shall skip frames whose path starts with
  `<internal:`, frames under Ruby's own library directory, and a frame whose next frame has the same path
  and line (a C method reported at its caller's line). Amended 2026-11-20, before T3, by the C-frame check
  in `design.md`.
- **REQ-3.** The fingerprint shall include the first app frame's method name and shall not include its
  line number.
- **REQ-85.** When the first app frame is in a compiled template, the fingerprint shall use the frame's
  file alone, without the method ActionView compiles the template into.

  Added 2026-11-30, in PR 8 (T53), with the maintainer's yes, under the No Known Gaps rule. ActionView names
  that method `_<template path>__<String#hash>_<object id>` (actionview 7.1 to 8.1 alike), and `String#hash` is
  random per process: one error raised in a template got v2 `3048776bfdc49a04` in one process and
  `c868d064cd041f07` in another, and a new v2 in one process once its template cache was cleared
  (`tasks/scratch/pr8/t52/template_probe*.log`), so each view error would open a group per worker and per
  restart. rc.1's v1 used the file path only; this was new in rc.2, before its release.
- **REQ-4.** When the exception is a `NameError` (including `NoMethodError`), the fingerprint shall
  include the exception's `name`.
- **REQ-5.** When a capture finds no open group with its v2 fingerprint and finds one with its v1
  fingerprint, RED shall count the capture on that group and store the v2 fingerprint on it.
- **REQ-6.** When an async job or a storm flush enqueued by 1.0.0-rc.1 or earlier, carrying only the v1
  identity, is processed, RED shall count it under v1 as it did before.
- **REQ-7.** Where `custom_fingerprint` returns a value, the fingerprint shall be the same as in
  1.0.0-rc.1.
- **REQ-8.** `docs/PUBLIC_API.md` shall state that the default grouping recipe is stable for all of 1.x
  and that the v1 fallback is removed only in 2.0. [untested: prose, verified by reading]
- **REQ-62.** When a capture creates a new group and a group in the same application with the capture's
  v1 fingerprint has a linked issue, RED shall link the new group to that issue instead of creating
  another. Added 2026-11-21, during T4, with the maintainer's yes: without it, an rc.1 group with an issue
  that no lookup matches any more (outside the 24-hour window) gets a second issue on its first v2 capture.

### Grouping window
- **REQ-9.** While an open group's last occurrence is less than 24 hours old, a matching capture shall be
  counted on that group, however long ago the group was first seen.
- **REQ-10.** When an open group's last occurrence is 24 hours old or more, a matching capture shall start
  a new group.
- **REQ-11.** The storm flush and the duplicate-create retry shall match groups by the same rule as
  REQ-9 and REQ-10.
- **REQ-12.** `docs/PLUGIN_SYSTEM.md` and the glossary shall describe when a new group starts.
  [untested: prose, verified by reading]

### Defaults and release hygiene
- **REQ-13.** The README and the guides shall say that async capture is the installer's default and sync is
  the library's default, and shall state sync capture's measured cost against the 5 ms budget.
  [untested: prose, verified by reading]
- **REQ-14.** The gemspec shall set the metadata `rubygems_mfa_required` to `"true"`.
- **REQ-15.** If a capture's `user_id` is an integer outside the `user_id` column's range, then RED shall
  store the capture with a nil `user_id`.
- **REQ-16.** A fresh install shall create the `user_id` columns as bigint, unless the host sets
  `primary_key_type`.

### Host conditions
Amended 2026-11-20 by spike S1 (`.shipkit/research/host-conditions-spike.md`; the decision is "Captures
wait for the host's transaction, on the shared connection" in `design.md`). The maintainer read the evidence
and accepted these terms on 2026-11-20:
- **The switch:** `config.isolate_capture_writes`, default `true`. With `false`, RED writes as in
  1.0.0-rc.1: on the host's shared connection, inside whatever transaction and role the reporting thread
  is in, waiting up to the pool's own `checkout_timeout`.
- **RED's connection timeout:** `config.capture_connection_timeout`, in seconds, default `0.1`: the longest a
  capture waits to lease a connection from a pool it writes through.
- **The pools a capture writes through:** any pool the step checks a connection out of: RED's pool
  (`ErrorLogsRecord.connection_pool`, which is the host's own pool unless `use_separate_database` is on) for
  the sync write, and the queue's pool, when the queue keeps its jobs in a database, for the async enqueue.
  Amended 2026-11-25 (T30, with the maintainer's yes) from "the host's pool for the async enqueue": see
  design.md, the S1 decision's amendment.
- **A held pool:** in a test, every connection of the pool the step writes through is checked out by other
  threads, and the reporting thread holds none.
- **REQ-17.** If a capture is reported inside a host transaction or savepoint that rolls back, then the
  captured error shall still be stored, in sync and in async mode.
- **REQ-18.** While the host prevents writes (`while_preventing_writes`, or a reading role with
  `prevent_writes`), a capture shall still be stored, through the writing role.
- **REQ-19.** If the database refuses RED's write (the adapter raises `ActiveRecord::StatementInvalid` or a
  subclass of it, such as `ActiveRecord::ReadOnlyError`, on RED's INSERT or UPDATE), then the capture shall
  be dropped without raising into the host.
- **REQ-20.** If RED cannot lease a connection from a pool it writes through within
  `capture_connection_timeout`, then the capture shall give up after that one wait and shall not try again.
- **REQ-21.** If looking up or creating the application record fails on a connection timeout, then the
  capture shall not wait for a second connection.
- **REQ-22.** Where the host turns the host-condition handling off by config, captures shall be written as
  in 1.0.0-rc.1.
- **REQ-51.** When a capture is reported inside an open host transaction, RED shall write or enqueue it only
  after that transaction and every enclosing one have ended, and shall record the time it was reported as
  its occurrence time.
- **REQ-52.** While 100 captures already wait on one host transaction, RED shall drop any further capture
  reported inside it, without raising.
- **REQ-53.** Where an async capture's enqueue runs after the response, RED shall not wait for a connection
  on the request thread for it.
- **REQ-63.** If the queue adapter can't schedule a retry of a RED job, then RED shall end that attempt as the
  job's last and raise nothing into the code that enqueued or ran the job.
  Added 2026-11-27 (T36, with the maintainer's yes): `:inline`, and Resque without a scheduler, Sneakers and
  queue_classic, raise `NotImplementedError` from `enqueue_at`, and under `:inline` a job runs inside
  `perform_later`, on the thread that enqueued it. See design.md, the S1 decision's third amendment.

### Capture failures
Added 2026-11-20 by spike S2 (`.shipkit/research/silent-failures-spike.md`; the decision is "A failed capture
says so in one trimmed line per call site and failure class a minute" in `design.md`). The maintainer read the
evidence and accepted these terms on 2026-11-20:
- **A capture-path failure:** an exception RED rescues at any of these sites, as listed in the research file's
  Appendix A1:
  - the 32 capture-path `RailsErrorDashboard::Logger.error` sites;
  - the 4 in `FlushStormCounts`;
  - the worker's direct `Rails.logger` lines (`async_error_logging_job.rb:53` and `:59-60`,
    `application_job.rb:21-25`, `storm_flush_job.rb:36`).
- **The summary line:** one line at `error`. It names RED's call site, the failure's class, the reported
  exception's class when there is one, and how many failures with the same key it suppressed since the previous
  line. Its key is the call site and the failure's class.
- **The detail:** what those sites print in 1.0.0-rc.1, with the context as RED stores it, that is, filtered.
- **Unchanged:** the 16 dashboard-only `Logger.error` sites. A failure count on `/health` is not part of rc.2.
- **Amended 2026-11-27 (T33, with the maintainer's yes of 2026-11-26 and 2026-11-27):** the sites were counted
  again on `8ccdc73b`, with the research file's `census.rb`. T32 removed the two Context lines, so 30 of the 32
  remain. T30 added five, and they are capture-path failures too: the give-up in `LogError.enqueue_job` when the
  queue's pool has no connection in time, and `CaptureWriteGuard`'s `allow_writes`, `lease`, `resume` and `hold`.
  So is the worker's `AsyncErrorLoggingJob#retry_job` line. The line numbers above are rc.1's. `Gate.drain!` (at
  exit) and `PluginRegistry.register` (boot) stay outside, where the census put them.

- **REQ-54.** When a capture-path failure occurs while `log_level` is `:error`, `:warn`, `:info` or `:debug`,
  RED shall write the summary line for its key at most once per 60 seconds per process.
- **REQ-55.** The summary line shall contain no exception message, context, request param, URL, header or
  backtrace.
- **REQ-56.** While `log_level` is `:silent`, RED shall write no line for a capture-path failure.
- **REQ-57.** Where `enable_internal_logging` is true and `log_level` is `:debug`, RED shall also write the
  detail of every capture-path failure.
- **REQ-58.** `log_level` shall default to `:error`, in the library and in the installer's template.
- **REQ-59.** RED shall not write a capture's unfiltered request params or unfiltered request URL to the host's
  log, at any `log_level`.
- **REQ-60.** `AsyncErrorLoggingJob` and `StormFlushJob` shall not have their arguments logged by Active Job.
  When a RED job's retries run out, RED's log line shall name the job's class and id, not its arguments.
- **REQ-61.** `docs/guides/CONFIGURATION.md`, the installer's template and the upgrade notes shall say three
  things: error lines need only `log_level`; `enable_internal_logging` gates only the more verbose levels; and an
  existing install keeps the `:silent` its initializer sets.
  [untested: prose, verified by reading]

### Data lifecycle
A **live** group, here, is one the retention job does not expire: `retention_days` is nil, or the group
was last seen less than `retention_days` ago (`RetentionCleanupJob.expired_scope`).
- **REQ-23.** Where `occurrence_retention_days` is set, the retention job shall delete, in batches, the
  occurrences older than that many days, from groups that are still live.
- **REQ-24.** While `occurrence_retention_days` is nil (the default), the retention job shall delete no
  occurrence of a live group.
- **REQ-25.** When occurrences are deleted by age, the group's `occurrence_count`, `first_seen_at` and
  `last_seen_at` shall not change.
- **REQ-64.** When occurrences are deleted by age, the number of events the dashboard counts on any day, and
  in any time window that starts on a 15-minute boundary, shall not change.
  Narrowed 2026-11-28, during T17: a deleted occurrence's event keeps the 15-minute bucket it fell in, as a
  storm-shed event does. A window that starts between two boundaries, such as the Overview's 30 days back
  from now, can gain or lose the events of the 15 minutes at its start. Days start on a boundary.
- **REQ-65.** If `occurrence_retention_days` is set to anything but a whole number of 1 or more, then RED
  shall refuse to boot.
- **REQ-66.** Where `enable_baseline_alerts` is on, RED shall boot without a warning about
  `occurrence_retention_days`, because baselines count the deleted occurrences' events (REQ-73).

  Amended 2026-11-30, in T40, as REQ-73's note said it would be. It read: "Where `enable_baseline_alerts` is
  on and `occurrence_retention_days` is under 84, RED shall warn at boot that baselines count the deleted
  weeks as quiet."

  REQ-64 to REQ-66 were added 2026-11-28, before T17, with the maintainer's yes. Occurrence rows are the
  per-event timestamps of the dashboard's window counts (`Queries::EventVolume`) and of the baselines
  (`Services::BaselineCalculator`, 4 and 12 weeks). A probe showed that deleting a live group's occurrences
  older than 7 days took its 30-day count from 3 to 1 when the group was first seen 60 days ago, and moved
  the deleted events onto the first-seen day when it was first seen 20 days ago. See design.md, the
  retention decision's amendment.
- **REQ-26.** While `retention_days` is set and an error last seen more than `retention_days` plus 2 days
  ago still exists, the dashboard shall show a banner that names the retention job.
- **REQ-27.** When a user deletes errors in a batch, RED shall delete them and their dependents in batches,
  without loading each row.
- **REQ-28.** When a batch delete completes, RED shall dispatch `on_errors_batch_deleted` with the deleted
  ids.
- **REQ-73.** Baselines shall count the events in event-count buckets as well as occurrence rows.

  Added 2026-11-29, with the maintainer's yes, under the No Known Gaps rule (CLAUDE.md). Baselines count
  occurrence rows only (`baseline_calculator.rb:84-98`), so storm-shed events and the events of occurrences
  deleted by `occurrence_retention_days`, which REQ-64 keeps in buckets, are missing from them. REQ-66's boot
  warning goes when this lands, and REQ-66 is amended with it.

### Notifications
- **REQ-29.** If a notification channel's send fails on a timeout, a refused connection, HTTP 429 or an
  HTTP 5xx, then its job shall raise so the job's retry runs.
- **REQ-30.** If a notification channel's send fails in any other way, then its job shall log the failure
  and finish without raising.
- **REQ-31.** When a notification job's retries are used up, RED shall release the notification's
  cooldown claim.
- **REQ-32.** Every webhook post shall carry a delivery id that is the same on every retry of that post.
- **REQ-33.** `docs/WEBHOOKS.md` shall say deliveries are at-least-once and how to drop duplicates by the
  delivery id. [untested: prose, verified by reading]
- **REQ-34.** When an issue creation fails, the issue-creation circuit breaker shall count one failure.
- **REQ-35.** When an issue creation fails because the error already has an issue or because issue
  tracking is not configured, the job shall not retry, in any locale.

### Audit actor
- **REQ-36.** Where the actor setting is configured, resolving, muting and their batch forms shall record
  the name the setting returns and ignore a name typed in the form.
- **REQ-37.** While the actor setting is not configured, or returns nil, those actions shall record the
  typed name and mark it as unverified.
- **REQ-38.** If the actor setting raises, then the action shall complete with the typed name marked as
  unverified.
- **REQ-39.** The error page shall show an unverified name marked as unverified.
- **REQ-67.** Where the actor setting is configured, the resolve and mute forms shall say that the signed-in
  user is recorded, and shall not ask for a name.
- **REQ-68.** When resolving or muting records a name, the comment the action writes and the resolution
  callbacks it calls shall carry that same name.
- **REQ-69.** When an error is unmuted, RED shall clear the muting name's verified mark with the name.

  Amended 2026-11-28, before T20, with the maintainer's yes. Assigning is out of REQ-36 to REQ-39: the
  assign form's name is who should investigate ("Assign To", "Who should investigate this error?",
  `_modals.html.erb:53-55`), not who acted, so recording the signed-in user there would let users assign
  errors only to themselves. The user story names resolving and muting. REQ-67 to REQ-69 were added at the
  same time: with the setting on, the resolve form required a name it then ignored, and the name reached
  comments and callbacks by another path. See design.md, the audit actor decision's amendment.
- **REQ-72.** When an error is resolved through a status change, RED shall record who resolved it as
  resolving does (REQ-36, REQ-37), and the resolution callbacks shall carry that name, not the assignee's.
  The comment a status change or a snooze writes shall carry the name `dashboard_actor` gives, or "System"
  when it gives none.

  Added 2026-11-29, with the maintainer's yes, under the No Known Gaps rule (CLAUDE.md). A status change to
  "resolved" sets `resolved` and `resolved_at` only (`update_error_status.rb:64-69`), and passes the
  assignee to the resolution callbacks (`:51`). Who assigned an error stays unrecorded: that was decided on
  2026-11-28 (above), and it is not a gap.

  Amended 2026-11-29, before T39, with the maintainer's yes: the comments. A status change's comment and a
  snooze's carried the assignee's name (`update_error_status.rb:41`, `snooze_error.rb:36`), and neither form
  asks who acted.

### Dashboard and queries
- **REQ-40.** The keyboard shortcuts shall ignore a key pressed with Cmd, a letter pressed with Ctrl or Alt,
  and a symbol pressed with Ctrl but not Alt.

  Amended 2026-11-29, before T22, with the maintainer's yes. It said "a key pressed with Ctrl, Cmd or Alt".
  Some layouts type a shortcut's symbol with AltGr (Ctrl+Alt on Windows) or Option (Alt on macOS): Brazil's
  ABNT2 types `/` and `?` with AltGr on keyboards without its extra key. A symbol with Alt is typing, not a
  command. Corrected the same day, with the maintainer's yes: this note first gave the error page's `[` and
  `]` as the reason, but that handler had been dead since the v0.6.0 redesign removed the section bar it
  served (`9f0e9a94`); T22 deletes it.
- **REQ-41.** The keyboard shortcuts shall ignore keys typed into a `<select>`.
- **REQ-42.** Where the host's request has a CSP nonce, every `<style>` element on a dashboard page,
  including those its scripts add, shall carry it.

  Amended 2026-11-29, before T23, with the maintainer's yes. It named the layout's `<style>` only. A probe in
  headless Chrome under a host policy with a nonce on `script-src` and `style-src` (`tasks/scratch/pr8/`)
  found a second one in `errors/overview.html.erb`, and the line-numbers plugin's, which a script adds and
  which draws the source viewer's line numbers. See design.md, the content security policy decision's
  amendment.
- **REQ-43.** Dashboard responses shall carry a content security policy that allows the dashboard's
  inline `style` attributes, and responses outside the dashboard shall keep the host's policy unchanged.
- **REQ-44.** The MTTR statistics shall be computed in the database without loading error rows.
- **REQ-45.** The error list's filter options shall be cached per application for at most 5 minutes, and
  cleared by the dashboard's own write actions. Capture does not clear them: by design, capture does no
  cache work (`error_log.rb:106-108`).
- **REQ-46.** Local-variable capture shall skip a frame because of where it is (outside `Rails.root`, in a
  gem, or in RED), not because its path contains `/ruby/` or `rails_error_dashboard`.
- **REQ-47.** The three built-in plugins shall describe themselves as examples.
- **REQ-82.** The error page's backtrace, the issue body and `ErrorHashGenerator.from_attributes`'
  significant frames shall tell Ruby's and gems' frames from the app's by where the file is (Ruby's library
  directories, gem directories), not because its path contains `/ruby/` or `gems/`, and the error page shall
  tell Rails' own frames from other gems'. For a frame under `Rails.root`, the stored backtrace, the v2
  identity and the storm gate's key shall look for gem and Ruby directories only below the root.

  Added 2026-11-29, before T26, with the maintainer's yes, under the No Known Gaps rule (CLAUDE.md). For an
  app under `~/code/ruby/shop`, `BacktraceParser` called every app frame Ruby's (no View Source, no app
  frames) and `ErrorNormalizer` kept no frame (`tasks/scratch/pr8/ruby_path_probe.log`). An app whose frames'
  paths don't contain `/ruby/` keeps its `from_attributes` hashes; one whose app frames do gets new groups for
  those errors, once.

  Amended 2026-11-30, in T50, with the maintainer's yes (twice), under the No Known Gaps rule. Gems' frames
  too: for an app under `/home/me/gems/shop`, `BacktraceParser` called every frame a gem's and
  `ErrorNormalizer` kept none (`tasks/scratch/pr8/t26/gems_probe.log`). The capture path too: since #115,
  `BacktraceProcessor.shorten_gem_path` stored that app's frames as `gems/shop/app/...`, so View Source looked
  under `Rails.root/gems/shop/`, and `ErrorHashGenerator.foreign_frame?` gave its v2 identity no app frame
  (`tasks/scratch/pr8/t50/probe_readers_head.log`). Rails' frames, which the error page has labelled gems'
  since 5e2d195c because the gem check ran first. `from_attributes` also skips `<internal:` frames, which
  Ruby 3.2 to 3.4 put in backtraces (`tasks/scratch/pr8/t50/internal_frames.log`): it counted them among its
  three frames while they added nothing. So its hash changes, once, for a crash whose first frames include
  one (and for a row created without a hash whose stored frames include Ruby's `ruby/3.4.0/...`, which it
  didn't recognise without a leading slash), and v2's for an app whose own path contains `/gems/`. Every other app keeps its v2 hashes byte for
  byte, and its stored frames too, but for those in its own `lib/ruby/` directory, which were stored as
  Ruby's (`ruby/...`) and now keep their path. `ErrorHashGenerator.call` (rc.1's v1) is unchanged: it must
  reproduce rc.1's hash.
- **REQ-84.** `ErrorHashGenerator.from_attributes`' significant frames shall carry each frame's method on every
  supported Ruby, as Ruby 3.3 writes it (`block in total`, without 3.4's `Order#` owner), and shall count a
  compiled template's frame, whatever its file's extension, by its file alone (REQ-85).

  Added 2026-11-30, in T50, with the maintainer's yes, under the No Known Gaps rule. `extract_file_and_method`
  reads only the backtick quotes of Ruby 3.3 and earlier, so on 3.4 and later a frame is its file alone and
  two crashes in different methods of one file, with one message, share a group
  (`tasks/scratch/pr8/t50/probe_readers_head.log`). Ruby 3.3's hashes don't change; 3.4's and later change
  once, in the same release as REQ-82's, and a later Ruby upgrade no longer changes them.

  Amended 2026-11-30, in PR 8, with the maintainer's yes: frames of any extension. `extract_significant_frames`
  picks its lines before it drops those whose file doesn't end in `.rb`, so a template's frame (`.erb`,
  `.haml`), `bin/rails` or `-e` took one of the three places and added nothing: errors in
  `orders/show.html.erb` and `invoices/show.html.erb` under one controller had the same frames
  (`tasks/scratch/pr8/t50/probe_non_rb.log`). So the hash also changes, once, on Ruby 3.3, for a trace
  whose first frames include one.

  Narrowed 2026-11-30, in T52, with the maintainer's yes: a compiled template's frame only. Counted by its
  file, a binstub's frame put a machine's path in the hash: one boot crash gave
  `/home/ana/.rbenv/versions/3.4.5/bin/bundle:load` on one machine and `/home/ben/...` on another
  (`tasks/scratch/pr8/t52/probe_binstubs.log`). Other lines whose file isn't a `.rb` one (a binstub, `-e`)
  keep rc.1's handling: they take a place and add nothing.

### Migrations
- **REQ-48.** On PostgreSQL, when `index_error_logs_on_group_identity` is invalid or missing, a migration
  shall build it, and running that migration again shall change nothing.

  Amended 2026-11-29, in T28, with the maintainer's yes: "or missing" was added. A concurrent build that
  fails before PostgreSQL registers the index (a lock timeout while it waits for the table, a deploy killed
  meanwhile) leaves none, and a repair that acted only on an invalid index then recorded success with no
  index.
- **REQ-49.** Every migration added after 1.0.0-rc.1 that adds an index to an existing RED table shall
  build it concurrently on PostgreSQL, and with `ALGORITHM=INPLACE, LOCK=NONE` on MySQL.

  Amended 2026-11-29, before T38, with the maintainer's yes: the MySQL half was added. A plain
  `ALTER TABLE ... ADD INDEX` lets MySQL pick a copy or a shared lock when it can't build online, and either
  blocks every write to the table, captures included; with both clauses MySQL refuses instead.
- **REQ-70.** When `20260915000001` merges duplicate error groups, it shall move every row that points at a
  losing duplicate to the survivor, or merge it there, and a merge that fails shall change no count.

  Added 2026-11-29, in PR 9, under the maintainer's No Known Gaps rule (CLAUDE.md). A probe ran this
  migration's merge on today's schema: see design.md, the repair decision's first amendment.
- **REQ-71.** On MySQL, RED shall allow at most one unresolved group per application, error hash,
  environment and group window, as the partial unique index does on PostgreSQL and SQLite, after merging
  the duplicates a host already holds.

  Added 2026-11-29, with the maintainer's yes, under the No Known Gaps rule (CLAUDE.md). `20260915000001`
  skips the index on MySQL, which has no partial indexes, so `FindOrIncrementError`'s `RecordNotUnique`
  retries never fire there. The design is decided before any code.
- **REQ-79.** When a dashboard user assigns a resolved error or moves it to "new", or an issue-tracker
  webhook reopens it, and an unresolved error already holds its group identity, RED shall leave both errors
  unchanged. The dashboard shall show a message that names the unresolved error and links to it; the webhook
  shall log one line that names it and answer 200.

  Added 2026-11-29, before T38, with the maintainer's yes, under the No Known Gaps rule (CLAUDE.md). Both
  commands raised `ActiveRecord::RecordNotUnique` there, and the dashboard answered HTTP 500 with the
  database's message (reproduced on PostgreSQL; see design.md's decision for REQ-79). Amended the same day,
  with the maintainer's yes: the webhook, which logged the database's message.
- **REQ-80.** When a capture gives a group the capture's environment and an unresolved group already holds
  the identity that would make, RED shall count the occurrence on that unresolved group.

  Added 2026-11-29, with the maintainer's yes, under the No Known Gaps rule. `increment_existing` raised
  `RecordNotUnique` and the occurrence was lost (reproduced on SQLite and PostgreSQL:
  `tasks/scratch/t38/env_probe.log`). A host gets there from reopened pre-0.12 history, whose group window
  stays NULL.
- **REQ-81.** When `BackfillEnvironments` would give an error an environment that an unresolved error with
  its identity already holds, it shall leave that error unchanged, fill in the rest, and report how many it
  left.

  Added 2026-11-29, with the maintainer's yes, under the No Known Gaps rule. The task raised
  `RecordNotUnique` part-way, with the rows before it already changed (reproduced on SQLite and PostgreSQL).

### Chaos
- **REQ-50.** The pre-release chaos tests shall cover a deploy from two release directories, a report
  inside a transaction that rolls back, a report inside a write-prevented block, and a report with the
  connection pool held, on SQLite, PostgreSQL and MySQL, each under Rails 7.2, 8.0 and 8.1.

### Known gaps
- **REQ-74.** Each line RED logs shall carry the "[RailsErrorDashboard]" prefix once.
- **REQ-75.** Each guide's Jekyll copy shall carry every section of its docs/ page.
- **REQ-76.** The REQ-52 test shall prove its claim without depending on when Ruby's garbage collector runs.
- **REQ-77.** The intermittent sync-app phase E chaos failure seen in PR 5 shall be reproduced and its cause
  fixed, in RED or in the test.
- **REQ-78.** RED shall carry none of these known defects: `CreateIssueJob`'s unreachable
  `rescue ActiveRecord::RecordNotFound`, SimpleCov's `add_filter` deprecation, or a spec citing its slug and
  REQ numbers apart.

  Amended 2026-12-07, with the maintainer's yes: its last two defects, the repository's records, moved to
  REQ-88, as prose no test can check (the shipkit reviewer found them untested in PR 13).

  Added 2026-11-29, with the maintainer's yes, under the No Known Gaps rule (CLAUDE.md). Found in code at
  `e6e29742`: `logger.rb:120` adds the prefix, and at least 20 calls in 10 files pass it again;
  `_guides/notifications.md` lacks `NOTIFICATIONS.md:606`, "Muting Notifications for Specific Errors";
  `capture_write_guard_spec.rb:103` calls `GC.start`; `Commands::CreateIssue` rescues `RecordNotFound`
  itself (`create_issue.rb:67`), so `create_issue_job.rb:53` can't run; `spec/spec_helper.rb:7-8`.
- **REQ-83.** The docs shall name the oldest MySQL and MariaDB versions RED supports, and `20261129000001`
  shall be proven on each.

  Added 2026-11-29, with the maintainer's yes, under the No Known Gaps rule. No doc names a version, CI runs
  `mysql:8.4` only and has no MariaDB job, and T38's migration was probed on MySQL 8.4.13 and MariaDB 11.4.14
  only. The maintainer picks the versions in T51.
- **REQ-86.** When RED imports a crash file, it shall store and hash the crash's backtrace shortened as other
  captures' are, relative to the crashing process's `Rails.root`.

  Added 2026-11-30, in PR 8's T52, with the maintainer's yes, under the No Known Gaps rule. The import stores
  the backtrace as written, full paths and all (`crash_capture.rb:224`), so `from_attributes` hashed a boot
  crash's `config/` and `lib/` frames with `/srv/shop/releases/<timestamp>/` in them and each Capistrano
  deploy opened a new group for one crash (`tasks/scratch/pr8/t52/probe_release_dirs.log`). A crash file
  written before carries no root and is imported as before.
- **REQ-88.** The repository's records shall match it: PROJECT_MAP.md, ROADMAP's "Next up", and no finished
  spec left open while later work changes its paths. [untested: prose, verified by reading]

  Split from REQ-78 on 2026-12-07, with the maintainer's yes. Read at `977b12ce`: PROJECT_MAP refreshed from
  the repository; ROADMAP's "Next up" from GitHub that day (#178 closed, rubytoolbox/catalog#1033 open, the
  demo on 1.0.0.pre.rc.1); release-1-0-rc1 and deploy-shape-benchmark checked requirement by requirement and
  moved to `_shipped`. `spec/docs/project_records_spec.rb` guards two parts of it: the paths PROJECT_MAP
  names exist, and every shipped spec says so.
- **REQ-87.** While the host's database is MariaDB, when RED counts the host app's users for user impact, a
  count too slow for the limit shall be ended by the database itself, as on MySQL.

  Added 2026-12-07 under the No Known Gaps rule (CLAUDE.md), found by T51's full suite on MariaDB 10.11.20; the
  maintainer is told in PR 13. RED bounds the count on MySQL with the `MAX_EXECUTION_TIME` optimizer hint
  (host-safety-0-18/REQ-8), which MariaDB ignores: the count ran to its end
  (`spec/helpers/user_model_detector_spec.rb`, got 1 where nil was due).
- **REQ-89.** The specs that prove REQ-20's bound shall check the timeout the lease hands to Rails' checkout,
  and shall time the wait only against the longer wait the bound replaces, so that a thread woken late
  doesn't fail them.

  Added 2026-12-08, with the maintainer's yes, under the rule that a failing test stops everything. Main's
  Tests run on `2503faf0` failed on its Ruby 3.4 / Rails 7.2 row: `host_conditions_spec.rb:562` took 0.2296 s
  against a window of 0.095 to 0.15 s (seed 2016). In CI's order, locally, it took 0.108 s. On the efficiency
  cores (`taskpolicy -c background`) all ten such examples failed, at 0.165 to 0.30 s, with no GC inside any
  timed block, a bare lease included: the waiting thread woke late.
- **REQ-90.** When an example that runs inside the cleaner's transaction starts or ends with RED rows
  committed, the example shall fail, naming the tables.

  Added 2026-12-08, with the maintainer's yes, under the same rule. Main's Tests run on `8ccdc73b` failed on
  its mysql row: three `flush_missing_translations_spec` examples (seed 65499), reproduced exactly at that
  commit. `failure_log_privacy_spec.rb:82` renamed RED's table inside the transaction; MySQL commits DDL
  implicitly, so the example's `Dummy` application stayed committed and was seen by the 2,185 examples after
  it. #383 made that file `:non_transactional`. Nothing caught it at its source.
- **REQ-91.** When the release workflow has published the gem, its publish job shall pass.

  Added 2026-12-08, with the maintainer's yes; due before 1.0.0. 1.0.0-rc.2's publish job pushed the gem and
  then failed: `rubygems-await` 0.5.4, run by `rubygems/release-gem` v1.4.1, crashed under Bundler 4.1.1
  (`NoMethodError` on `dependencies`) until it timed out, and `smoke-test` was skipped. release-gem v1.4.2
  waits without it; dependabot's #380 moves the pin to v1.5.0.
- **REQ-92.** A gem the release workflow publishes shall carry its sigstore attestation on RubyGems.
  [untested: checked on RubyGems after the next release]
  Checked 2027-01-01: `/api/v1/attestations/rails_error_dashboard-1.0.0.pre.rc.3.json` holds one sigstore bundle
  (`application/vnd.dev.sigstore.bundle.v0.3+json`); rc.2's holds none.

  Added 2026-12-08, with the maintainer's yes; due before 1.0.0. Both release candidates were pushed without
  one: `sigstore-cli` 0.2.3 failed on json 3.x (`unknown keywords: allow_blank, create_additions,
  allow_infinity`, rc.1 on json 3.1.0, rc.2 on 3.2.0), and release-gem retried the push without it.

  Cause found 2026-12-09: release-gem (v1.4.1 and v1.5.0 alike) signs with `gem exec sigstore-cli:0.2.3` in an
  environment cleared of the bundle, and that command reads Ruby's own gem directory, where the publish job's
  `bundle install` had put json 3.2.0. protobug 0.1.0's `decode_json` passes json 3 options it rejects
  (protobug #333 and #334, open; no fixed sigstore release). Reproduced on Ruby 3.4.12 with rc.2's runtime
  bundle; with the bundle in `vendor/bundle`, the signer loads Ruby's json 2.9.1 and parses the trusted root.
- **REQ-93.** When `bin/smoke-test` checks that the dashboard references a CDN asset, the check shall pass only
  on that asset's jsDelivr URL (its npm package and file), and its name shall say which asset it is.

  Added 2026-12-10 under the No Known Gaps rule, found reading the smoke test run against the rc.2 demo
  (run 48614392483): "Test 14: Bootstrap CSS referenced" looks for the word `bootstrap` anywhere on the
  overview page. RED dropped Bootstrap CSS in v0.6.0; the word comes from the Bootstrap JS bundle, Bootstrap
  Icons and inline `bootstrap.Modal` calls, so the check passes whatever the layout loads.
- **REQ-94.** When a `bin/smoke-test` check fails, the script shall run every later check, print the results
  summary and exit 1, and the folder of fetched pages it names in that summary shall still exist; when every
  check passes, it shall remove that folder.

  Added 2026-12-11 under the No Known Gaps rule, found while building T60; the maintainer is told. The
  script ran under `set -e`, so the first failing check ended the run: the checks after it never ran and
  no summary printed (a page missing only the Bootstrap JS tag stopped at Test 14 of 16). The summary's
  "Check test artifacts in" named a folder the exit trap had already deleted.

### Query loops
Added 2026-12-24 for rc.3, from discussion #402 (a user ran Prosopite against rc.2, and Bullet before it)
and the audit of the whole gem that followed. Confirmed by the maintainer on 2026-12-24.
What was measured, and why this shape, is in design.md, "Decision: Query loops become grouped queries, and
specs that scan every page keep them out".

- **REQ-95.** While it renders a dashboard page, RED shall run a number of SQL statements, catalog queries
  included, that does not grow with how many platforms, app versions, git SHAs, error types, users,
  applications, comments or stored rows there are beyond the page's own page size.

  Measured 2026-12-24 with 2 and then 5 of each: Overview 77 → 138 statements (catalog 12 → 28), Platform
  Comparison 50 → 113 (11 → 26), Correlation 41 → 80, Analytics 64 → 79, User Impact 14 → 20. The other 19
  pages measured stayed flat; the live-updates stream was not measured.

  Amended 2026-12-29, after the pre-release audit: the eight pages that read breadcrumbs or system health
  row by row (Deprecations, N+1 Queries, Cache Health, Job Health, Database Health, Action Cable, Active
  Storage, LLM Health) read the window's error rows 500 at a time, so they run one SELECT more for each 500
  rows. That paging stays: it keeps a page's memory to one batch, and the counts cover every row. It is
  the exception to this requirement, named in the guide (REQ-103). The suite seeded 2 and 5 rows and
  never reached a second batch; at 1,674 rows each page ran 3 statements more.
- **REQ-96.** When a host runs Prosopite or Bullet in raise mode, no dashboard page shall raise. One request
  to a dashboard GET route shall run no statement twice from one call site with only its values changed
  (Prosopite's N+1), shall load no association row by row, and shall preload no association it doesn't read.

  Today Prosopite reports 13 to 21 N+1 groups on each of Overview, Platform Comparison, Correlation and
  Analytics, and one on User Impact and on the error list. Bullet reports the error list (`application`
  loaded per row when two applications are listed) and the error page (`parent_cascade_patterns` and
  `child_cascade_patterns` preloaded, never read).

  Amended 2026-12-29: with 1,000 or more rows in the window, Prosopite reports the 500-row paging of the
  eight pages in REQ-95's amendment (the second and later batches are one statement from one line). Those
  pages shall raise in no host that allows the paths the guide lists, and the guide shall list them. RED's
  own code shall not refer to Prosopite: it stays a development and test gem of RED's (discussion #402).
- **REQ-97.** Every GET route the engine draws shall be in the tests for REQ-95 and REQ-96, and a route
  that is in neither shall fail them, so a new page cannot ship unchecked.
- **REQ-98.** While a job, a flush command or a batch action works through N entries, the number of SELECT
  and catalog statements it runs shall not grow with N. The exception is a locked re-read whose reason is
  written beside it; a write per entry stays where the code says why it needs one (an atomic increment, a
  savepoint, a per-row result).

  It covers the baseline calculation, cascade detection, the digest, the three tracker flushes (missing
  translations, Rack::Attack events, swallowed exceptions), the storm flush, occurrence retention, the
  crash import, batch mute, resolve and unmute, and the rake tasks that walk rows. Measured 2026-12-24, per
  extra entry: baselines +7 SELECT and +4.5 catalog per (error type, platform) pair; cascades 4 SELECT and
  2 writes per pair; the flushes 1 SELECT per key (2 for swallowed exceptions); the storm flush 4 SELECT
  and about 2 catalog per new fingerprint; batch mute with a reason 1 SELECT per row.

  Amended 2026-12-29, after the pre-release audit, with two exceptions the guide names (REQ-103):
  `in_batches` paging, one SELECT for each batch of 1,000 (retention, the backfills, the encoding scrub and
  the rake tasks), which keeps memory to one batch; and the crash import's three locked group lookups for
  each crash file, which are the capture's own (REQ-99), one capture per file.
- **REQ-99.** A capture shall run no SELECT for a row it already holds. With default settings a new error
  shall take at most 4 SELECTs (5 when it carries a user id) and a recurrence at most 3.

  Measured 2026-12-24: 5 and 3. The fifth loads the application again to validate `belongs_to`, though
  `FindOrCreateApplication` has just returned it. The cached-id check and the three locked group lookups
  stay as designed: the check stops a capture being dropped when the cached application row is gone, and
  the lookups are three exclusive states read under a lock, in priority order.
- **REQ-100.** Where a comment is created through `error.comments`, RED shall not load the error again to
  validate it.

  `has_many :comments` passes `foreign_key:`, which turns off Rails' automatic inverse on 7.2, 8.0 and 8.1,
  so mute, snooze, status change, add comment and batch mute each reload the parent.
- **REQ-101.** When two flushes add to the same stored Rack::Attack or swallowed-exception counter at once,
  the stored count shall be the sum of both.

  Added under the No Known Gaps rule, found by the audit; the maintainer is told. Both commands read the
  count, add in Ruby and save, so one flush can overwrite the other's; `FlushMissingTranslations` already
  adds in the database for this reason. It shares a fix with REQ-98: the UPDATE that adds is also the read.
- **REQ-102.** RED's models shall run the same statements whatever `load_defaults` the host uses.

  Added under the No Known Gaps rule, from reading Rails' source. Measured 2026-12-26 (T80), in a process
  booted with `belongs_to_required_validates_foreign_key` true (a host on `load_defaults` below 7.1) and
  one booted with current defaults: a recurring capture read the application twice against once, each row
  of a batch action once against never, a storm flush once for each group it reopened. The requirement
  stands.
- **REQ-103.** The guides shall say what a host that runs Prosopite or Bullet can expect on RED's pages and
  jobs, and name every statement RED repeats on purpose.

  Amended 2026-12-29: the guide said every page "runs the same statements whatever the amount of data",
  that a host could open the dashboard in raise mode, and that what retention and the rake tasks read
  "does not grow"; the pre-release audit showed all three false past one batch. Its allow-list shall cover
  every repeat it names, and the suite shall show that the list silences each one, past the batch size.
- **REQ-104.** An error's `user`, and an occurrence's, shall be the host's user for its `user_id`: a row of
  the model named in `config.user_model`, whatever that model is called, or of `::User` when the setting
  is left unset. Where the host has no such model, where the name set can't be found, or where the class
  is not an Active Record model, `user` shall be nil. Asking an error for its user or its user's e-mail
  shall never raise.
  The pages that list users shall read their e-mails from the same model: the one named in the setting,
  or `::User` when it is unset (added 2026-12-26: they read the setting only, so a host that left it unset
  saw "User #7" on the lists while the error page showed that user's e-mail).

  Added under the No Known Gaps rule, 2026-12-26. `ErrorLog` overrides `belongs_to` to give `:user` the
  class in `config.user_model`, but the override is defined at the end of the class, after
  `belongs_to :user` has run, so it never applies; and the association is defined only where a `::User`
  constant exists. Reproduced: in a host with no `::User` (the dummy app is one),
  `SlackPayloadBuilder` calls `error_log.user` and raises NoMethodError for every error that has a user
  id. The job rescues it and logs one line, so the Slack alert for that error is never sent.

  RED's guess at a model when the setting is unset (`Account`, `Member`, `Person`) is not used here: a
  `user_id` is not an account's id, and a guessed model would show another record's e-mail.
- **REQ-105.** The chaos tests shall wait for a server they start until it answers, its process has
  exited, or a deadline long enough for a production boot on a loaded machine has passed. They shall not
  fail an app because a fixed wait ran out while the server was still booting.

  Added under the No Known Gaps rule, 2026-12-27. `bin/pre-release-test` waited 3 seconds, looked,
  waited 5 more, looked, and reported "Server failed to start". On rc.3's release head, with the machine
  under other work (load average over 100), one app of seven failed that way; its server log ended at
  "application starting in production".
- **REQ-106.** No example's result shall depend on when in a second, an hour or a day it runs, or on how
  fast the machine running it is, unless speed is what the example tests and its bound is set by what it
  must tell apart (REQ-89's rule), not by a guess at the runner.

  Added under the No Known Gaps rule, 2026-12-27, after a read of every CI failure since 2026-10-15. Two
  failures went green later with no fix: `live_stream_token_spec.rb:54` on main (run 41114542069), whose
  token expired 599 seconds on when the second turned between issue and travel, and
  `variable_serializer_spec.rb:738` (run 42094206785), a 25 ms limit beside the flag that was the real
  check. The same read found the throttler's "44 or 45 minutes", loosened to fit the same truncation.
- **REQ-107.** No example shall leave state behind that changes another example's result. An example that
  pretends a column isn't migrated shall throw away, once it is over, what Rails built from that pretence.

  Added under the No Known Gaps rule, 2026-12-27. `latest_group_by_type_spec.rb:93` failed on main
  (`57198e59`, seed 63752) and on #413 (seed 50647): two columns it never selected appeared on its
  records. `audit_actor_spec.rb`'s pre-migration example stubbed `ErrorLog.column_names`, and when it was
  the first to load a record after a column reset, ActiveRecord's memoized `attributes_builder` kept the
  two hidden columns as defaults for every record loaded after it. Twelve examples stubbed column_names
  the same way.
- **REQ-108.** An example shall run outside the Rails executor, as a host's code runs between requests, so
  that each request it makes gets an executor and a query cache of its own, as in production, and a thread
  it starts sees the database as another request would.

  Added 2026-12-29 with rspec-rails 8.1 (#372). Since 8.1.1 (rspec/rspec-rails#2935) rspec-rails wraps
  every example in `Rails.application.executor.perform` when `executor_around_test_case` is set, which
  `load_defaults` sets. The query cache then lasted the whole example and a request's own executor did
  nothing: six query-count examples saw their statements as cache hits on every row, and on PostgreSQL
  two migration examples no longer saw a capture on another thread wait for the migration's lock.

- **REQ-109.** The baseline calculation shall hold at most one slice of error types' buckets in memory at
  once, so its peak memory does not grow with the number of (error type, platform) pairs.

  Added 2026-12-29 by the pre-release performance test: `BaselineCalculator#events_by_pair` held every
  pair's non-empty buckets for a period at once (#406). With 1M occurrences and 3,000 pairs on PostgreSQL
  it peaked at +1,107 MB on main against +17 MB on rc.2, and about 500 MB stayed after GC.
- **REQ-110.** Two storm flushes running at once shall not deadlock each other, whatever order their
  buffers hold the same groups in. A flush at process exit that fails shall say so in the log, with the
  number of counts it could not store.

  Added 2026-12-29 by the pre-release performance test: `FlushStormCounts` updated groups in buffer order in
  one transaction; two flushes in opposite order deadlocked in every run on PostgreSQL, and captures of
  those groups waited up to 1.6 s. `Gate.drain!` ignored the command's result. Also in rc.2.
- **REQ-111.** The Releases page and the error page's co-occurring errors shall load as records only the
  rows they show; what they read to compute the rest shall be values, not records.

  Added 2026-12-29 by the pre-release performance test, both also in rc.2: `ReleaseTimeline
  #new_errors_per_version` built one ErrorLog per group in the window (+210 MB at 30 days, +413 MB at 365,
  50,000 groups), and `CoOccurringErrors` loaded every frequent neighbour with its backtrace (3,341 rows,
  +68 MB) to show 10.

Requirements REQ-112 to REQ-119 were added 2026-12-29 for the defects the pre-release performance test
found, all due before 1.0.0-rc.3 (maintainer: "fix everything before rc 3", designs agreed "yes to all" the
same day). rc.3 still adds no migration.

- **REQ-112.** When two processes look up an application that doesn't exist yet at the same time, both shall
  get the one row that ends up stored, on every adapter: no lookup shall fail, and no capture shall be filed
  under another application.

  `Commands::FindOrCreateApplication#create_new` calls `Application.create!` with no rescue. Two first storm
  flushes at once: one failed `RecordNotUnique` on `applications.name` in 30 of 30 rounds (300 groups);
  `StormFlushJob` retries, but `Gate.drain!` at process exit loses those counts. The same race on the sync
  capture lands in `LogError#find_or_create_application`'s fallback, `Application.first`, which in a shared
  database with several applications files the error under the wrong one.

  Amended 2026-12-30 (maintainer, "yes to all"): when no application is stored at all, a capture whose
  lookup failed shall create its application once, under its real name, and give the capture up only if
  that fails. Since `5cc69ab5` it gives up; before, it created "Default Application".
- **REQ-113.** The window counts' remainder for untracked groups shall be filtered in the database: the rows
  returned to Ruby shall be only the groups whose count exceeds their tracked events, whatever the number
  of groups in the window.

  `EventVolume#untracked_groups` returned one row per group in the window and Ruby discarded most of them:
  11 to 40 MB a call on Overview, Analytics and Correlation at 50,000 groups; Overview calls it 6 times.
- **REQ-114.** A cascade pattern whose probability is below the lowest the dashboard shows (0.5), or not yet
  calculated, and that hasn't been detected for 30 days, shall be deleted by retention; every other pattern
  shall be kept.

  Every pair seen 3 or more times is stored: 64,535 patterns from one heavy hour, kept for ever. Rejected:
  filtering at 0.7 when detected (hides the 0.5 to 0.7 cascades `Queries::ErrorCascades` shows; probability
  is only known once a pattern is stored), and a cap per error (drops real ones).

  Amended 2026-12-30: the `rails_error_dashboard:retention_cleanup` rake task deletes these patterns as
  the job does, and its preview counts them. The delete lands only after REQ-124, since today's
  probability would let it remove real cascades.
- **REQ-115.** Cascade detection's memory shall not grow with the number of occurrences in its window or with
  how many times a pair repeats: it shall hold one time slice of occurrences, and per pair only its count and
  total delay.

  Detection took +290 MB at 20,000 occurrences an hour: it plucks the whole window, and keeps every delay of
  every pair in an array to average at the end.
- **REQ-116.** A storm flush shall hold any group's row lock for at most one chunk of about 100 groups, so a
  sync capture of a group in a flush waits at most one chunk's time; each chunk shall be applied exactly once
  across retries, replays and an upgrade from rc.2.

  A 1,000-group flush is one transaction holding its rows 0.7 to 2.1 s; a sync capture (`async_logging` off)
  of one of those groups waited 2.03 s behind a 2 s lock. `capture_connection_timeout` bounds only the pool
  checkout. Also in rc.2.
- **REQ-117.** The error list's search shall count at most 1,001 matching rows; above 1,000 it shall show
  "1,000+" and still page forward to every result.

  On PostgreSQL the pagination COUNT for a word in every row rescans `to_tsvector` per row: 1.1 to 2.4 s at
  50,000 groups, where a selective word takes 0.13 ms on `index_error_logs_on_searchable_text`. Rejected: a
  stored tsvector column (a migration on the host's largest table, PostgreSQL only, a week before 1.0).

  Amended 2026-12-30: every number on the list's pager (from, to, total) and the unresolved count is
  written with the locale's thousands separator.
- **REQ-118.** The breadcrumb and system-health pages shall read only the rows that can hold what they show
  (by breadcrumb category, or by system-health key), keep their 500-row paging, and show what they show today.

  Each of the eight pages parsed every row's JSON in Ruby: n_plus_one 1.75 s at 50,000 groups over 30 days,
  2.7 s over 365; the rest 0.5 to 0.9 s.

  Accepted 2026-12-30 by the maintainer: N+1 Queries at 1.56 s with 50,000 groups; the per-page-load memo
  of normalized statements stays at 50,000 entries (about 10 MB).
- **REQ-119.** Occurrence retention shall write a batch's event buckets in one statement that adds to the
  counts already stored, so its statements per batch don't grow with the buckets the batch falls in, and the
  window totals stay what they were.

  `RetentionCleanupJob.delete_old_occurrences` writes each bucket through `EventCount.accumulate` (UPDATE,
  then SAVEPOINT, INSERT, RELEASE): about 4 statements an occurrence, 35 s per 100,000 rows.

- **REQ-120.** A time the database returns as text shall be read as the stored UTC time, whatever the
  host's `Time.zone`, on every adapter: no window count, release or swallowed-exception time shall move by
  the zone's offset.

  Found 2026-12-29 during T109: on SQLite `EventVolume#to_time` gets `"2026-11-02 02:00:00"` (stored UTC)
  and `Time.zone.parse` reads it as local time, so in New York an untracked event of 02:00 UTC on 2 Nov is
  counted on 2 Nov instead of 1 Nov (by_day, by_hour_of_day, by_day_and_attribute). PostgreSQL returns a
  time and is right. `SwallowedExceptionSummary` (line 73) and `ReleaseTimeline` (lines 121-122, 180-181)
  parse database strings the same way, not checked yet.

- **REQ-121.** A capture's breadcrumbs shall hold the host's activity only: RED's own cache reads and
  writes shall not be in them.

  Found 2026-12-29 during T106: on a sync capture `FindOrCreateApplication` reads the application's id from
  `Rails.cache` before the trail is harvested, and the subscriber records it, so every such error carries a
  `cache read: error_dashboard/application_id/...` crumb, and Cache Health can't narrow to errors with the
  host's cache use.

  Amended 2026-12-30: nor shall RED's own transaction statements (BEGIN, SAVEPOINT, RELEASE, COMMIT,
  ROLLBACK). The SQL filter checks table names, which those don't have; to be reproduced first.
- **REQ-122.** When a storm flush reopens a resolved group and an open group already holds that identity, its
  counts shall be stored on one of them; no chunk shall be rolled back for it.

  Found 2026-12-29 by T108, reproduced on PostgreSQL and MySQL: the reopen raises `RecordNotUnique`, which is
  retryable, so the chunk (up to 100 groups) rolls back on every attempt.
- **REQ-123.** A gem release that breaks the suite shall show as a red run on main within a day, while CI
  keeps resolving gems as a host installing RED does.

  `Gemfile.lock` is git-ignored, so every run resolves the newest gems; Cuprite 0.21 turned main red with no
  commit (45803437179), and only the next push showed it.

Requirements REQ-124 to REQ-130, and the amendments to REQ-112, REQ-114, REQ-117, REQ-118 and REQ-121
below, were added 2026-12-30 with the maintainer's yes ("yes to all", 2026-12-30), all due before
1.0.0-rc.3. Each defect is reproduced before it is fixed.

- **REQ-124.** A cascade pattern's probability shall be the share of its parent's occurrences, in the
  windows detection has scanned, that its child followed within the detection window, and its frequency
  the number of those parent occurrences. A parent occurrence shall count once however many times the
  child follows it. The probability shall be between 0 and 1, the same whether the occurrences were
  scanned in one run or split over several, and unchanged by occurrence retention.

  Found 2026-12-29 by T103: today probability is (times the child followed the parent) / (all the parent's
  stored occurrences). The top counts pairs and the bottom counts parents; a known pattern's top grows by 1
  a run while a new one gets the full count; the bottom is every stored occurrence, which retention
  shrinks. Measured on SQLite: a cascade that happens every time, 30 an hour, stored 1.0, 0.517, 0.356,
  0.275, 0.227 over five hourly runs; one parent of 10 followed by 20 children stored 2.0 (true share
  10%); 12 of 20 parents followed stored 0.6 in one 2 h run and 1.0 in two 1 h runs. All from `a69e77ba`
  (2025-12-25), whose migration says "0.0-1.0, percentage of time parent leads to child".
- **REQ-125.** When a storm flush gives a group with no environment the entry's environment, and another
  open group already holds the identity that makes, its counts shall be stored on that group; no chunk
  shall be rolled back for it.

  Found 2026-12-29 by T114's agent, reproduced on PostgreSQL and MySQL: `RecordNotUnique`, which is
  retryable, so the chunk (up to 100 groups) rolls back on every attempt. REQ-80's case, on the flush path.
- **REQ-126.** When a batch delete of groups loses a deadlock to a capture, it shall try once more, and
  report a failure only when that attempt fails too.

  Found 2026-12-29 by T108: `BatchDeleteErrors` returns `success: false` on `Deadlocked`, and the
  dashboard user has to delete again.
- **REQ-127.** A batch delete shall not fail on a foreign key when a capture adds an occurrence or a comment
  to one of its groups while it runs.

  Found 2026-12-29 by reading, not reproduced yet: `delete_with_dependents` deletes occurrences and
  comments before it locks the groups, so a row added in between still points at a group being deleted.
- **REQ-128.** Muting a group with a comment shall store both or neither.

  Found 2026-12-29 by reading: `MuteError` inserts the comment, then updates the group, outside a
  transaction, so a failed update leaves a comment for a mute that didn't happen.
- **REQ-129.** The cascade card and the guides shall say what a cascade is: the child followed the parent
  within the detection window in a share of the parent's occurrences, a sequence in time, not a cause. The
  guides shall describe detection as it is.

  Found 2026-12-29 by T103: the card says "Causal relationships" and "caused by" in all eleven locales,
  while the guides say temporal association; `ADVANCED_ERROR_GROUPING.md` says detection loads the whole
  lookback, stale since `fb34bb8c`.
- **REQ-130.** On SQLite, a cascade detection chunk and a capture writing at the same time shall both
  complete, on every Rails version RED supports.

  Reasoned 2026-12-29, not reproduced: before Rails 8.0 SQLite transactions are deferred, so a chunk that
  reads, then writes, can get `SQLITE_BUSY` when a capture took the write lock in between. To be reproduced
  first; if it can't happen, the reason is written in T120.

Requirements REQ-131 to REQ-142, and the amendments of 2026-12-30 (evening) below, come from a second round of
research the maintainer asked for before any of the round's fixes were built ("verify these are the best possible
long term solutions"; reports in `.shipkit/research/rc3-round2/`). The maintainer chose every recommendation the same day and moved
1.0.0-rc.3 until all of them are done ("we can push the date of rc3 release and never will put something out
which we know isnt working as expected"). rc.3 now adds one migration (REQ-124).

- **REQ-124 amended.** The probability shall be F/N with N, the parent occurrences judged, stored in its own
  column, and each pattern shall record up to when it is counted (`counted_until`), so that a rerun, an
  overlapping run or a lookback longer than the interval counts no parent occurrence twice. A run shall judge
  only parents at least 5 minutes old. A pattern with no `counted_until` was written by rc.2: it shall not be shown,
  and detection shall start it again. Before the migration has run, detection shall do nothing but log one line.

  Research (`.shipkit/research/rc3-round2/cascades.md`): recovering N as F/p can't tell an rc.2 row, a rerun or an overlap apart; a rerun
  after one chunk gave F 6 where 3 is right. With 2 minutes' late storage a 60 s cut gave 0.983, a 5 min cut 1.0.
- **REQ-131.** A new cascade pair shall be stored only when seen at least 3 times and more often than chance
  would give: F > e + 5·sqrt(e·(1−q)), q = 1 − exp(−(the child's occurrences in the lookback) · 60 / lookback
  seconds), e = N·q.

  Research: with independent random errors and one real cascade, 421 of 20 groups' pairs showed at 50% or more
  without it, 1 with it; 65,182 of 65,791 stored pairs at 20,000/h without it.
- **REQ-133.** A delete of groups shall never leave a group that survives without its occurrences or comments, and
  a capture shall not wait on the delete for longer than one short claim, whatever the group's size. A group is
  claimed (its `error_hash` set to `deleting:<id>` under its lock, then committed) before its dependents go; a
  recurrence during the delete opens a new group. Retention shall finish a claimed group left by a crash, whatever
  `retention_days` is.

  Research (`.shipkit/research/rc3-round2/deletes.md`), longest capture wait on PostgreSQL at 200,000 occurrences: 1,430 ms all under the
  lock, 91 ms with an unlocked first pass (which strips survivors), 24 ms with the claim.
- **REQ-134.** A capture whose INSERT a group being deleted refuses shall try once more, and be stored.
- **REQ-135.** Occurrence retention shall add each deleted occurrence's event to its bucket exactly once, and shall
  leave no bucket for a group that a delete removes, when runs or a delete overlap.

  Research: two runs at once counted one event twice, permanently (PostgreSQL, MySQL).
- **REQ-136.** An occurrence's stored context shall never outlive its occurrence: both are written in one
  transaction (the context in a savepoint, so its failure never costs the occurrence).
- **REQ-130 amended.** Every write transaction of RED's on SQLite before Rails 8 shall run through one method that
  never waits inside SQLite while holding Ruby's lock: a refusal is retried from the start after a short sleep,
  within `capture_connection_timeout` in a request and 5 s in a job; never after the block finished or inside a
  caller's transaction; the host's busy timeout is put back.

  Research (`.shipkit/research/rc3-round2/sqlite.md`), Rails 7.2.4, four capture processes: 1,704 of 2,400 captures lost before, 0 of 6,000
  after; a host thread doing I/O in its transaction stalled the process ~5.2 s in 7 of 10 rounds, 0 after.
- **REQ-112 amended again.** A capture's application shall be looked up by name in the database, with no
  `Rails.cache`, by one path every caller uses (capture, async job, storm flush, crash import, diagnostic dump).

  Research (`.shipkit/research/rc3-round2/applications.md`): a cache hit already ran one query; the cached id was never checked against the
  name, so a shared cache or a reset filed B under A; a raising store lost captures (file store not writable,
  Solid Cache without its table) and stored 0 of 10 storm counts. This reverses the "only application" rule
  (2026-12-29) and the create-after-failure (`71526b1d`).
- **REQ-137.** A crash file the database couldn't take because of a retryable store error shall be kept for the
  next boot, up to 7 days; an import shall stop at the first connection error; two processes shall import one
  file once.
- **REQ-138.** A dashboard page shall not fail because `Rails.cache` raises: a cache error is a miss there.

  Reproduced: GET errors/analytics 500; the rate limiter fails every page with rate limiting on.
- **REQ-121 amended again.** While RED's own code runs (a capture, RED's jobs, the dashboard, the rate limiter, the
  user count), no breadcrumb shall be collected; host code that RED calls (plugins, callbacks, `dashboard_actor`,
  `custom_fingerprint`) shall still be recorded.

  Research (`.shipkit/research/rc3-round2/breadcrumbs.md`): Solid Cache's SQL put a RED crumb on every sync capture's own trail; a
  notification through Solid Queue put 6 on the next trail; the user count put 4.
- **REQ-139.** A capture reported inside a host transaction shall keep on its trail what the host did between the
  report and the commit.
- **REQ-140.** Two chaos runs at once, in two checkouts, shall both pass, and neither shall stop a process the other
  started (`bin/pre-release-test` and `bin/full-integration-test`).
- **REQ-141.** A dashboard form shall not answer 500 for text longer than its column holds, on any adapter: each
  field is limited in the form, the dashboard answers with a message naming the field and its limit, names are
  cut at 255, references and URLs are refused, and on MySQL `muted_reason` keeps what the column holds while the
  comment keeps the whole reason.
- **REQ-142.** Every count the dashboard, its flash messages and its emails show shall use the thousands separator
  of the dashboard's locale (`dashboard_locale`), never the host's, for every number of 1,000 or more.

  Research (`.shipkit/research/rc3-round2/misc.md`): 147 raw counts in 32 files and 72 interpolated ones; `number_with_delimiter` follows
  the host's locale and calls the host's I18n backend.
- **REQ-143.** The same error shall be one group whether it arrives live or with its backtrace as text, when its
  code is reached through a symlink: a text frame is hashed by its real path, and the directory the app was started
  from counts as `Rails.root` when its real path is `Rails.root`. A live capture's hash shall not change.

  Found 2026-12-30 by T127's chaos runs (G5, 7 of 685 failed from a checkout under /tmp, a symlink on macOS),
  root-caused the same day: a live frame is hashed by `absolute_path` (`/private/tmp/…`, `b4e0c05bd53bea88`) and a
  text frame by the path as loaded (`/tmp/…`, `401d7938a1442dd4`); only paths under `Rails.root` are made relative.
  Measured on a Capistrano-style app: `app/`, `lib/` and `config/` are unaffected (Rails resolves `Rails.root`);
  a symlinked folder inside the app and a script loaded through `current/` split. rc.1's v1 splits the same way.
  Chosen by the maintainer 2026-12-30 (option A+E, `.shipkit/research/rc3-round2/g5-symlinks.md`).
- **REQ-144.** CI's integration test shall run its separate-database app with `async_logging` on, as it claims.

  Found 2026-12-30: CI's log on Ubuntu shows `sed: can't read s/config.async_logging = false/...` (a BSD-only
  `sed -i ''` in `bin/full-integration-test`), so that app has always run sync.
- **REQ-145.** RED's own jobs shall be handed to the queue when RED enqueues them, whatever the host's
  `enqueue_after_transaction_commit`; their SQL shall not reach the host's trail.

  Found 2026-12-30 by T130, reproduced on PostgreSQL: 1 crumb on Rails 7.2.4 and 8.0.5.2 with the setting on.
- **REQ-146.** The dashboard's error page shall render in the language chosen in the session.

  Found 2026-12-30 by T130: with "fr" chosen a 400 page came back in English; the locale is cleared in an
  `ensure` before `rescue_from` renders.
- **REQ-147.** An error's group shall not change across deploys because the release directory's name changes,
  for app code outside `Rails.root` in a per-release directory, and a stored frame shall not keep a deploy path.
  To be researched, with options brought to the maintainer before code; due before 1.0.0, since the recipe
  freezes then.

  Found 2026-12-30 by the G5 root-cause agent: `releases/<ts>/engines/bill` gave `1bdd2af7c3dae083`, then
  `f6a958f60a6c73d2`; `BacktraceProcessor` strips only `Rails.root` from stored frames (by reading).
- **REQ-148.** By default, a crash file shall be found and imported only by the application that wrote it, and
  written whole before any process can read it.

  Found 2026-12-30 by T128, by reading: `Dir.tmpdir` is shared by every app on a machine; `File.write` in place.
- **REQ-149.** One question to the AI helper shall send one request to the provider, and its answer shall reach the
  browser as it is written, on every Rails version RED supports.

  Found 2026-12-31 by T137's 7.2 runs: CI's three Rails 7.2 rows failed own_work_breadcrumbs_spec.rb:401 on
  2a744282. Rack::ETag (rack 3.2.9) digests a 200 body that answers `to_ary` unless it has an ETag or
  Last-Modified; Rails 7.2's response buffer always answers it, so the Enumerator ran twice and nothing streamed.
- **REQ-150.** RED shall boot in a host that doesn't load Active Job (`rails new --minimal`), in every environment.

  Found 2026-12-31 by T139, while building its probe app: production boot fails at
  `app/jobs/rails_error_dashboard/application_job.rb:2` (uninitialized constant `RailsErrorDashboard::ActiveJob`).
- **REQ-151.** A path RED reads files from (the crash directory, the app's migrations and locales, the queue
  configuration, Pagy's locales) shall be read whatever characters its directory names hold.

  Found 2026-12-31 by T140: `Dir.glob(File.join(dir, ...))` read `[ ] { } * ? \` in the directory as a pattern;
  crashes in `[eu]` were never imported, an installer re-run copied the migrations again, a gem there loaded no
  locales, and the pager stayed in English.
- **REQ-152.** Two storm flushes of one episode at the same time shall both be counted, on every database.

  Found 2026-12-31 by T126, by reading: `FlushStormCounts#upsert_storm_event` reads, adds and saves the episode's
  counts without a row lock.
- **REQ-153.** Storm flushes that open new groups at the same time shall not deadlock on MySQL, and no flush's
  counts shall be lost to a refusal.

  Found 2026-12-31 by T145's runs: 70 of 200 flushes on 4 connections refused on MySQL (Rails 7.2), 0 on PostgreSQL,
  all on the INSERT in `EventCount.accumulate`; one flush was refused 5 times running, and the job gives up after 3.
- **REQ-147 chosen (2026-12-31).** Option 2 of `.shipkit/research/rc3-round2/deploy-paths.md`: a frame under the
  release directory found in `Rails.root` (`releases/<name>/`, or a directory named by a timestamp or a commit) is
  hashed and stored relative to that directory, for the identity and for stored frames; View Source, repository links
  and frame categories read such a frame correctly; an engine's `lib/` crash keeps its group (its old form is also
  looked up). A fixed-path install's live hash shall not change. An opt-in setting for other names waits for a report.
- **REQ-154.** A backtrace queued by one release and stored by a worker on the next shall keep the paths of the release
  that raised it: the root travels with the job, as REQ-86 does for crash files.
- **REQ-155.** A capture shall not be lost to two deadlocks in a row on MySQL while a delete runs: a capture retries
  within `capture_connection_timeout`, measured at a realistic delete rate first.
- **REQ-156.** A backdated capture shall find its group: the lookup window uses the same clamped time as the new row.
- **REQ-157.** After a batch delete that fails part way, the dashboard shall say how many errors went.
- **REQ-158.** When `expire_errors` fails after some batches committed, it shall return what it deleted and clear the
  analytics cache, as REQ-126 does for a batch delete.
- **REQ-159.** Groups a dashboard delete has claimed and a retention run finishes shall be counted and announced as the
  delete's.
- **REQ-160.** The release timeline and the webhook payloads shall ignore claimed groups.
- **REQ-161.** The crash import shall treat a connection lost mid-query (`ConnectionFailed`) as a connection error:
  the file is kept and the import stops.
- **REQ-162.** Crash files shall be readable by their owner only (0600); the guide says how to share them between users.
- **REQ-163.** A capture's cache reads (live updates) shall be bounded so a hung store adds a fixed, small wait.
- **REQ-164.** The upgrade notes shall say that on Rails 7.2 RED's jobs now reach the queue at once, and what that
  means with `isolate_capture_writes = false`.
- **REQ-165.** Research: the default write wait for SQLite before Rails 8 under heavy host writes (T126's 152 of 1,600),
  with options brought to the maintainer.
- **REQ-166.** Human-readable text in chat and issue messages shall format counts in RED's number format; machine
  payload fields stay raw.
- **REQ-167.** The retention task's preview shall count every table it prunes, and after confirmation it shall always
  run the job.
- **REQ-168.** A crash file RED can read but not delete (another user's file in a sticky directory, a read-only
  directory) shall be imported once, not on every boot.

  Found 2026-12-31 by T155: three boots gave occurrence_count 3 for one crash.
- **REQ-169.** Research: what a sync capture with live updates on waits when Action Cable's pubsub hangs, with
  options brought to the maintainer.

  Found 2026-12-31 by T156, by reading: the broadcast runs on the capture thread.
- **REQ-170.** A failure inside the cable adapter shall never be captured and broadcast in a loop.

  Found 2026-12-31 by T162: with Solid Cable 4.1's writes failing while RED's database is up, one host error became
  601 stored occurrences in 5 s with storm protection off (32, then a stop, with it on).
- **REQ-169 amended.** After a failed or slow publish, live updates shall pause for 60 s, as the guide says.
- **REQ-171.** An engine's `app/` crash frame and the host's `app/` file of the same name shall be different groups:
  the crash frame keeps the engine's name.

  Found 2026-12-31 by T147, by reading: `from_attributes` cuts paths at `app/`. Chosen by the maintainer 2026-12-31.
- **REQ-172.** A capture's deadlock retries (the group write and the occurrence write) shall share one
  `capture_connection_timeout`, counted from the first refusal; each write's first refusal still gets its second try.
- **REQ-173.** The guides shall state the limits the maintainer accepted on 2026-12-31: two concurrent deletes of the
  same errors can both announce them; a recurrence of a deleted error can open a new issue; storm entries queued
  by an older version keep their full path once at the upgrade; a batch delete can fail on a MySQL deadlock under
  heavy capture load and says so; the retry limit bounds when a retry starts, and a lock held past it loses a
  first capture; on SQLite before Rails 8 the expected loss under heavy host writes, the debug-log warning, and
  async_logging beside the immediate-mode recipe (T158).
- **REQ-174.** Research: which code paths create an error row without a hash, so ErrorLog's callback groups it by
  `ErrorNormalizer#extract_file_and_method` (which cuts every path at `app/`); if none in practice, the limit is
  documented, otherwise options come to the maintainer before 1.0.0 freezes the recipe.
- **REQ-175.** A stored frame of an engine outside `Rails.root` and outside a release directory shall keep the
  engine's name, and View Source and repository links shall read it, never opening the host's file of the same name.
  Hashes shall not change.

  Both chosen by the maintainer 2026-12-31 from T164's findings.
- **REQ-176.** A crash shall be stored under the environment that raised it, so it groups and filters per
  environment like any other error.

  Found 2026-12-31 by T167, by reading: crash import never sets the `environment` column.
- **REQ-177.** The crash grouping recipe shall be stable for all of 1.x, like the default recipe, and the public API
  page shall say so. Chosen by the maintainer 2026-12-31.
- **REQ-148 amended (names).** A crash file, kept or set aside, shall never be overwritten by a later one: two crashes
  of processes with the same pid (pid 1 in a container, every restart) leave two files.

  Found 2026-12-30 by T128's rework, by reading: `red_crash_<pid>.json`, and `.failed` added to that name.
- **REQ-141 amended.** A reference or an issue URL shall have no form limit (a form's `maxlength` cuts a pasted
  link without a word: 315 characters became 255 in Chrome); its limit is what its column holds on that adapter
  (255 on MySQL, none on PostgreSQL and SQLite). A NUL byte in any dashboard text, an issue number past the column,
  and a diagnostic-dump note over its column shall each get the message, not a 500 or the database's error.
- **REQ-112 amended (names).** Every place that names the application (channel messages, the tracer) shall use the
  shared name chain.
- **REQ-121 amended (lambdas).** `issue_tracker_token` and `llm_api_key` are host code: what they do is recorded.
- **REQ-137 note.** A file already over 7 days old when first refused is set aside: kept as written, and said so
  in the guide.
- **REQ-131 note.** The upgrade notes say a 1-hour lookback keeps out weaker cascades onto frequent errors that a
  24-hour lookback stores.
- **REQ-129 amended.** RED shall describe a cascade as one error often following another everywhere it says so:
  the generator's initializer template, the guides, locale strings and code comments; only Ruby's exception cause
  is called a cause.

- **REQ-178.** The upgrade test shall also start from the newest published prerelease, whenever it is newer than
  the newest stable release, and shall accept a prerelease as the version to start from. The release pull request's
  Upgrade Path shall run both upgrades, and the one from the prerelease shall say so when there is none to run. A pull
  request that changes the upgrade test itself (`bin/pre-release-test`, `test/pre_release/`) shall run it too.

  Found 2027-01-01 at the rc.3 release (maintainer's yes, "yes to all"): `full_upgrade` starts from
  `gem list -r`, which lists stable releases only, and refuses any version but `N.N.N`. So every release
  candidate's Upgrade Path started from 0.18.1, and no run had upgraded an rc.2 app to rc.3; rc.3 -> 1.0.0 would
  go untested the same way. Checked by hand for rc.3: rc.2 -> rc.3 on SQLite, PostgreSQL and MySQL, 168 of 168 each.

- **REQ-179.** While a capture runs inside a host transaction, RED shall run no statement there that can fail,
  unless `isolate_capture_writes` is off, when only RED's own writes run there: system health shall read the
  queue statistics of the adapter in use only, and no failed read shall abort the host's transaction, on any
  adapter.

  Found 2027-01-01 by the local rc.3 QA (`tasks/rc3-qa/FINDINGS.md`, D1), reproduced: a new Rails 8.1 app in
  development (`:async`, solid_queue loaded, no `solid_queue_*` tables) with `enable_system_health` on. A capture
  inside `Widget.transaction` counted Solid Queue's tables; PostgreSQL aborted the transaction, the host's rows
  rolled back and its next insert raised `PG::InFailedSqlTransaction`. Off, the same transaction commits. In rc.2
  too. Job Health names `solid_queue` with blank counts in that setup, from the same check.

  Researched 2027-01-01 (Rails 7.2, 8.0 and 8.1; PostgreSQL 19, MySQL 26.10, SQLite 3.55): the five counts are
  the only statements RED runs inside the host's transaction by default. Choosing the adapter in use is needed but
  not enough: on the adapter in use, a statement timeout, a permission error, a lock timeout or missing tables
  still lost the host's transaction on PostgreSQL, and on MySQL under SERIALIZABLE a count deadlocked with a
  delete, and MySQL rolled back the host's earlier rows. A savepoint failed there too; a table check covered
  missing tables only. What held in every case: no count while the host's or the queue's connection has a
  transaction open, and the counts taken when the capture, which already waits for the host's transaction, is
  written. The same research found the storm gate enqueueing its flush job inside the host's transaction: with
  Solid Queue in the host's database, missing tables lost the transaction on PostgreSQL, and a host rollback
  dropped the buffered counts. `CaptureWriteGuard.transaction_open?` missed a `joinable: false` transaction. The
  maintainer chose on 2027-01-01 to exempt RED's own writes when `isolate_capture_writes` is off, as the
  configuration guide shall say.
- **REQ-180.** Every flash message the dashboard sets shall be shown. Found the same day (D2): `showToast` is
  defined in a `DOMContentLoaded` handler and called by the flash script while the page parses, so every message
  raises `ReferenceError` and none appears. Since v0.6.0 or earlier.
- **REQ-181.** The Releases page and the README shall agree on what it needs: the README says it works with
  `app_version` or `git_sha` set, and the page reads `app_version` only, so an app with only a SHA (auto-detected
  on Heroku and Render) sees "No Release Data Found" (D3). The maintainer chooses: releases by SHA, or the README.
- **REQ-182.** Send Test Error shall take the capture path the app's settings choose, its job under
  `async_logging`, and log no capture failure (D4: the raw request in its context can't be serialized, so it
  always falls back to a synchronous write, and passes with no worker running).
- **REQ-183.** Rack::Attack events buffered on a server thread shall be written within
  `rack_attack_flush_interval` while the app is idle, and at a graceful stop; or the guide shall state the loss
  (D5: a worker's buffer is flushed only by a later request on that thread, and `at_exit` runs after Puma has
  joined its workers; reproduced 4 of 4 stops). The maintainer chooses. The missing-translations guide states
  the same limit whichever is chosen.
- **REQ-184.** Without the optional `browser` gem, the error page shall show the browser details RED can parse
  itself and log nothing for each view; any line it does log shall follow `log_level` (D6).
- **REQ-185.** Research: reproduce "Failed to broadcast new error: undefined method 'error_path'" on a boot crash
  import with live updates on (D7, seen once), before a requirement is written.
- **REQ-186.** The docs and the installer shall say what RED does: `/red/health`, not `/error_dashboard/health`
  (README); live updates listed as opt-in, not "Always ON" (installer); how `user_id` is found (README's
  `current_user`); that Rails doesn't report the exceptions it turns into 4xx pages in production (FEATURES);
  that `verify` checks tables, not pending migrations, or it checks them (UPGRADING); comments come from mute and
  snooze reasons (README); Telegram among QUICKSTART's channels; a job error's user agent names its adapter
  (M1 to M8). Each item is checked against the code before it is changed.
- **REQ-187.** In the default recipe (v2), an apostrophe inside a word shall not open or close quoted text, so
  two messages that differ outside their quotes keep that difference. The v1 identity shall keep the message
  text rc.1 hashed, so REQ-5's fallback still finds older groups.

  Found 2027-01-01 by reading and running rc.3's `ErrorHashGenerator` outside Rails, and reproduced the same day
  in a Rails 8.1 app on PostgreSQL with rc.3 from RubyGems: `normalize_message` blanks `'[^']*'`, so
  "Validation failed: Email can't be blank, Name can't be blank" and the same message with Phone both become
  "Validation failed: Email can''t be blank" and, raised in one method, were one group; so were `User.find` and
  `Product.find` ("Couldn't find User with 'id'=..." becomes "Couldn''id'=N"). v1 and v2 share
  `normalize_message`, so changing it in place would change v1 too and break the fallback for such groups.
  Chosen by the maintainer on 2027-01-01: a group made by rc.2 or rc.3 whose v2 changes opens a new group once,
  and UPGRADING says so; 0.18's groups are still found through v1. Due before 1.0.0, which freezes the recipe
  (decision 0010).
- **REQ-188.** In the default recipe (v2), a UUID in a message shall be replaced as a whole, in either case,
  before its digits are, so one bug whose message carries a UUID is one group. v1 shall not change, as in
  REQ-187. `docs/PUBLIC_API.md` shall name the random values that still split a group (ULIDs, tokens, e-mail
  addresses outside quotes).

  Found the same way: 1,000 messages that differ only in an unquoted UUID gave 1,000 fingerprints, and 5 gave 5
  groups in the app, because only the digits are replaced. `ErrorNormalizer` has the pattern, but only the
  crash recipe uses it. Same choice and deadline as REQ-187.
- **REQ-189.** When a job's error is captured, the stored job arguments shall hold a reference (its GlobalID)
  to each Active Record object, inside hashes and arrays too, not its columns. An argument that has no
  reference, such as an unsaved record, shall be stored as its class name, and the capture shall not fail.

  Found 2026-12-31 by reading; reproduced 2027-01-01 in the same app: a job given a user failed, and the row's
  `request_params` held the user's name, phone number and address in clear, through Sidekiq, `:async` and
  `perform_now`, with `async_logging` on and off, and inside a hash or an array argument. Only the columns the
  app's `filter_parameters` names (email, password digest, token) were hidden. `ErrorContext#extract_params`
  calls `to_json` on `job.arguments`; by the time a job fails, Active Job has loaded the records, and a record's
  JSON is every column. `request_params` also goes out in the generic webhook (`WebhookPayloadBuilder`) and
  Copy for LLM (`MarkdownErrorFormatter`). An unsaved record is refused by `perform_later`; through
  `perform_now` it was stored with its columns. In the code since v0.1.0.
- **REQ-190.** When a Sidekiq job fails, RED shall store the job's own error (its class, message and
  backtrace) in that error's group, whether or not Sidekiq will retry it, and for a plain Sidekiq job the job's
  class, id, queue and retry count. On Sidekiq 7.3 and newer it shall store nothing for `Sidekiq::JobRetry::Skip`
  (an interrupted iterable job); on older versions, where `Skip` carries every failure Sidekiq will retry, it
  shall store its cause. It shall store nothing for `Sidekiq::Shutdown` (a job killed at shutdown, which Sidekiq
  puts back on the queue), store no failure twice, and not need Sidekiq to be loaded.

  Found 2027-01-01 by reading Sidekiq 8.1.8, Active Support 8.1 and rc.3; reproduced the same day with a real
  Sidekiq (8.1.8 and 8.0.10) and Redis: two unrelated jobs with retries on (an `ArgumentError`, a
  `NoMethodError`), as plain Sidekiq jobs and through Active Job, gave one row, `Sidekiq::JobRetry::Handled`,
  count 2, the same fingerprint on both versions. The `NoMethodError` was stored nowhere, the `ArgumentError`
  only as the row's cause. A job with `retry: false` was stored as its own error. `Processor#dispatch` runs
  `JobRetry#local` inside `Sidekiq::Rails::Reloader` (`reloader.wrap(source: "job.sidekiq")`); `local`
  schedules the retry and raises `Handled` with the real error as its cause, the executor reports what reaches
  it, and neither Rails nor RED unwraps it. `Handled`'s frames are all Sidekiq's, so every such failure is one
  group. A plain Sidekiq job's row also had `request_params` `{}` and user agent "Rails Application". The
  pre-release test runs Sidekiq inline, which skips this path. The maintainer chose on 2027-01-01 to research
  the fix's shape before building it (T183).

  Researched 2027-01-01 with real Sidekiq 6.5.12, 7.2.4, 7.3.10, 8.0.10 and 8.1.8 on Rails 7.2, 8.0 and 8.1: up to
  7.2.4, `JobRetry#local` raises `Skip` for a retried failure (so dropping `Skip` lost every one); from 7.3.0 it
  raises `Handled`, and `Skip` comes from an interrupted iterable job. A job killed at the shutdown timeout was
  stored as `Sidekiq::Shutdown` on every version; Sidekiq requeues it and doesn't pass it to its error handlers.
  Of Sentry, Honeybadger, AppSignal, Bugsnag and Rollbar, none unwraps `Handled`; each registers a Sidekiq error
  handler, and Rollbar's opt-in subscriber has RED's bug. A handler runs after the reloader has finished, so it
  loses the capture's context (user id, Active Job params). Chosen by the maintainer on 2027-01-02: unwrap in
  `ErrorReporter#report` by class name, plus a Sidekiq server middleware that puts the job's class, id, queue and
  retry count in `ActiveSupport::ExecutionContext`, with a pre-release phase on a real Sidekiq process, 7.2.4
  included.
- **REQ-191.** In the default recipe (v2), the values PostgreSQL writes into a constraint error's `DETAIL` line
  (`Key (columns)=(values)`, `Failing row contains (...)`) shall be replaced, and the column names kept, so one
  bug is one group whatever row it hit. v1 shall not change, as in REQ-187.

  Found 2027-01-01 while verifying REQ-187, reproduced in the same app: `ActiveRecord::RecordNotUnique` for
  three different duplicate e-mail addresses, raised in one method, gave three groups (`DETAIL:  Key
  (email)=(...) already exists.`), and `ActiveRecord::NotNullViolation` a group per row. MySQL and Trilogy quote
  the value (`Duplicate entry '...'`), so only PostgreSQL splits. Same choice and deadline as REQ-187.
- **REQ-192.** When RED stores an error's message or cause, it shall redact a PostgreSQL `Key (column)=(value)`
  value whose column the sensitive-data filter names, and the whole list in `Failing row contains (...)`.

  Found 2027-01-01 in the same reproduction: a unique violation's stored message held the duplicate e-mail
  address although `email` was filtered in `request_params`, and a not-null violation's held the row's e-mail
  address and street address. `SensitiveDataFilter.filter_message` recognises `key=value` with a word character
  before `=`; PostgreSQL writes `)=(`, and the failing row names no columns. Chosen by the maintainer on
  2027-01-01: redact, not document only.
- **REQ-193.** A JavaScript error raised on a dashboard page during a system spec shall fail that spec.

  Found 2027-01-01 while building T173: the `red_cuprite` driver leaves Cuprite's `js_errors` off, so the
  `ReferenceError` every flash raised (REQ-180, since v0.6.0 or earlier) never failed an example. Accepted by the
  maintainer on 2027-01-01, in its own pull request before rc.4, each error it uncovers fixed at its cause.
- **REQ-203.** When a capture's context carries `params`, `additional_context` or `metadata`, the stored request
  params shall hold what REQ-189 stores for a job's arguments: a reference (its GlobalID) for an Active Record
  object, inside hashes and arrays too, and a class name for an object that has none or isn't plain data. Plain
  values shall stay as they are, and `ActionController::Parameters` shall be stored as its values.

  Found 2027-01-02 by reading, while T182 was built: `ErrorContext#extract_params` merges those three keys from
  the host's context and calls `to_json`, so a record the host passes (`Rails.error.report(e, context: { params:
  { user: current_user } })`, `ManualErrorReporter`'s metadata) is stored with every column, filtered only by
  key name, and goes out in the webhook and Copy for LLM. Not yet reproduced: the task's test does that first.
  Accepted by the maintainer on 2027-01-02 ("the same walk"), so a Struct or other object a host passes there is
  stored as its class name too; UPGRADING says so. A value in `params` or `additional_context` that isn't a hash,
  such as a record given as `params` itself, is stored under that key, where before it lost the error (kept by the
  maintainer's session, 2027-01-02); in `metadata` it is dropped, as API_REFERENCE says.
- **REQ-204.** When a Sidekiq process starts with more threads than its database pool has connections, RED
  shall log one warning saying so and what it costs, and PRODUCTION and TROUBLESHOOTING shall say that a job's
  capture waits at most `capture_connection_timeout` for a connection and is given up after it.

  Found 2027-01-02 on CI, building T183: phase R ran Sidekiq with 8 threads on a pool of 5, and on CI's slower
  disk some failing jobs' captures waited past 0.1 s for a connection and were given up (one "Capture failure in
  Services::CaptureWriteGuard.lease: ActiveRecord::ConnectionTimeoutError" line a minute), as REQ-20 designs;
  with a pool of 10 every capture was stored. Sidekiq asks for a pool at least as large as its concurrency; a new
  Rails 8.1 app's is 5. Chosen by the maintainer on 2027-01-02: a warning and the docs, not a longer wait.
- **REQ-210.** Every line RED writes to the host's log shall go through RED's logger, so that `log_level :silent`
  writes nothing, as the installer's template says: a failure at error level (written by default), a notice (at
  boot, a client's mistake, a deprecation, an issue opened or closed) through `Logger.notice` at its own level,
  written by default, and the verbose levels under `enable_internal_logging`. Each line keeps whether it is written
  by default. A spec shall fail on a direct `Rails.logger` call in lib/ or app/.

  Found 2027-01-02 while building T197: 116 calls in lib/ and app/ wrote to `Rails.logger` directly (notification
  jobs and deliveries, summaries, queries, controllers) and ignored `log_level`. Accepted by the maintainer on
  2027-01-02.

## Spikes (they decide requirements; no product code)
- **S1, host conditions.** Which mechanism stores a capture through a host rollback, through prevented
  writes and past a starved pool, on SQLite, PostgreSQL and MySQL, under Rails 7.2, 8.0 and 8.1; what it
  costs in database connections and capture time; how it is switched off. Done by 2026-12-04 to make rc.2.
  Its result confirms or amends REQ-17 to REQ-22. **Done 2026-11-20:** `.shipkit/research/host-conditions-spike.md`.
  It amended REQ-17, REQ-18 and REQ-20, added REQ-51 to REQ-53, and kept both setting names.
- **S2, silent failures.** What changes if a failed capture becomes visible: how often RED's failure lines
  can fire, what they cost on the capture path, and whether they print personal data (the failure line
  prints the capture's context today). The options include the `log_level` default and a failure count on
  the health page. No requirement is written until the maintainer has read the evidence. **Done 2026-11-20:**
  `.shipkit/research/silent-failures-spike.md`. The maintainer chose option 2 (a trimmed, rate-limited line,
  default `:error`), with two fixes that apply whatever the option. That added REQ-54 to REQ-61.

## Out of scope
See `intake.md`: roles, rewriting inline `style` attributes, editing shipped migrations, the MySQL
unique-index gap, `ErrorHashGenerator.from_attributes`, stars and contributor counts.

Amended 2026-11-29, with the maintainer's yes, under the No Known Gaps rule: editing a shipped migration's
merge (REQ-70, T37, in PR 9) and the MySQL unique-index gap (REQ-71, T38) are now in scope. The rest stand.
Amended again 2026-11-29, with the maintainer's yes: the frame rule `from_attributes` reads (REQ-82, T50) is in
scope. The rest of its recipe stands.
Amended 2026-11-30, with the maintainer's yes: the method part of `from_attributes`' frames (REQ-84, T52) is in
scope too. The rest of its recipe (three frames, the message, the controller and action) stands.
