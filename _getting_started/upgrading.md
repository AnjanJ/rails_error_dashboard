---
layout: default
title: "Upgrading Rails Error Dashboard"
order: 4
---

# Upgrading Rails Error Dashboard

Every upgrade uses the same three commands. Some releases also need a step of their own, so check
[the list below](#releases-that-need-a-step) for every version between yours and the new one.

## The upgrade

```sh
bundle update rails_error_dashboard
bin/rails generate rails_error_dashboard:install --no-interactive
bin/rails db:migrate
```

Then commit the new migration files along with `Gemfile.lock`, and deploy. To check the result,
run `bin/rails rails_error_dashboard:verify`.

On an app that already has RED, the installer:

- keeps `config/initializers/rails_error_dashboard.rb` as it is, so options added since you
  installed use their defaults until you set them;
- leaves `config/routes.rb` alone when it already mentions `RailsErrorDashboard::Engine`, and
  otherwise adds the `/red` mount;
- copies only the migrations your app doesn't have yet. With a separate error database
  (`config.use_separate_database = true` in the initializer) they go to `db/error_dashboard_migrate/`,
  and otherwise to `db/migrate/`.

`--no-interactive` skips the setup questions. The answers can't change your existing initializer.
On an app that shares its main database, a different answer to the database question would copy
the new migrations into a folder that no database migrates.

`bin/rails db:migrate` migrates every database in `config/database.yml`, the error database
included. To migrate only that one, run `bin/rails db:migrate:error_dashboard`.

### With a separate database, don't use `install:migrations`

The release notes for 0.11.0, 0.12.0 and 0.13.0 say to run
`bin/rails rails_error_dashboard:install:migrations`. That is Rails' generic task for engines, and
by default it copies into `db/migrate/`. On an app with a separate error database it copies every RED
migration there, and the next `db:migrate` builds all of RED's tables in your main database. Use
the installer, as above. On an app without a separate database, the two copy the same files.

### Deploying

- Run the migrations in the deploy that ships the new version: `bin/rails db:migrate`, or
  `bin/rails db:prepare`, which is what the Docker entrypoint of a new Rails app runs.
- With a separate database, every environment in `config/database.yml` needs the
  `error_dashboard` entry, with `migrations_paths: db/error_dashboard_migrate`. If an environment
  has no entry, RED logs an error at boot and falls back to the main database, which has no RED
  tables, so that environment's errors are not recorded anywhere. `bin/rails rails_error_dashboard:verify`
  reports it.

## Releases that need a step

Upgrading across several versions? Do every row between your version and the new one. Each version
links to its full notes in the [CHANGELOG](https://github.com/AnjanJ/rails_error_dashboard/blob/main/CHANGELOG.md).

| Release | What to do |
|---|---|
| [0.8.2](https://github.com/AnjanJ/rails_error_dashboard/blob/main/CHANGELOG.md#082-2026-06-22) | Only if a fresh install of 0.4.0 to 0.8.1 stopped at `db:migrate`: see [Stuck at db:migrate](#stuck-at-dbmigrate-after-installing-040-to-081). |
| [0.9.1](https://github.com/AnjanJ/rails_error_dashboard/blob/main/CHANGELOG.md#091-2026-08-24) | **Can stop your app booting.** Outside `development` and `test`, RED refuses to boot on the default credentials (`gandalf` / `youshallnotpass`). Set `ERROR_DASHBOARD_USER` and `ERROR_DASHBOARD_PASSWORD` in every other environment. See [Dashboard Credentials](/rails_error_dashboard/docs/guides/configuration/#dashboard-credentials). |
| [0.11.0](https://github.com/AnjanJ/rails_error_dashboard/blob/main/CHANGELOG.md#0110-2026-08-26) | Optional. Errors captured before 0.11.0 have no environment. `bin/rails rails_error_dashboard:backfill_environments` fills it in from the snapshot each error already stores. |
| [0.11.6](https://github.com/AnjanJ/rails_error_dashboard/blob/main/CHANGELOG.md#0116-2026-09-07) | No action. Errors with messages longer than 500 characters start a new group once. See [Behaviour changes in 0.11.6](#behaviour-changes-in-0116). |
| [0.12.0](https://github.com/AnjanJ/rails_error_dashboard/blob/main/CHANGELOG.md#0120-2026-09-15) | No action. An unresolved error that recurs after the upgrade opens a new group, once. On PostgreSQL and SQLite, one migration merges any duplicate groups you already have. |
| [0.13.0](https://github.com/AnjanJ/rails_error_dashboard/blob/main/CHANGELOG.md#0130-2026-09-18) | Run three one-off tasks, in any order: `bin/rails error_dashboard:scrub_invalid_encoding` (SQLite and MySQL only), `bin/rails error_dashboard:backfill_resolved_at` (MTTR rises to its true value afterwards) and `bin/rails error_dashboard:digest_session_ids` (one-way). Also, "Won't fix" no longer reopens, and retention deletes errors by when they were last seen. |
| [0.14.0](https://github.com/AnjanJ/rails_error_dashboard/blob/main/CHANGELOG.md#0140-2026-09-20), [0.14.1](https://github.com/AnjanJ/rails_error_dashboard/blob/main/CHANGELOG.md#0141-2026-09-25) | No action. Overview, Analytics and several other pages now count events by when they happened, so some figures change. |
| [0.14.2](https://github.com/AnjanJ/rails_error_dashboard/blob/main/CHANGELOG.md#0142-2026-09-27) | **Can stop your app booting.** Outside `development` and `test`, RED also refuses to boot when a credential is blank, or when the password falls back to the published default (for example, when only `ERROR_DASHBOARD_USER` is set). The error names the problem. Set both variables to real values, or use an `authenticate_with` lambda. |
| [0.14.3](https://github.com/AnjanJ/rails_error_dashboard/blob/main/CHANGELOG.md#0143-2026-09-29) | If you ever ran `rails generate rails_error_dashboard:solid_queue`, replace the `config/queue.yml` it wrote: until you do, Solid Queue runs none of your app's delayed jobs. See [Solid Queue Setup](/rails_error_dashboard/docs/guides/solid-queue-setup/). On Rails before 8.1.4 or 7.2.4, [pin json below 3](#rails-before-814-or-724-pin-json-below-3). |
| [0.14.4](https://github.com/AnjanJ/rails_error_dashboard/blob/main/CHANGELOG.md#0144-2026-10-02) | No action, but three settings now do what their docs said, which can change behavior. `rate_limit_per_minute` is applied (default 300, the limit already in force, so only a value you set changes anything). `baseline_alert_severities` filters by the error's own severity, so baseline alerts start at the threshold (2 standard deviations by default) instead of 3. `ignored_exceptions` matches class objects as well as names. `error_dashboard:verify` now fails when a separate error database has no `config/database.yml` entry. |
| [0.15.0](https://github.com/AnjanJ/rails_error_dashboard/blob/main/CHANGELOG.md#0150-2026-10-15) | Run the installer and `db:migrate`, as in [The upgrade](#the-upgrade): one new migration, for missing-translation tracking. Behaviour to check: Send Test Error now reaches every channel, PagerDuty included; resolving in bulk closes linked issues; with source code integration on, only Ruby files and view templates under `app/` get View Source. |
| [0.16.0](https://github.com/AnjanJ/rails_error_dashboard/blob/main/CHANGELOG.md#0160-2026-10-15) | Run the installer and `db:migrate`, as in [The upgrade](#the-upgrade): two new migrations, for occurrence context history and the capture source. Behaviour to check: with source code integration on, errors reported through `ManualErrorReporter` no longer get View Source; Platform Comparison shows an app with errors on only one platform as "Not rated"; an invalid `git_branch_strategy` is now a warning at boot. |
| [0.16.1](https://github.com/AnjanJ/rails_error_dashboard/blob/main/CHANGELOG.md#0161-2026-10-20) | No action. Platform health scores change: an evenly split app can now be Healthy, a platform with nothing resolved in the period is scored on volume alone and says so, and a platform with no errors in the period gets no card. On Rails 7.0.0 to 7.0.8.7, RED now logs a warning at boot: upgrade to Rails 7.0.10 or later to record request errors. (RED 1.0 needs Rails 7.2.) |
| [0.16.2](https://github.com/AnjanJ/rails_error_dashboard/blob/main/CHANGELOG.md#0162-2026-10-22) | No action. |
| [0.17.0](https://github.com/AnjanJ/rails_error_dashboard/blob/main/CHANGELOG.md#0170-2026-10-29) | No migrations. Live updates stay off until you set `enable_live_updates = true`; a custom index view that subscribed to the old streams must render `red_live_updates_tags` instead, as in [Real-time updates](/rails_error_dashboard/docs/guides/real-time-updates/#upgrading-to-0170). API-only apps: RED no longer adds app-wide sessions or cookies, and the dashboard's cookie is `_rails_error_dashboard_session`. With `async_logging` and `custom_fingerprint` both on, custom-fingerprinted groups restart once. Messages over 10,000 characters and params over about 64 KB are cut, with a marker. |
| [0.18.0](https://github.com/AnjanJ/rails_error_dashboard/blob/main/CHANGELOG.md#0180-2026-10-31) | No migrations. If you use `webhook_urls`, three event names change and every post gains fields: see [Webhook changes in 0.18.0](#webhook-changes-in-0180). Several things are deprecated, none of which stops your app booting: see [Deprecations in 0.18.0](#deprecations-in-0180). |
| 1.0.0 | Needs Rails 7.2 and Ruby 3.3. See [0.x to 1.0](#0x-to-10). Run the installer and `db:migrate`, as in [The upgrade](#the-upgrade): three new migrations from 1.0.0-rc.2 and one more from 1.0.0-rc.3, listed in [The steps](#the-steps). On MySQL and MariaDB, code of yours that copies an error log's attributes into `insert_all` must leave out the new `group_identity` column, which MySQL refuses to write. If you schedule `CascadeDetectionJob`, give it `lookback_hours: 24`, still hourly. Optional: a fresh install's `user_id` columns are `bigint` from 1.0.0-rc.2, and an existing install keeps its own; to store user IDs over 2,147,483,647 on PostgreSQL or MySQL, [widen `user_id` to bigint](#widen-user_id-to-bigint). |

## 0.x to 1.0

1.0 is a stability release: from it on, what [docs/PUBLIC_API.md](https://github.com/AnjanJ/rails_error_dashboard/blob/main/docs/PUBLIC_API.md) lists changes only as
the [versioning policy](https://github.com/AnjanJ/rails_error_dashboard/blob/main/docs/VERSIONING.md) allows. Most of what changes in 1.0 is what it stops supporting.

### What you need first

- **Rails 7.2 or newer, and Ruby 3.3 or newer.** RED 1.0 is tested on Rails 7.2, 8.0 and 8.1, each with
  Ruby 3.3, 3.4 and 4.0. On Rails 7.0 or 7.1, or Ruby 3.2, Bundler won't install 1.0, and your app stays
  on 0.18.x, which keeps working and logs one warning at boot about it.
- **RED 0.18.x.** Upgrade to the latest 0.18 first, deploy it, and fix every warning starting
  `[Rails Error Dashboard] DEPRECATION:` in your logs, as in [Deprecations in 0.18.0](#deprecations-in-0180).
  The deprecated settings and the old rake task names still work in 1.0, and go in 2.0.

### What 1.0 removes

- **Support for Rails 7.0 and 7.1 and Ruby 3.2**, with every warning and workaround RED kept for them.
  That includes the boot warning for Rails 7.0.0 to 7.0.8.7, which can't run 1.0.
- **The `errors/_stats` partial and its five `red.errors.stats.*` locale keys.** No page has rendered it
  since 0.17.0. A custom view that renders `rails_error_dashboard/errors/stats` raises
  `ActionView::MissingTemplate` on 1.0; copy the partial from 0.18.x into your app to keep it.

Nothing in [docs/PUBLIC_API.md](https://github.com/AnjanJ/rails_error_dashboard/blob/main/docs/PUBLIC_API.md) is removed.

### What behaves differently

- **Async capture enqueues its job after the response is sent**, under a server that runs
  `rack.response_finished` callbacks, such as Puma. The request no longer waits for the queue: with
  Solid Queue on a database 1 ms away, capture added under 0.4 ms to a failing request instead of about
  8 ms. The work still runs on the same server thread, just after the response. If the process dies in
  between, that one error isn't recorded. Without the hook, outside a request, or with
  `config.enable_middleware = false`, the job is enqueued at once, as before. Sync capture is unchanged.
- **RED's own jobs retry on Rails' `:polynomially_longer` schedule.** The delays are the same as before;
  the random spread now follows your app's `retry_jitter` setting.
- **Notifications retry a delivery that failed for a passing reason** (from 1.0.0-rc.2). A Slack, Discord,
  Telegram, PagerDuty, email or webhook delivery that times out, can't connect, or gets a 429, a 5xx or an
  SMTP 4xx answer is tried again, three attempts in all. So a receiver can get the same alert more than
  once; a webhook receiver can drop the duplicates by their `X-Error-Dashboard-Delivery` header, as in
  [Delivery: at least once](/rails_error_dashboard/docs/reference/webhooks/#delivery-at-least-once).
  Each URL in `webhook_urls` now gets a job of its own, so a retry goes only to the URL that failed.
  Notification jobs 1.0.0-rc.1 had already queued still run after the upgrade, as rc.1 ran them: one job
  posts to every URL, and it carries no claim time, so if all its attempts fail the error waits out the
  notification cooldown instead of notifying again on its next occurrence.
- **A capture that fails says so in the log** (from 1.0.0-rc.2). `log_level` defaults to `:error`, and a
  capture that fails writes one line a minute for each place and kind of failure. The line names the
  classes involved and nothing from the request: no message, params, URL or backtrace. The lines RED
  wrote whatever the settings said, when its capture or storm-flush job failed or one of its jobs ran
  out of retries, now follow `log_level` too. If your initializer sets `config.log_level = :silent`, as
  the installer wrote it before 1.0.0-rc.2, RED still writes nothing; change it to
  `config.log_level = :error` to see these lines. They don't need `enable_internal_logging`, which gates
  only RED's more verbose warn, info and debug lines. With it on at `:debug`, the detail of each failure follows, its
  context filtered as RED stores it.
- **Every line RED logs follows `log_level`** (from 1.0.0-rc.4). Before, a notification that failed to send,
  a page's query that failed, a refused dashboard request, a deprecation and some others were written
  whatever it said. Now `:silent` stops them too, deprecations included, so look for those at the default,
  `:error`, before you upgrade to 2.0. One exception: a deprecated option assigned above
  `config.log_level = :silent` in your initializer is still logged, because the level isn't set yet. What
  was written by default still is, apart from five lines at debug level, which now need
  `enable_internal_logging = true` and `log_level = :debug`: a recurrence comment skipped by its hourly
  limit, a platform that couldn't be detected, a batch's applications that couldn't be loaded for live
  updates, and the backtraces of two failed live updates. Some failures moved from warn to error level: a
  webhook that is refused, a row a batch action can't change, a pause of live updates, an issue dropped
  after repeated failures, an unreadable locale file, a language that can't be saved and a user agent that
  can't be parsed. If an alert of yours counts RED's error lines, expect those in it.
- **Captures inside your transactions wait for them to end** (from 1.0.0-rc.2). A capture reported
  inside a transaction is written, or its job enqueued, once that transaction and every one around it
  have ended, so a rollback no longer takes it along. It keeps the time it was reported. Inside
  `while_preventing_writes` or a reading role it is written through the writing role. Each wait for a
  database connection lasts at most `capture_connection_timeout` (0.1 s), once; then the capture is
  dropped. `config.isolate_capture_writes = false` writes as 1.0.0-rc.1 did. See
  [Captures Inside Your Transactions](/rails_error_dashboard/docs/guides/configuration/#captures-inside-your-transactions).
- **The dashboard says when old errors aren't being deleted** (from 1.0.0-rc.2). While an error not seen
  for more than `retention_days` plus two days is still stored, every dashboard page shows a banner
  naming `RailsErrorDashboard::RetentionCleanupJob`. `retention_days` defaults to 90 and nothing in the
  gem schedules the job, so an install that never scheduled it sees the banner once an error has gone
  92 days unseen. Schedule the job daily, as in
  [Schedule the periodic jobs](/rails_error_dashboard/docs/production/#2-schedule-the-periodic-jobs), or set
  `config.retention_days = nil` to keep every error. The check is cached for an hour, and clears as soon
  as the job has deleted something.
- **The error page marks a typed name as unverified** (from 1.0.0-rc.2). The name recorded when an error is
  resolved or muted came from a text box, so anyone could type anyone's. With `config.dashboard_actor`
  set to a lambda that returns the signed-in user, for example `-> { current_user&.email }`, RED records
  that name instead. Without it, the typed name is kept and marked unverified. Names recorded before the
  upgrade were typed, so they show as unverified too. The assignee isn't marked: it is who should
  investigate, not who acted. The upgrade adds two columns; see
  [`dashboard_actor`](/rails_error_dashboard/docs/guides/configuration/#authentication--access).
- **RED's log lines start with `[RailsErrorDashboard]` once** (from 1.0.0-rc.2). Lines that carried it
  twice, carried none, or spelled it `[Rails Error Dashboard]` now start with `[RailsErrorDashboard]`, once,
  and a deprecation warning starts `[RailsErrorDashboard] DEPRECATION:`. If a log filter or alert of yours
  matches the old spelling, change it.
- **A cascade's probability is a share** (from 1.0.0-rc.3). It is how many of the earlier error's occurrences
  the later one followed, from 0% to 100%, and the error page shows both numbers. Before, a cascade that
  happened every time fell to 52% and then 36% over three hourly runs, and one could show over 100%. Those
  figures can't be converted: cascades detected before the upgrade are hidden, each comes back once
  detection finds its pair again, and the rest are deleted after 30 days. A pair is stored only when it is seen more often than chance would give.
  Schedule `RailsErrorDashboard::CascadeDetectionJob` hourly with `lookback_hours: 24`; its default is now
  24, and overlapping windows no longer count twice. A 1-hour lookback keeps out weaker cascades onto
  frequent errors that a 24-hour lookback stores: when both errors happen 10 times an hour and the later
  one follows 6 of those 10, only the 24-hour lookback stores the pair. Until `db:migrate` has run,
  detection logs one line and does nothing. In `error_cascades`, each cascade gains `parent_occurrences`. See
  [Error Cascades](/rails_error_dashboard/docs/features/advanced-error-grouping/#error-cascades).
- **An app imports only its own crash files** (from 1.0.0-rc.3), when `enable_crash_capture` is on. Before, the
  first app on a machine to boot imported every app's crashes from the temp directory. A crash file from before
  1.0.0-rc.2 that is still in the temp directory doesn't say whose it is, so it is left there: boot the app
  once on its old version first if it has just crashed. See
  [Process Crash Capture](/rails_error_dashboard/docs/features/#process-crash-capture-v040).
- **Only the user that wrote a crash file can read it** (from 1.0.0-rc.3), when `enable_crash_capture` is on.
  Before, the umask decided, and usually every user of the machine could. A job worker that runs as another
  user no longer imports the web server's crashes; the web server does, on its next boot. To let the worker
  import them, see "Who can read them" under [Process Crash Capture](/rails_error_dashboard/docs/features/#process-crash-capture-v040).
- **Code beside the app in a release directory keeps its groups across deploys** (from 1.0.0-rc.3). This
  concerns an app whose `Rails.root` is below the directory each deploy creates, such as
  `releases/20261230101010/apps/web` in a monorepo. An error raised in an engine, a path gem or a script
  outside `apps/web` started a new group on every deploy; now its path is counted and stored from
  `Rails.root`, as `../../engines/bill/lib/bill.rb`. The deploy that brings the upgrade starts those groups
  once more, as every deploy did, and later ones don't. Nothing changes for an app deployed to the same
  path every time. See [Grouping](https://github.com/AnjanJ/rails_error_dashboard/blob/main/docs/PUBLIC_API.md#grouping).
- **Storm counts queued before the upgrade keep their full path** (from 1.0.0-rc.3). An error first
  recorded by a storm flush now shows its file from `Rails.root`, as other errors do. A flush that the old
  version had queued, and the new one runs, still shows the server's full path, such as
  `/srv/shop/releases/20261230101010/app/models/cart.rb`. This happens once, for the jobs waiting in the
  queue during that deploy. Grouping is not affected, and there is nothing to do.
- **An engine's crash is no longer in the group of your app's file of the same name** (from 1.0.0-rc.3), when
  `enable_crash_capture` is on. A crash in `engines/bill/app/models/invoice.rb` was counted as one in your
  app's `app/models/invoice.rb` when both had the same class and message. So was one in the `lib/` file of an
  engine beside the app, as in a monorepo. If your app has a file of that name, the engine's crash starts a
  new group once, and the old group stays your app's. If your app has no file of that name, the engine's
  crash keeps its group. Your app's own crashes keep theirs.
- **A crash is stored under the environment that raised it** (from 1.0.0-rc.3), when `enable_crash_capture` is
  on. Before, it was stored with none, so the environment filter didn't find it, and environments that share a
  database shared its group. A crash seen in two environments now makes two groups. A group from before the
  upgrade goes, with its count, to the environment that crashes that way first. A crash file from before the
  upgrade names no environment: its crash gets the one of the process that imports it.
- **An engine's lines in a backtrace name the engine** (from 1.0.0-rc.3). This concerns an engine or a path gem
  outside `Rails.root`, as in a monorepo. Its `app/models/invoice.rb` was stored and shown as
  `app/models/invoice.rb`, and View Source opened your app's file of that name if there was one. It is now
  `../../engines/bill/app/models/invoice.rb`, and View Source and the repository link lead to the engine's
  file. Grouping doesn't change. Errors stored before the upgrade keep their old lines. If you
  set `config.root` to a symlink yourself, an engine's lines stay as they were: set it to the real path.
- **On Rails 7.2, RED's own jobs reach the queue at once** (from 1.0.0-rc.3), as on 8.0 and 8.1. Rails 7.2
  held a job enqueued inside a transaction until your commit with most queue adapters, Sidekiq's and Solid
  Queue's among them, so a rollback dropped it. RED's jobs no longer follow `enqueue_after_transaction_commit`.
  Your own jobs keep your setting. With `isolate_capture_writes` on, the default, there is nothing to do: a
  capture inside your transaction waits for it to end, and enqueues its jobs then. With
  `config.isolate_capture_writes = false`, a capture is written inside your transaction, and with a queue
  outside that database (Redis, or Solid Queue in a database of its own) its notification job can run before
  your transaction commits the error's row. The job then finds no error, sends nothing and isn't tried again.
  Leave `isolate_capture_writes` on if you rely on those notifications.
- **A failed job's arguments are stored as references** (from 1.0.0-rc.4). Before, a record given to a job was
  stored with all of its columns, except those your `filter_parameters` name, so a customer's phone number or
  address could be in the error's `request_params`, and in the generic webhook and Copy for LLM. Now a record is
  stored as its GlobalID, such as `gid://shop/Customer/42`, inside hashes and arrays too. An object without one,
  such as an unsaved record, a Struct or a relation, is stored as its class name. Strings, numbers, symbols and
  times are stored as before. Errors stored before the upgrade keep the columns they have until they are
  deleted, by retention (`retention_days`) or by hand: delete a failed job's old errors if its records hold
  personal data.
- **Records you add to a capture's context are stored as references too** (from 1.0.0-rc.4): those in `params`,
  `additional_context` and `metadata`, given to `Rails.error.report`, `Rails.error.set_context` or
  `ManualErrorReporter`. They follow the rules for a job's arguments above, so an object that isn't plain data,
  such as a Struct, a Set or a URI, is now stored as its class name: pass `to_h`, `to_a` or `to_s` of it to keep
  what it holds. `ActionController::Parameters` are stored as their values, permitted or not; before, unpermitted
  ones in `params` lost the error. So did a value in `params` or `additional_context` that isn't a hash, such as
  a record or an array: it is now stored under that key. The request's own params are stored as before, and so are errors stored
  before the upgrade, until they are deleted.

### The steps

1. On RED 0.18.x, move the app to Rails 7.2+ and Ruby 3.3+, and deploy.
2. Clear the 0.18 deprecation warnings, as above.
3. Point the Gemfile at 1.0 and run [the upgrade](#the-upgrade). From 1.0.0-rc.2 the installer copies three
   migrations: one adds the two columns behind the unverified mark above; on PostgreSQL, one rebuilds the
   group-identity index if a failed build left it invalid or missing; on MySQL and MariaDB, one adds a
   `group_identity` column with a unique index. The last two merge duplicate error groups before they build
   the index, and do nothing on other databases. From 1.0.0-rc.3 it copies a fourth, which adds two columns
   to the cascade patterns table on every database. To try a release candidate, name its version exactly as
   RubyGems lists it, because Bundler takes a prerelease only when the Gemfile names one.
4. Run `bin/rails rails_error_dashboard:verify`, then deploy.

Before 1.0.0.rc1 and again before 1.0.0, a fresh app is upgraded from the latest patch of every 0.x
minor on SQLite, PostgreSQL and MySQL. 0.4.2, 0.5.15, 0.6.4 and 0.7.2, and 0.1.38 on MySQL, can't be installed fresh
(each fails its own migrations), so those starting points are untested. An app already running one of
them reached it through earlier releases; if your upgrade from one fails, please open an issue.

## Widen `user_id` to bigint

From 1.0.0-rc.2, a fresh install creates the two `user_id` columns as `bigint`, unless your app sets
`primary_key_type`. An existing install keeps the type its first migration gave it: a 4-byte
`integer` on PostgreSQL and MySQL when your app doesn't set `primary_key_type`. A user ID over
2,147,483,647 doesn't fit in that column, and RED stores the error without its user ID. SQLite's
integer columns hold 8 bytes, so a SQLite install needs nothing.

To keep those IDs, widen both columns with a migration of your own:

```ruby
class WidenRailsErrorDashboardUserIds < ActiveRecord::Migration[7.2]
  def up
    change_column :rails_error_dashboard_error_logs, :user_id, :bigint
    change_column :rails_error_dashboard_error_occurrences, :user_id, :bigint
  end

  def down
    change_column :rails_error_dashboard_error_logs, :user_id, :integer
    change_column :rails_error_dashboard_error_occurrences, :user_id, :integer
  end
end
```

On PostgreSQL and MySQL this rewrites both tables and locks each one while it runs. RED's writes
wait for the lock, and with sync capture so does the request that raised the error. Run it when
traffic is low. With a separate error database, put the migration in `db/error_dashboard_migrate/`
and run `bin/rails db:migrate:error_dashboard`.

## Webhook changes in 0.18.0

Check your receiver before you deploy if you post to `config.webhook_urls`. This is the contract 1.x
keeps, so it's the last time these names change. See the [Webhook contract](/rails_error_dashboard/docs/reference/webhooks/).

Three events have new names:

| Before | Now |
|---|---|
| `error_storm_detected` | `storm.detected` |
| `new_error_notifications_suppressed` | `notifications.suppressed` |
| `baseline_anomaly` | `baseline.anomaly_detected` |

`error.created` keeps its name. RED doesn't send the old names as well, so a receiver that matches on
them stops matching when you upgrade. If old and new versions run side by side during a deploy, accept
both names until it finishes. Jobs already in the queue post the new names.

Every post gains:

- **`version`** in the body, set to `1`.
- **`timestamp`** in the body, always UTC. Storm and burst bodies didn't have one. The other two did,
  in the app's zone, so with a non-UTC `config.time_zone` you'll see `+05:30` become `Z`. That's the
  same instant, but a receiver comparing it as a string will notice. Other time fields don't change.
- **`X-Error-Dashboard-Event`**, which only `error.created` had.
- **`X-Error-Dashboard-ID`** on `baseline.anomaly_detected`, as well as `error.created`.

Every other field keeps its name, type and meaning. Signatures still cover the exact bytes sent. Slack,
Discord, Telegram, PagerDuty and email messages don't change.

## Deprecations in 0.18.0

Nothing here stops your app booting. Each one logs a warning once, starting
`[RailsErrorDashboard] DEPRECATION:` (`[Rails Error Dashboard] DEPRECATION:` before 1.0.0-rc.2), and keeps
working until the release shown.

| If you use | Do this | Goes in |
|---|---|---|
| `config.async_adapter` | Delete the line. RED's jobs run on your app's Active Job adapter, and this never changed that | 2.0 |
| `config.llm_observability_content_capture` | Delete the line. It was reserved and never used | 2.0 |
| `USE_SEPARATE_ERROR_DB` | Set `config.use_separate_database` in your initializer, and unset the variable | 2.0 |
| `rails generate rails_error_dashboard:solid_queue` | Run `bin/rails rails_error_dashboard:verify`, which makes the same checks | Gone in 0.18.0 |

The rake tasks have one namespace now. The old names still run, and print a deprecation to standard
error, until 2.0, so update your scripts and cron entries when you can:

| Old name | New name |
|---|---|
| `error_dashboard:verify` | `rails_error_dashboard:verify` |
| `error_dashboard:list_applications` | `rails_error_dashboard:list_applications` |
| `error_dashboard:backfill_application` | `rails_error_dashboard:backfill_application` |
| `error_dashboard:app_stats` | `rails_error_dashboard:app_stats` |
| `error_dashboard:cleanup_resolved` | `rails_error_dashboard:cleanup_resolved` |
| `error_dashboard:diagnostic_dump` | `rails_error_dashboard:diagnostic_dump` |
| `error_dashboard:retention_cleanup` | `rails_error_dashboard:retention_cleanup` |
| `error_dashboard:scrub_invalid_encoding` | `rails_error_dashboard:scrub_invalid_encoding` |
| `error_dashboard:backfill_resolved_at` | `rails_error_dashboard:backfill_resolved_at` |
| `error_dashboard:digest_session_ids` | `rails_error_dashboard:digest_session_ids` |
| `error_dashboard:send_digest` | `rails_error_dashboard:send_digest` |

**Rails and Ruby.** RED 1.0 requires Rails 7.2 and Ruby 3.3. On anything older, this version logs one
warning and keeps working. See the [versioning policy](https://github.com/AnjanJ/rails_error_dashboard/blob/main/docs/VERSIONING.md)
for how long 0.x is supported.

## Rails before 8.1.4 or 7.2.4: pin json below 3

json 3.0, released in September 2026, rejects options that older Rails versions still pass. On an
affected app, dashboard pages return 500 and errors can fail to be captured, without any message.
The bug is in Rails, not RED, so other JSON code in your app can fail the same way.

Affected: every Rails 8.0, 7.1 and 7.0 release, 7.2.3 and older, and 8.1 before 8.1.4. Rails 8.1.4
and 7.2.4 carry the fix. Until you can move to one of those, add this to your `Gemfile`:

```ruby
gem "json", "< 3"
```

Then run `bundle update json`. Remove the pin once you're on Rails 8.1.4, 7.2.4 or newer.

On Rails 7.2, check that you really got 7.2.4: it caps `minitest` below 6 and `connection_pool`
below 3, which 7.2.3 doesn't, so Bundler can keep you on 7.2.3 while it moves json to 3.0. Require
it with `gem "rails", "~> 7.2.4"`. Since 0.14.4, `bin/rails rails_error_dashboard:verify` warns when json
3 runs on a Rails it breaks.

## Stuck at db:migrate after installing 0.4.0 to 0.8.1

A fresh install of any version from 0.4.0 to 0.8.1 stops at `db:migrate` with an error such as
`duplicate column name: instance_variables`: two of RED's migrations in those versions add the same column.
0.8.2 fixed the migration, but an app installed on one of those versions still has the broken copy,
and every later `db:migrate` stops at it. To recover:

1. Update the gem: `bundle update rails_error_dashboard`.
2. List RED's migration files that never ran:

   ```sh
   bin/rails runner 'ran = RailsErrorDashboard::ErrorLogsRecord.connection.select_values("SELECT version FROM schema_migrations").map(&:to_s); puts Dir["db/{migrate,error_dashboard_migrate}/*rails_error_dashboard*.rb"].reject { |f| ran.include?(File.basename(f)[/\A\d+/]) }'
   ```

3. Delete the files it lists. None of them ever ran, so nothing in your database depends on them.
4. Run [the upgrade](#the-upgrade): the installer copies fixed versions of those migrations, and
   `db:migrate` runs them.

## Old mount path for apps installed before 0.5.8

Before 0.5.8 the installer mounted the dashboard at `/error_dashboard`. Since then it mounts it at
`/red`. An upgrade never changes your route, so those apps keep `/error_dashboard`, and wherever
these docs say `/red` you should use your own path. Your mount line is in `config/routes.rb`:

```ruby
mount RailsErrorDashboard::Engine => "/error_dashboard"
```

To move the dashboard to `/red`, change the path in that line.

## Behaviour changes in 0.11.6

0.11.6 changed how two kinds of data are stored. Neither needs any action.

**Fingerprints for messages longer than 500 characters.** The error fingerprint now hashes only the
first 500 characters of the message, on the normal capture path and on the storm-protection path
alike. Before 0.11.6 the two paths hashed different lengths, so a long-message error could split
across two groups. After the upgrade, an error whose message runs past 500 characters gets a new
group on its next occurrence. The old group keeps its status and history and stops receiving
counts. Errors with shorter messages, and errors with a custom fingerprint, are unaffected.

**String metadata is fitted to its columns.** Before 0.11.6 an over-long string value (a
300-character `app_version`, say) made the insert fail on MySQL in strict mode, and the error was
lost. String columns are now truncated to their limit before writing, on every adapter, using 255
characters where the adapter declares none. On PostgreSQL and SQLite, which used to store such
values in full, `app_version`, `git_sha`, `error_type`, `controller_name`, `action_name` and the
other string columns are now capped at 255 characters. Grouping is unaffected: the fingerprint is
computed before truncation.
