# Rails Error Dashboard

[![Gem Version](https://badge.fury.io/rb/rails_error_dashboard.svg)](https://badge.fury.io/rb/rails_error_dashboard)
[![Downloads](https://img.shields.io/gem/dt/rails_error_dashboard)](https://rubygems.org/gems/rails_error_dashboard)
[![License: MIT](https://img.shields.io/badge/License-MIT-yellow.svg)](https://opensource.org/licenses/MIT)
[![Tests](https://github.com/AnjanJ/rails_error_dashboard/workflows/Tests/badge.svg)](https://github.com/AnjanJ/rails_error_dashboard/actions)
[![Sponsor](https://img.shields.io/badge/Sponsor-GitHub%20Sponsors-ea4aaa?logo=githubsponsors)](https://github.com/sponsors/AnjanJ)
[![Buy Me A Coffee](https://img.shields.io/badge/Buy%20Me%20A%20Coffee-support-yellow?logo=buymeacoffee)](https://buymeacoffee.com/anjanj)

**Rails-native error tracking for failure investigation — see the Ruby state and Rails runtime health behind every exception. Self-hosted, inside your app, in your own database. The gem is MIT and free forever.**

```ruby
gem "rails_error_dashboard"
```

```bash
bundle install
rails generate rails_error_dashboard:install
rails db:migrate
```

Open `/red`, then send a test error from its Settings page. No monitoring account or ingestion service is required.

[Try the live demo](https://rails-error-dashboard.anjan.dev) (`gandalf` / `youshallnotpass`) · [Read the documentation](https://anjanj.github.io/rails_error_dashboard/) · [View on RubyGems](https://rubygems.org/gems/rails_error_dashboard)

> Supports Rails 7.2–8.1 and Ruby 3.3–4.0, and CI runs every supported Ruby against every supported Rails version. [VERSIONING.md](docs/VERSIONING.md) says what 1.0 promises, and [PUBLIC_API.md](docs/PUBLIC_API.md) lists the public API.

## See the Ruby state and Rails runtime health behind every exception

Rails Error Dashboard (RED) is an open-source, self-hosted Rails engine for investigating production failures. It helps you answer not only **what failed**, but **what was happening inside Ruby and Rails when it failed**.

- Inspect local variables and the raising object's instance variables before the stack unwinds.
- See error-time Active Record, Puma, job queue, GC, memory and process health.
- Follow the SQL, cache, controller, job, mailer and other Rails events leading to the exception.
- Stay safe during error floods with progressive, count-preserving storm protection.
- Keep exception data on infrastructure you control.

![Local and instance variables captured at the raise, scrubbed with filter_parameters](docs/images/local-variables.png)

## The questions RED helps you answer

A stack trace tells you where execution stopped. RED helps you investigate the state behind it:

- What did `params`, local variables and objects such as `@order` contain?
- Was the Active Record pool exhausted?
- Was Puma out of thread capacity or building a backlog?
- Were jobs failing or queues growing?
- Was the process under GC, memory, descriptor or system pressure?
- Which SQL queries, cache operations or Rails events preceded the failure?
- Did a deploy introduce the error?
- Can the failing request become a cURL reproduction or RSpec regression-test scaffold?

## What makes RED different

### Failure-time Ruby state

Optionally capture local variables and — something no other error tracker does — the raising receiver's instance variables at `TracePoint(:raise)`, with bounded serialization and your Rails `filter_parameters` applied to sensitive values. Binding objects are never retained.

### Failure-time Rails health

Attach connection-pool, Puma, background-job, GC, memory, file-descriptor, TCP, RubyVM and YJIT state to the error record, refreshed on every captured occurrence — not merely to a separate periodic metrics chart. Every APM has these as time-series; none attaches them to the error. Opt-in; the procfs-backed fields are Linux-only.

### Monitoring that degrades safely

During an error flood, RED progressively reduces captured context and database work, keeps a fresh exemplar every minute, records the storm in a Storm History ledger and reconciles exact in-process occurrence counts onto the error records. On by default.

### Rails-specific investigation

Connect exceptions with SQL, caching, Active Job, Action Cable, Active Storage, Rack::Attack, deprecations and other Rails subsystems from one dashboard.

### Things no other tracker does

Verified against Sentry, Honeybadger, AppSignal, Rollbar, Bugsnag, Airbrake, Raygun, New Relic, Datadog, Scout, Skylight and every self-hosted Rails tracker in August 2026 ([the ledger](.shipkit/research/red-unique-features-verified.md)):

- **Copy as RSpec** — a runnable request spec generated from the captured request (Sentry offers curl only).
- **Swallowed-exception aggregate** — raise-vs-rescue ratio per location, no APM span needed (Datadog's paid APM detects rescued exceptions but keeps no aggregate).
- **Rack::Attack ledger** — throttle, blocklist and track events persisted with per-rule stats and an AI-crawler classifier; rack-attack ships no UI of its own.
- **Codeberg issue tracking**, alongside GitHub, GitLab and Linear with two-way sync.
- **The tracker instruments itself** — its capture pipeline exported as OpenTelemetry spans, so you can audit its overhead in your own APM.

## How RED compares

| Basic embedded tracker | General SaaS monitoring | RED |
|---|---|---|
| Stack trace and context | Cross-language telemetry and managed ingestion | Deep failure-time Ruby/Rails state inside the application boundary |
| Lightweight and local | Strong distributed and frontend observability | Rails-specific operational investigation and storm-safe local capture |

That makes RED a self-hosted Sentry alternative for teams that want Rails-specific depth and need error data to stay inside the application boundary — not a replacement for cross-language telemetry. RED has no mobile SDKs, no merge/split, no MCP server and no hosted operations.

## Choose how you run it

- Store data in the application's existing PostgreSQL, MySQL/Trilogy or SQLite database.
- Isolate monitoring writes in a separate error database.
- Use synchronous writes, or async logging through your app's own Active Job backend (Sidekiq, Solid Queue, GoodJob or Rails' in-process `:async`).
- Track several Rails applications through a shared database.

No RED licence or event-ingestion fee, and no plan limits — your database is the only cap, and storm protection deliberately sheds context during floods.

---

### Screenshots

**Dashboard Overview** — Live error stats, severity breakdown, and trend charts.

![Dashboard Overview](docs/images/dashboard-overview.png)

**Error Detail** — Full stack trace, cause chain, enriched context, and workflow management.

![Error Detail](docs/images/error-detail.png)

**AI Help** — Optional OpenAI or Anthropic assistance streamed directly inside the error detail page.

![AI Help](docs/images/ai-help.png)

---

## From the Community

> All three [self-hosted alternatives] had an issue with error backtrace when using Turbo — RED did fix it… solid_errors and Faultline are not very active projects, RED is very active and @AnjanJ is very responsive in fixing issues. So, RED was my final choice.
>
> — **Gael Marziou** ([@gmarziou](https://github.com/gmarziou)) · [read the full discussion](https://github.com/AnjanJ/rails_error_dashboard/discussions/116)

---

## Safety, performance and compatibility

- **Host-app safety** — nothing in the capture path raises into your app; every subscriber and callback is rescue-wrapped, `Thread.current` is cleaned up in `ensure`, and the original exception is always re-raised. Variables, health and breadcrumbs are opt-in and off by default; storm protection is on by default and fails open.
- **Performance** — the storm-protection hot path is a digest plus an atomic increment with no I/O; the figures quoted below are medians from [`bin/benchmark`](bin/benchmark), which is in this repo, not in the gem, and runs in CI on every push to main. Each names the runner it came from. The budgets: capture under 5 ms before the response, the health snapshot under 1.5 ms, the storm check under 15 µs and a breadcrumb under 10 µs. With async logging (the installer's default) under a server that runs `rack.response_finished` callbacks, such as Puma, the job is enqueued after the response is sent; on deploy-sized containers on AMD EPYC 7763, AMD EPYC 9V74 and arm64 Neoverse-N2 runners with the database 1 ms away, capture took 188 to 321 µs before the response, and the enqueue 7.3 to 8.6 ms after it, on Solid Queue. Without `config.async_logging`, RED captures synchronously, saving the error before the response is sent. In deploy-shape runs on AMD EPYC 9V45 and 7763 and arm64 Neoverse-N2 runners, sync capture took 3.23 to 6.78 ms (medians) with the database on the same runner, and 11.84 to 16.38 ms with the database 1 ms away, against the 5 ms budget.
- **Security** — HTTP Basic Auth or your own `authenticate_with` lambda (Devise, Warden, session); your Rails `filter_parameters` are applied to params, variables and breadcrumbs; prompts are never recorded by LLM observability. Vulnerability reports: [SECURITY.md](SECURITY.md).
- **Compatibility** — Rails 7.2–8.1, Ruby 3.3–4.0, PostgreSQL, MySQL 8.0 or later, MariaDB 10.11 or later (mysql2 or Trilogy), or SQLite; live updates are opt-in (`enable_live_updates`) and need `turbo-rails` plus ActionCable (no polling fallback); the gem's own CSS/JS is inline but Bootstrap JS, Chart.js, highlight.js and Google Fonts load from CDNs, so it is not air-gap clean.

---

## Features

### Core (Always Enabled)

Error capture from controllers, jobs, and middleware. Custom-designed dashboard with dark/light mode, search, filtering, and opt-in live updates (with `turbo-rails` + ActionCable in the host). Analytics with trend charts, severity breakdown, and spike detection. Workflow management with assignment, priority, snooze, mute/unmute (notification suppression), comments, and batch operations. Security via HTTP Basic Auth or custom lambda (Devise, Warden, session-based). Exception cause chains, enriched HTTP context, custom fingerprinting, CurrentAttributes integration, auto-reopen on recurrence, and sensitive data filtering — all built in.

### Optional Features

<details>
<summary><strong>Storm Protection — Circuit Breaker + Adaptive Sampling</strong></summary>

When the error rate spikes (a bad deploy throwing thousands of errors a minute), the nightmare scenario for any in-process tracker is amplifying the outage with its own database writes. Storm protection is designed to **shed the gem's own expensive work first** — ON by default. Its cost is measured (see Overhead below).

- **Per-fingerprint caps:** past N occurrences/minute per error, context is shed, then rows are sampled deterministically (a fresh exemplar is always kept each minute)
- **Global circuit breaker:** sustained floods flip the gem to count-only mode — zero per-event I/O, exact in-memory counts reconciled onto error records every 30s. Async mode is gated too (a SolidQueue enqueue is itself a DB write)
- **One storm notification** replaces hundreds of per-error pings; auto-issue creation is capped (default 5 per 10 min) so a storm of new errors can't open 500 GitHub/Linear issues
- **Honest accounting:** a dashboard banner during/after the storm, a Storm History page with exact counts of everything shed, and `reached_open`/peak-rate per episode. Counts are never extrapolated
- **Calm-weather economy:** after 25 full-context captures of the same error per day, context is sampled (occurrence counting unaffected)
- **Fails open:** any internal storm-protection error means full capture. Protection can never be the thing that loses an error

```ruby
config.enable_storm_protection = true  # default
config.storm_open_threshold_per_second = 50  # per process
```

All thresholds are per process and individually configurable. Disable with one flag.

**Overhead:** the check is a digest plus an atomic increment; there is no I/O on the hot path. [`bin/benchmark`](bin/benchmark) measures a median per error of 4.95µs calm, 6.58µs shedding and 6.40µs with the breaker open on CI's AMD EPYC 9V45 runner, and 8.78µs, 12.05µs and 11.88µs on its AMD EPYC 7763 runner, against a 15µs budget. Both have 4 CPUs and run Ruby 3.4.12 with YJIT on, Rails 8.1.4 and SQLite.
</details>

<details>
<summary><strong>Breadcrumbs — Request Activity Trail</strong></summary>

See exactly what happened before the crash — SQL queries, controller actions, cache operations, job executions, and mailer deliveries captured automatically via `ActiveSupport::Notifications`.

- Automatic capture — zero config beyond the enable flag
- N+1 query detection with aggregate patterns page
- Deprecation warnings with aggregate view (needs the host's deprecation behaviour to include `:notify`; only requests that later raised are seen)
- Custom breadcrumbs via `RailsErrorDashboard.add_breadcrumb("checkout started", { cart_id: 123 })`
- Safe by design — fixed-size ring buffer, thread-local, every subscriber wrapped in rescue

```ruby
config.enable_breadcrumbs = true
```

[Complete documentation →](docs/FEATURES.md#breadcrumbs--request-activity-trail-new)
</details>

<details>
<summary><strong>System Health Snapshot</strong></summary>

Know your app's runtime state at the moment of failure — GC stats, process memory, thread count, connection pool utilization, Puma thread stats, RubyVM cache health, YJIT compilation stats, and deep runtime insights captured automatically.

- Every metric is individually rescue-wrapped. The in-process metrics take a median of 0.45 ms on an AMD EPYC 9V45, 0.80 ms on an AMD EPYC 7763, 0.85 ms on an AMD EPYC 9V74, 1.24 ms on an Intel Xeon Platinum 8573C and 1.23 ms on an arm64 Neoverse-N2, against a 1.5 ms budget ([`bin/benchmark`](bin/benchmark), on CI's shared runners). The one exception is job-queue depth (five `COUNT`s for Solid Queue, a Redis round-trip for Sidekiq): those are queries against your queue store, cached for 10 s per process and switchable off with `config.system_health_queue_stats = false`
- No ObjectSpace scanning, no Thread backtraces, no subprocess calls
- RubyVM.stat: constant cache invalidations, shape cache stats
- YJIT runtime stats: compiled iseqs, invalidation count, code region sizes
- **v0.5.2** — File descriptor utilization, system load averages, system memory pressure, TCP connection states, GC context (trigger reason, last major/minor), process swap and peak RSS — all with color-coded danger indicators

```ruby
config.enable_system_health = true
```

[Complete documentation →](docs/FEATURES.md#system-health-snapshot-new)
</details>

<details>
<summary><strong>N+1 Detection + Deprecation Warnings</strong></summary>

Cross-error N+1 detection grouped by SQL fingerprint, and aggregate deprecation warnings with occurrence counts.

![Deprecation Warnings](docs/images/deprecations.png)

![N+1 Query Patterns](docs/images/n-plus-one-queries.png)

Requires breadcrumbs to be enabled. Deprecations are seen only when the host's `ActiveSupport::Deprecation` behaviour includes `:notify` (the production default does not) and only inside requests that later raised.

**Missing translations** — opt in with `config.enable_missing_translation_tracking = true` and RED counts every key your app looked up and did not have, by locale, with the first call site, on its own page. No breadcrumbs needed; it wraps `I18n.exception_handler` and delegates to the handler you already had. [Details →](docs/FEATURES.md#missing-translation-tracking)

[Complete documentation →](docs/FEATURES.md#n1-query-detection)
</details>

<details>
<summary><strong>Operational Health Panels — Jobs, Database, Cache, ActionCable</strong></summary>

**Job Health** — Aggregates the queue stats captured on each error (Sidekiq, SolidQueue or GoodJob auto-detected; needs `enable_system_health`). Not a live queue view — a per-error table with adapter badge, failed count (color-coded), sorted worst-first.

![Job Health](docs/images/job-health.png)

**Database Health** — PgHero-style live PostgreSQL stats (table sizes, unused indexes, dead tuples, vacuum timestamps) plus historical connection pool data from error snapshots. PostgreSQL-only for the system-table views; MySQL and SQLite show connection pool stats and hide the rest.

![Database Health](docs/images/database-health.png)

**Cache Health** — Per-error cache performance sorted worst-first.

![Cache Health](docs/images/cache-health.png)

**ActionCable Health** — Track WebSocket channel actions, transmissions, subscription confirmations, and rejections. Dashboard page at `/errors/actioncable_health_summary` with channel breakdown sorted by rejections. System health snapshot captures live connection count and adapter.

```ruby
config.enable_actioncable_tracking = true  # requires enable_breadcrumbs = true
```

**ActiveStorage Health** — Track file uploads, downloads, deletes, and existence checks across storage services (Disk, S3, GCS, Azure — any ActiveStorage backend). Dashboard page at `/errors/activestorage_health_summary` with per-service operation counts, average and slowest durations. Helps identify slow storage operations correlating with errors. The page opens with a live reachability card (one `exist?` for a key that is never stored, against the configured service), and `GET /error_dashboard/health` reports the same probe as its `active_storage` check.

```ruby
config.enable_activestorage_tracking = true  # requires enable_breadcrumbs = true
```

**Health Check** — `GET /error_dashboard/health` answers in JSON whether the dashboard itself can still capture and show errors: the error database (`SELECT 1`, tables present), last capture time, the Active Job adapter and Solid Queue config problems, the storm breaker state and the gem version. 503 when the error database is down, so an uptime monitor can watch the watchmen. Authenticated like every other route. [Reference →](docs/API_REFERENCE.md#health-check)

[Complete documentation →](docs/FEATURES.md#job-health-page)
</details>

<details>
<summary><strong>LLM Observability — Calls, Tokens, Cost, Tool Use</strong></summary>

Capture your app's LLM calls — through a Faraday middleware, OpenTelemetry GenAI spans or a manual notification; nothing is auto-instrumented — as breadcrumbs on the error that follows, with model, latency, token counts, estimated USD cost and tool-use requests. When a request crashes, you see the chat completion that preceded it: which model was called, how long it took, what it cost, and which tools it asked to invoke.

- Three capture paths — pick whichever matches your stack
- Cost estimated from a built-in pricing table (Claude 4.x, GPT-4o/o1, Gemini 2.5) — override per-model via `config.llm_pricing_overrides`
- Tool-call requests summarized inline; tool *execution* spans captured separately via the OTel path
- Prompts and completions are **never recorded** — only token counts and metadata
- Same host-app safety guarantees as the rest of the gem — never raises, never blocks the request, every callback rescue-wrapped

```ruby
config.enable_breadcrumbs        = true   # required — LLM crumbs ride the breadcrumb pipeline
config.enable_llm_observability  = true
# Optional — override the built-in pricing table for your account
# config.llm_pricing_overrides = { "claude-sonnet-4-6" => { input: 3.0, output: 15.0 } }
```

**Path A — `ruby-openai` (Faraday middleware)**

```ruby
# Gemfile already has: gem "ruby-openai"
client = OpenAI::Client.new do |f|
  f.use RailsErrorDashboard::Integrations::LlmMiddleware
end
```

**Path B — `ruby_llm` (OpenTelemetry)**

`ruby_llm` doesn't expose a Faraday hook, but the thoughtbot OTel instrumentation gem emits GenAI-semconv spans that our SpanProcessor picks up automatically.

```ruby
# Gemfile
gem "ruby_llm"
gem "opentelemetry-sdk"
gem "opentelemetry-instrumentation-ruby_llm"

# config/initializers/opentelemetry.rb
OpenTelemetry::SDK.configure do |c|
  c.use "OpenTelemetry::Instrumentation::RubyLLM"
end
```

The dashboard's `LlmSpanProcessor` registers itself with `OpenTelemetry.tracer_provider` during engine boot — no extra wiring.

**Path C — anything else (Anthropic official SDK, Net::HTTP, gRPC, Ollama, …)**

The official `anthropic` gem uses `Net::HTTP` directly (no Faraday hook), and many local-inference setups don't run OTel. Wrap any LLM call in `ActiveSupport::Notifications.instrument` — pass a mutable Hash so token counts can be filled in *after* the call:

```ruby
payload = { provider: "anthropic", model: "claude-sonnet-4-6" }

ActiveSupport::Notifications.instrument("red.llm_call", payload) do
  response = Anthropic::Client.new.messages.create(
    model: "claude-sonnet-4-6",
    messages: [ { role: "user", content: "hi" } ]
  )
  payload[:input_tokens]  = response.usage.input_tokens
  payload[:output_tokens] = response.usage.output_tokens
end

# Tool execution — captured as its own llm_tool breadcrumb
ActiveSupport::Notifications.instrument("red.llm_tool_call",
  tool_name: "search_database",
  tool_arguments: { query: "..." }
) do
  # run the tool
end
```

Payload contract matches the `LlmCallEvent` value object — see [`docs/LLM_OBSERVABILITY.md`](docs/LLM_OBSERVABILITY.md) for the full field list.
</details>

<details>
<summary><strong>Issue Tracking — GitHub, GitLab, Codeberg, Linear</strong></summary>

One switch connects errors to your issue tracker. Platform becomes the source of truth — status, assignees, labels, and comments are mirrored live in the dashboard.

- **Create & link:** "Create Issue" button or paste an existing URL
- **Auto-create:** New errors auto-create issues. Critical/high severity always creates
- **Lifecycle sync:** Resolve → close, recur → reopen + comment, all via background jobs
- **Platform mirror:** Issue state, assignees (with avatars), labels (with colors), and comments displayed in the dashboard. Workflow controls (Resolve, Assign, Priority) replaced by platform state
- **Two-way webhooks:** Issue closed/reopened on platform syncs back to dashboard
- **RED branding:** Issues show "Created by RED (Rails Error Dashboard)"

```ruby
config.enable_issue_tracking = true
config.issue_tracker_token = ENV["RED_BOT_TOKEN"]
# That's it — provider and repo auto-detected from git_repository_url
```

Linear works too — it's not a git forge, so set the provider and team key explicitly:

```ruby
config.enable_issue_tracking = true
config.issue_tracker_provider = :linear
config.issue_tracker_repo = "ENG"  # Linear team key (issues land as ENG-123)
config.issue_tracker_token = ENV["RED_BOT_TOKEN"]  # lin_api_... personal API key
```

Closing maps to the team's first `completed` workflow state, reopening to `unstarted`/`backlog`. Two-way sync uses Linear webhooks (`Linear-Signature` HMAC verification).

[Complete documentation →](docs/guides/CONFIGURATION.md)
</details>

<details>
<summary><strong>User Impact Scoring</strong></summary>

Dedicated `/errors/user_impact` page ranking errors by unique users affected — not occurrence count. An error hitting 1000 users once ranks higher than hitting 1 user 1000 times. Shows impact percentage (when `total_users_for_impact` is configured or auto-detected), severity badges, and per-error drill-down links.

No configuration needed — works automatically when errors have `user_id` (auto-detected via `CurrentAttributes` or `current_user`).
</details>

<details>
<summary><strong>Scheduled Digests</strong></summary>

Daily or weekly error summary emails — new errors, resolution rate, top errors by count, critical unresolved, and period-over-period comparison. HTML + text templates. Users schedule the job via SolidQueue, Sidekiq, or cron.

```ruby
config.enable_scheduled_digests = true
config.digest_frequency = :daily  # or :weekly
# config.digest_recipients = ["team@example.com"]  # defaults to notification_email_recipients
```

Schedule: `rails rails_error_dashboard:send_digest PERIOD=daily`
</details>

<details>
<summary><strong>Release Tracking</strong></summary>

Dedicated Releases page at `/errors/releases` shows a timeline of all deploys/versions with health stats. Answers: "Did this deploy introduce new errors?" and "Is this release stable?"

- **Release timeline:** Every version seen, sorted newest-first, with error counts, unique types, and time range
- **"New in this release":** Errors whose fingerprint first appeared in each version — flagged with a red badge
- **Stability indicators:** Green (at or below average), yellow (1-2x), red (>2x average error rate)
- **Release comparison:** Delta and percentage change vs the previous release
- **Current release:** Highlighted card with live health stats
- **Zero config:** Works automatically when `app_version` or `git_sha` is set (via config, `APP_VERSION`, `GIT_SHA`, `HEROKU_SLUG_COMMIT`, or `RENDER_GIT_COMMIT` env vars)

```ruby
config.app_version = "1.2.0"           # or set APP_VERSION env var
config.git_sha = ENV["GIT_SHA"]        # auto-detected on Heroku/Render
config.git_repository_url = "https://github.com/user/repo"  # enables SHA links
```
</details>

<details>
<summary><strong>Source Code Integration + Git Blame</strong></summary>

View actual source code directly in error backtraces, 5 lines before and after the error line by default. Git blame shows who last modified the code, when, and the commit message. Repository links jump to the exact line on GitHub, GitLab, Bitbucket or Codeberg.

```ruby
config.enable_source_code_integration = true
config.enable_git_blame = true
```

[Complete documentation →](docs/SOURCE_CODE_INTEGRATION.md)
</details>

<details>
<summary><strong>Code Path Coverage (Diagnostic Mode)</strong></summary>

Enable coverage via a dashboard button to see which production code paths were executed. Source code viewer overlays green checkmarks on executed lines and gray dots on unexecuted lines. Uses Ruby's `Coverage.setup(oneshot_lines: true)` — near-zero overhead, each line fires once. Zero overhead when off. Diagnostic mode only: coverage is process-global (a multi-threaded Puma blends requests), held in memory and not persisted. No error tracker integrates this; Coverband does it standalone with persistence.

```ruby
config.enable_coverage_tracking = true   # shows Enable/Disable buttons on error detail page
config.enable_source_code_integration = true  # required for source code viewer
```
</details>

<details>
<summary><strong>AI Help + Error Replay — Ask, Copy as cURL / RSpec / LLM Markdown</strong></summary>

Replay failing requests with one click. Copy the request as a cURL command, generate an RSpec test, or **copy all error details as clean Markdown** for pasting into an LLM session. The LLM export includes app backtrace, cause chain, local/instance variables, breadcrumbs, environment, system health, and related errors — with framework frames filtered and sensitive data preserved as `[FILTERED]`.

When an LLM provider is configured, the error detail page also shows an **AI Help** drawer. Users can ask follow-up questions about the current error and receive streamed Markdown answers from OpenAI or Anthropic without leaving the dashboard.

```ruby
config.llm_provider = :openai # or :anthropic
config.llm_api_key = -> { Rails.application.credentials.dig(:openai, :api_key) }
config.llm_model = "gpt-5"
```

> **Privacy:** AI Help sends the error's details (backtrace, context, and your question) to the configured provider (OpenAI or Anthropic). Keep `config.filter_sensitive_data = true` (the default) so sensitive values are redacted as `[FILTERED]` before they leave your app. Redaction of free text such as the error message is best-effort: it catches `key=value`, `key: value`, JSON pairs, `Bearer` tokens and card numbers, not every secret a message can hold. Filtering fails closed: if a filter step fails, the field is stored as `[FILTERED]`.

[Complete documentation →](docs/FEATURES.md#error-details-page)
</details>

<details>
<summary><strong>Notifications — Slack, Discord, Telegram, PagerDuty, Email, Webhooks</strong></summary>

Multi-channel alerting with severity filters, per-error cooldown, milestone threshold alerts, and a per-environment allowlist (`config.notification_environments = %w[production]`) so a staging deploy never pages anyone.

```ruby
config.enable_slack_notifications = true
config.slack_webhook_url = ENV['SLACK_WEBHOOK_URL']
```

Custom webhooks can carry an HMAC-SHA256 signature (`config.webhook_signing_secret`) so the receiver can verify the sender and reject replays.

[Notification setup guide →](docs/guides/NOTIFICATIONS.md)
</details>

<details>
<summary><strong>Environment Awareness — Filter, Badge, Notify per Environment</strong></summary>

Every error records the environment it came from — `production`, `staging`, `uat`, `preprod`, any name your deploys use. The errors index filters by it, rows and the detail page carry a badge, the analytics page breaks errors down by environment, and every notification names it. The same error in staging and production is two rows with independent status, so resolving one never hides the other.

```ruby
config.environment = ENV.fetch("ERROR_DASHBOARD_ENVIRONMENT", Rails.env)  # free-form, defaults to Rails.env
config.notification_environments = %w[production]                         # nil = notify everywhere
```

Errors captured before v0.11.0 show no badge until they recur (the next occurrence claims the row) or you run `rails rails_error_dashboard:backfill_environments`.
</details>

<details>
<summary><strong>Advanced Analytics</strong></summary>

![Analytics](docs/images/analytics.png)

Seven analysis engines built in:

1. **Baseline Anomaly Alerts** — Statistical spike detection (mean + std dev) with intelligent cooldown
2. **Fuzzy Error Matching** — Jaccard similarity + Levenshtein distance to find related errors
3. **Co-occurring Errors** — Detect errors that happen together within configurable time windows
4. **Error Cascade Detection** — Identify potential cascades (A is followed by B is followed by C) with probability and delays — temporal association, not proven causation
5. **Error Correlation Analysis** — Correlate errors with app versions, git commits, and users
6. **Platform Comparison** — iOS vs Android vs API health metrics side-by-side
7. **Occurrence Pattern Detection** — Cyclical patterns (business hours, weekends) and burst detection

[Complete documentation →](docs/FEATURES.md#advanced-analytics-features)
</details>

<details>
<summary><strong>Local Variable + Instance Variable Capture</strong></summary>

See the values of local variables and instance variables at the moment an exception was raised — the most valuable debugging context possible.

- TracePoint(`:raise`) captures locals and ivars before the stack unwinds
- Strings, arrays and hashes are snapshotted at raise time (one level deep, bounded by the limits below), so an `ensure` block that cleans up state does not overwrite what you see. Other objects are kept by reference and show their state at serialization time
- Configurable limits: max variable count, nesting depth, string truncation length
- Sensitive data filtered via Rails `filter_parameters`: values under sensitive names are replaced with `[FILTERED]`, and free-text values get best-effort redaction
- Never stores Binding objects — values extracted immediately, Binding is GC'd
- Independent config flags: enable one or both

![Local Variables](docs/images/local-variables.png)

```ruby
config.enable_local_variables = true
config.enable_instance_variables = true
```

[Complete documentation →](docs/FEATURES.md)
</details>

<details>
<summary><strong>Swallowed Exception Detection</strong></summary>

Detect exceptions that are raised but silently rescued — the hardest bugs to find. Only Datadog's paid APM detects rescued exceptions (Ruby 3.3+, and only inside a traced request); RED does it free, without an APM span, and aggregates the raise-vs-rescue ratio per location — no other tracker does that.

- Uses TracePoint(`:raise`) + TracePoint(`:rescue`) to track exception lifecycle
- Identifies code paths where exceptions are caught but never logged or re-raised
- Dashboard page at `/errors/swallowed_exceptions` shows detection counts, locations, and patterns
- Memory-bounded aggregation with background flush
- Requires Ruby 3.3+

![Swallowed Exceptions](docs/images/swallowed-exceptions.png)

```ruby
config.detect_swallowed_exceptions = true
```

[Complete documentation →](docs/FEATURES.md)
</details>

<details>
<summary><strong>On-Demand Diagnostic Dump</strong></summary>

Snapshot your app's entire system state on demand — environment, GC stats, threads, connection pool, memory, job queue health, and more.

- Trigger via dashboard button or `rake rails_error_dashboard:diagnostic_dump`
- Dashboard page at `/errors/diagnostic_dumps` with full history
- Useful for debugging intermittent production issues without reproducing them

![Diagnostic Dumps](docs/images/diagnostic-dumps.png)

```ruby
config.enable_diagnostic_dump = true
```

[Complete documentation →](docs/FEATURES.md)
</details>

<details>
<summary><strong>Rack Attack Event Tracking</strong></summary>

Track Rack Attack security events (throttles, blocklists, tracks) as breadcrumbs attached to errors, with a dedicated summary page.

- Captures throttle, blocklist, and track events automatically
- Dashboard page at `/errors/rack_attack_summary` with event breakdown and per-rule stats — rack-attack ships no UI of its own
- Classifies AI-agent user agents (GPTBot, ClaudeBot, …) on `track` events
- Requires breadcrumbs to be enabled

```ruby
config.enable_rack_attack_tracking = true
```

[Complete documentation →](docs/FEATURES.md)
</details>

<details>
<summary><strong>Process Crash Capture</strong></summary>

Capture unhandled exceptions that crash the Ruby process via an `at_exit` hook — the last line of defense.

- Disk-based fallback: writes crash data to disk because the database may be unavailable during shutdown
- Imported automatically on next boot; a crash that repeats on every restart is one row with a count
- Boot crashes too: the hook is registered before Rails eager-loads, so a `Zeitwerk::NameError` or a `SyntaxError` that kills the process before it serves a request lands on the **Boot Errors** page under Diagnostics, with the file and constant it names
- Captures exception details, backtrace, uptime, GC stats, thread count, and cause chain
- Honeybadger, Bugsnag and AppSignal have `at_exit` reporters too; RED's writes to disk and imports at next boot because the database may already be gone during shutdown

```ruby
config.enable_crash_capture = true
```

[Complete documentation →](docs/FEATURES.md)
</details>

<details>
<summary><strong>Plugin System</strong></summary>

Event-driven extensibility with hooks such as `on_error_logged`, `on_error_reopened` and `on_error_resolved` (eleven in all). Built-in examples for Jira integration, metrics tracking, and audit logging.

```ruby
class MyPlugin < RailsErrorDashboard::Plugin
  def name = "My Plugin"

  def on_error_logged(error_log)
    # Your custom logic
  end
end

RailsErrorDashboard.register_plugin(MyPlugin.new)
```

[Plugin System guide →](docs/PLUGIN_SYSTEM.md)
</details>

<details>
<summary><strong>OpenTelemetry Export — Emit Gem Operations as Spans</strong></summary>

Send the gem's error-capture pipeline as OpenTelemetry spans to your existing Datadog, Honeycomb, or Jaeger collector. Each stage of the capture path — DB write, breadcrumb harvest, system health snapshot, and notification dispatch — becomes a named child span so you can audit gem overhead from your own observability dashboards.

- Off by default — zero impact unless you opt in
- No-op when the OTel API gem isn't loaded
- Per-span-kind opt-in: enable only the stages you care about
- Every span individually rescue-wrapped — never raises into host code
- Boot-time warning if `enable_otel_export = true` but `opentelemetry-api` isn't in the Gemfile

```ruby
# Gemfile — only the API gem is required; the SDK is optional
gem "opentelemetry-api"

# config/initializers/rails_error_dashboard.rb
config.enable_otel_export  = true
config.otel_service_name   = "my-app"   # falls back to application_name, then APPLICATION_NAME, then the Rails app's module name, then "Rails Application"
config.otel_spans          = [:capture, :breadcrumbs, :health, :notifications]  # all (default)
# config.otel_spans        = [:capture]                                          # parent span only
```

Span names follow the `rails_error_dashboard.<operation>` convention, e.g. `rails_error_dashboard.capture_error`. Both attributes are attached to every span: `rails_error_dashboard.version` and `rails_error_dashboard.service_name` — use them to filter the gem's traffic in your dashboards.

</details>

---

## Quick Start

### 1. Add to Gemfile

```ruby
gem 'rails_error_dashboard'
```

RED requires Rails 7.2 or newer, Ruby 3.3 or newer, `pagy ~> 43` and `groupdate ~> 6`. An app that pins an older Pagy or groupdate must upgrade it first, or `bundle install` fails.

- **Rails before 8.1.4 or 7.2.4** (every 8.0 release): also add `gem "json", "< 3"`. json 3 breaks those Rails versions, and the dashboard returns 500. See [the json pin](docs/UPGRADING.md#rails-before-814-or-724-pin-json-below-3).
- **MySQL and MariaDB**: load the time-zone tables (`mysql_tzinfo_to_sql /usr/share/zoneinfo | mysql -u root mysql`; on MariaDB, `mariadb-tzinfo-to-sql /usr/share/zoneinfo | mariadb -u root mysql`), or the charts fail.

### 2. Install with Interactive Setup

```bash
bundle install
rails generate rails_error_dashboard:install
rails db:migrate
```

The installer asks about notifications and advanced analytics, then where to store errors: in your app's database (the default), a separate one, or one shared by several apps. Without a terminal (CI, Docker) it asks nothing: async logging is on, and every other optional feature is off.

**Chose a separate or shared database?** Add the `config/database.yml` entry the installer prints, then run `bin/rails db:create` before `db:migrate`. See [Database Options](docs/guides/DATABASE_OPTIONS.md).

### 3. Visit your dashboard

```
http://localhost:3000/red
```

Default credentials: `gandalf` / `youshallnotpass`, for development and test only.

**Before you deploy anywhere else**, set `ERROR_DASHBOARD_USER` and `ERROR_DASHBOARD_PASSWORD` in that environment. Outside development and test, the app refuses to boot on the defaults. See [Dashboard Credentials](docs/guides/CONFIGURATION.md#dashboard-credentials). For the rest of what production needs (a worker, scheduled jobs, migrations on deploy), see [Running in Production](docs/PRODUCTION.md).

### 4. Test it out

Open `/red/settings` and click **Send Test Error**, or raise an exception in any controller action. Errors raised at the Rails console prompt are not captured. To report one from the console, use:

```ruby
Rails.error.report(RuntimeError.new("Test error from Rails Error Dashboard"), handled: false)
```

With async logging on (the installer's default), leave the console open for a second or two so the background job can write it.

[Full installation guide →](docs/QUICKSTART.md)

### Upgrading

```bash
bundle update rails_error_dashboard
bin/rails generate rails_error_dashboard:install --no-interactive
bin/rails db:migrate
```

The installer keeps your initializer and copies only the new migrations. Some releases need a step of their own, and two of them can stop an app booting: [read the upgrade guide](docs/UPGRADING.md) before you deploy.

---

## Configuration

```ruby
RailsErrorDashboard.configure do |config|
  # Dashboard login: set ERROR_DASHBOARD_USER and ERROR_DASHBOARD_PASSWORD outside
  # development and test (the gem reads them itself). Or use your existing auth:
  # config.authenticate_with = -> { warden.authenticated? }

  # Optional features — enable as needed
  config.enable_slack_notifications = true
  config.slack_webhook_url = ENV['SLACK_WEBHOOK_URL']
  config.async_logging = true  # jobs run on your app's Active Job adapter; production needs a worker
end
```

[Complete configuration guide →](docs/guides/CONFIGURATION.md)

**Multi-App Support** — Track errors from multiple Rails apps in a single shared database. Auto-detects app name, supports per-app filtering. [Multi-App guide →](docs/MULTI_APP_PERFORMANCE.md)

**OpenTelemetry Export** — Emit error-capture operations as OTel spans to Datadog, Honeycomb, or Jaeger. Add `gem "opentelemetry-api"` and set `config.enable_otel_export = true`. See **OpenTelemetry Export** under [Features](#features) above for the full options.

---

## Languages

RED ships in English, with French reviewed by a native speaker and machine-translated previews for nine further languages, covering the dashboard, its emails and its notification payloads. Native-speaking Rails developers are invited to review and improve them; once a locale has been reviewed it is marked individually as community-reviewed, as French now is. Eleven locales ship:

| Locale | Language | Status |
|---|---|---|
| `en` | English | Source language |
| `de` | Deutsch | Machine-translated, unreviewed |
| `es` | Español | Machine-translated, unreviewed |
| `fr` | Français | Community-reviewed by a native speaker |
| `pt-BR` | Português (Brasil) | Machine-translated, unreviewed |
| `ja` | 日本語 | Machine-translated, unreviewed |
| `ru` | Русский | Machine-translated, unreviewed |
| `uk` | Українська | Machine-translated, unreviewed |
| `pl` | Polski | Machine-translated, unreviewed |
| `it` | Italiano | Machine-translated, unreviewed |
| `zh-CN` | 简体中文 | Machine-translated, unreviewed |

```ruby
config.dashboard_locale = "de"  # en, de, es, fr, pt-BR, ja, ru, uk, pl, it, zh-CN — default "en"
```

Users can also switch language per-session from the picker in the dashboard navbar, which overrides the configured default for them alone.

**French has been reviewed by a native speaker; everything but English and French is machine-translated and has not been.** That is stated plainly rather than described as "beta", which would imply a review process that has not happened — RED's maintainer reads only English. Key structure, interpolation variables and plural categories *are* verified mechanically in every locale; outside French, wording, register and idiom are not verified by anyone. A wrong or missing translation falls back to **English**, never to a broken page.

**Corrections are very welcome, and a one-key PR is a perfectly good PR.** If you read one of these languages, [every unreviewed locale has an open issue](https://github.com/AnjanJ/rails_error_dashboard/issues?q=is%3Aissue+is%3Aopen+label%3Atranslation%3Aneeds-review) tracking its review — comment there, or [report a bad translation](https://github.com/AnjanJ/rails_error_dashboard/issues/new?template=translation_report.yml) without touching any code. You do not need to know Ruby, and you are not expected to review a whole file.

RED translates through its own private I18n backend, so it never reads, writes or mutates your application's `I18n` configuration — your locale and its `available_locales` are untouched. The one exception is opt-in: `enable_missing_translation_tracking` wraps `I18n.exception_handler` to count *your* app's missing keys, and delegates every call to the handler you had.

[Translations guide →](docs/guides/TRANSLATIONS.md) — how the system works, how to correct a string, and how to add a locale.

---

## FAQ

**Does Rails Error Dashboard support a separate database for errors?**
Yes. You can store errors in your app's existing database **or** in a dedicated one. Choose it at the installer's database prompt (or pass `--separate-database`), then add the `error_dashboard` entry it prints to `config/database.yml` for every environment. The engine routes all of its tables through `connects_to`, keeping error data isolated from your app data. Both modes are first-class and covered by the [Database Options guide](docs/guides/DATABASE_OPTIONS.md).

**Which databases does it work with?**
SQLite, PostgreSQL, and MySQL/Trilogy — in either shared or separate-database mode.

**Is this a self-hosted alternative to Sentry?**
Yes. It runs entirely inside your own Rails process — no external services, no SDK calling out, no per-event pricing. Error data never leaves your infrastructure.

**Does it capture local variables like Sentry?**
Yes — local **and** instance variables at the moment the exception is raised, via `TracePoint(:raise)`, with sensitive-data filtering and configurable limits. It is opt-in. (Sentry's SDK can also capture locals as an opt-in option; RED adds instance variables and applies your Rails `filter_parameters` automatically.)

**Will a flood of errors take down my app?**
No. Storm protection (a circuit breaker with adaptive sampling, **ON by default**) makes the gem degrade itself first during error floods — occurrence counts stay exact while it sheds the expensive work, and a Storm History page shows exactly what was shed. There is no I/O on the hot path — the check is a digest and an atomic increment.

**Does it work with my background jobs?**
Yes — errors raised in jobs are captured, and it can log errors asynchronously through your app's Active Job adapter (Sidekiq, Solid Queue, GoodJob or the in-process `:async`). In production, run a worker for the `default` and `error_notifications` queues. Sidekiq, Solid Queue and GoodJob are all auto-detected for the job-queue stats stored on each error.

**Does it work with my authentication?**
Yes — HTTP Basic Auth out of the box, or a custom `authenticate_with` lambda that integrates with Devise, Warden, or session-based auth.

**Can it track more than one app?**
Yes — apps that point at the same error database share one dashboard, with per-app filtering.

**What Rails and Ruby versions are supported?**
Rails 7.2–8.1 and Ruby 3.3–4.0.

---

## Documentation

### Getting Started
- **[Quickstart Guide](docs/QUICKSTART.md)** — 5-minute setup
- **[Configuration](docs/guides/CONFIGURATION.md)** — All configuration options
- **[Upgrading](docs/UPGRADING.md)** — The upgrade, and the releases that need a step
- **[Running in Production](docs/PRODUCTION.md)** — A worker, scheduled jobs and the other things RED needs before the first deploy
- **[Uninstalling](docs/UNINSTALL.md)** — Clean removal

### Features
- **[Complete Feature List](docs/FEATURES.md)** — Every feature explained
- **[Notifications](docs/guides/NOTIFICATIONS.md)** — Multi-channel alerting
- **[Source Code Integration](docs/SOURCE_CODE_INTEGRATION.md)** — Inline source + git blame
- **[Batch Operations](docs/guides/BATCH_OPERATIONS.md)** — Bulk resolve/delete
- **[Real-Time Updates](docs/guides/REAL_TIME_UPDATES.md)** — Opt-in live error list (`enable_live_updates`)
- **[Error Trends](docs/guides/ERROR_TREND_VISUALIZATIONS.md)** — Charts and analytics
- **[Translations](docs/guides/TRANSLATIONS.md)** — Eleven shipped locales, correcting a string, adding a language

### Advanced
- **[Multi-App Support](docs/MULTI_APP_PERFORMANCE.md)** — Track multiple applications
- **[Plugin System](docs/PLUGIN_SYSTEM.md)** — Build custom integrations
- **[API Reference](docs/API_REFERENCE.md)** — The dashboard's HTTP routes and the Ruby API
- **[Customization](docs/CUSTOMIZATION.md)** — Customize everything
- **[Database Options](docs/guides/DATABASE_OPTIONS.md)** — Separate database setup
- **[Database Optimization](docs/guides/DATABASE_OPTIMIZATION.md)** — Performance tuning
- **[Mobile App Integration](docs/guides/MOBILE_APP_INTEGRATION.md)** — log mobile-originated errors through your own API endpoint, tagged by platform
- **[FAQ](docs/FAQ.md)** — Common questions answered

**Before you pin a version:**
- **[Public API](docs/PUBLIC_API.md)** — what 1.x keeps stable
- **[Versioning and Support](docs/VERSIONING.md)** — deprecations, security fixes and the 0.x support dates

[View all documentation →](docs/README.md)

---

## Architecture

Built with **CQRS (Command/Query Responsibility Segregation)**:
- **Commands** — LogError, ResolveError, BatchOperations (writes)
- **Queries** — ErrorsList, DashboardStats, Analytics (reads)
- **Services** — PlatformDetector, SimilarityCalculator (business logic)
- **Plugins** — Event-driven extensibility

---

## Testing

An RSpec suite of unit, request and browser-based system specs runs in CI on every supported Rails version (see the Tests badge above); the current count lives in the CI log rather than here, where it would go stale.

```bash
bundle exec rspec                              # Full suite
bundle exec rspec spec/system/                 # System tests (Capybara + Cuprite)
HEADLESS=false bundle exec rspec spec/system/  # Visible browser
```

---

## Contributing

1. Fork the repository
2. Create your feature branch (`git checkout -b feature/amazing-feature`)
3. Write tests, ensure all pass (`bundle exec rspec`)
4. Commit and push
5. Open a Pull Request

```bash
git clone https://github.com/AnjanJ/rails_error_dashboard.git
cd rails_error_dashboard
bin/setup  # Installs deps, hooks, runs tests
```

[Development guide →](DEVELOPMENT.md) · [Testing guide →](docs/development/TESTING.md)

---

## License

Available as open source under the [MIT License](https://opensource.org/licenses/MIT).

## Acknowledgments

Built with [Rails](https://rubyonrails.org/) · Custom design tokens with [Bootstrap 5 JS](https://getbootstrap.com/) for tooltips and modals · Charts by [Chart.js](https://www.chartjs.org/) · Pagination by [Pagy](https://github.com/ddnexus/pagy) · Docs theme by [Jekyll VitePress Theme](https://jekyll-vitepress.dev/) by [@crmne](https://github.com/crmne)

## Contributors

[![Contributors](https://contrib.rocks/image?repo=AnjanJ/rails_error_dashboard)](https://github.com/AnjanJ/rails_error_dashboard/graphs/contributors)

Special thanks to [@bonniesimon](https://github.com/bonniesimon), [@gundestrup](https://github.com/gundestrup), [@midwire](https://github.com/midwire), [@RafaelTurtle](https://github.com/RafaelTurtle), [@j4rs](https://github.com/j4rs), [@gmarziou](https://github.com/gmarziou), and [@antarr](https://github.com/antarr). See [CONTRIBUTORS.md](CONTRIBUTORS.md) for the full list.

---

## Support

If this gem saves you some headaches (or some money on error tracking SaaS), consider sponsoring the project. It keeps RED going and lets me know people are finding it useful.

<a href="https://github.com/sponsors/AnjanJ" target="_blank"><img src="https://img.shields.io/badge/Sponsor_on_GitHub-ea4aaa?style=for-the-badge&logo=githubsponsors&logoColor=white" alt="Sponsor on GitHub"></a>&nbsp;&nbsp;<a href="https://www.buymeacoffee.com/anjanj" target="_blank"><img src="https://img.shields.io/badge/Buy_Me_A_Coffee-FFDD00?style=for-the-badge&logo=buymeacoffee&logoColor=black" alt="Buy Me A Coffee"></a>

---

**Made with ❤️ by [Anjan](https://anjan.dev)**

*One Gem to rule them all, One Gem to find them, One Gem to bring them all, and in the dashboard bind them.*
