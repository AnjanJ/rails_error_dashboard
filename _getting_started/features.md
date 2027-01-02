---
layout: default
title: "Complete Feature List"
order: 3
---

# Complete Feature List

This document provides a comprehensive overview of all features in Rails Error Dashboard.

## Feature Categories

Rails Error Dashboard uses an **opt-in architecture** with two categories of features:

### Tier 1 Features (Always ON)
Core features that are always enabled - no configuration needed:
- ✅ **Error Tracking & Capture** - Automatic error logging from controllers, jobs, middleware
- ✅ **Dashboard & UI** - Modern interface with search, filtering, and opt-in live updates (`enable_live_updates`, with `turbo-rails` + ActionCable in the host)
- ✅ **Analytics & Insights** - Trend charts, severity breakdown, spike detection
- ✅ **Security & Privacy** - HTTP Basic Auth or custom auth (Devise/Warden/lambda), data retention

### Optional Features (Opt-in)
**More than 30 optional features** you can enable during installation or anytime in the initializer (plus separate database via the database mode selector):

**📧 Notifications (6 features)**
- Slack, Email, Discord, Telegram, PagerDuty, Webhooks

**⚡ Performance (3 features)**
- Async Logging, Error Sampling, Separate Database

**📊 Advanced Analytics (7 features)**
- Baseline Alerts, Fuzzy Matching, Co-occurring Errors, Error Cascades, Correlation, Platform Comparison, Occurrence Patterns

**🔍 Developer Tools (7 features)**
- Source Code Integration, Git Blame, Breadcrumbs, System Health Snapshot, Job Health Page, Database Health Page, Copy for LLM (Markdown export), LLM Observability (calls / tokens / cost / tool use)

**🔬 Deep Debugging (6 features)** — v0.4.0
- Local Variable Capture, Instance Variable Capture, Swallowed Exception Detection, On-Demand Diagnostic Dump, Rack Attack Event Tracking, Process Crash Capture

**📡 Real-Time Monitoring (3 features)** — v0.5.0+
- ActionCable Connection Monitoring, ActiveStorage Service Health, Deep Runtime Insights (file descriptors, system load, system memory, TCP connections, GC context)

**🆕 v0.2 Smart Defaults (Always ON)**
- Exception Cause Chains, Enriched Context, Environment Info, Structured Backtrace, Sensitive Data Filtering, Auto-Reopen, CurrentAttributes Integration, BRIN Indexes

**🆕 v0.2 Configurable**
- Custom Fingerprint Lambda, Notification Throttling (severity filter, cooldown, threshold alerts)

All optional features are disabled by default and can be toggled on/off at any time. See [Configuration Guide](/rails_error_dashboard/docs/guides/configuration/) for setup.

---

## Error Tracking & Capture

### Automatic Error Capture
- **Rails Controllers** - Catches all unhandled exceptions via Rails error reporting
- **Background Jobs** - ActiveJob, Sidekiq, Solid Queue, Delayed Job, Resque
- **Sidekiq jobs** - Each failure is stored as the job's own error, whether or not Sidekiq will retry it. For a job that doesn't go through ActiveJob, the error also has the job's class, id, queue and Sidekiq's retry count (empty until the first retry). A job that a Sidekiq shutdown interrupts or kills is not stored, because Sidekiq puts it back on the queue
- **Rack Middleware** - Catches any errors that slip through
- **Manual Logging** - API for logging custom errors from any source

### Platform Detection
- **Automatic platform identification** from User-Agent headers
- Auto-detects **iOS**, **Android** (including Expo) and **API** — a desktop browser request is classed as API
- **Custom platforms** (for example `Web`) via manual specification
- **Browser detection** with device details (Chrome, Safari, Firefox, etc.)

### Error Context
- **Full backtrace** with file paths, line numbers, and method names
- **Numbered backtrace frames** 🆕 — Each frame displays a numbered indicator for easy reference during debugging
- **Structured backtrace** 🆕 — Uses `backtrace_locations` for richer path/line/method data when available
- **Request details**: URL, HTTP method, params, headers
- **Enriched HTTP context** 🆕 — `http_method`, `hostname`, `content_type`, `request_duration_ms` captured automatically
- **Exception cause chain** 🆕 — Full `cause` chain stored as structured JSON (e.g., `SocketError` → `RuntimeError`)
- **Environment info** 🆕 — Ruby version, Rails version, gem versions, server, database adapter captured at error time
- **CurrentAttributes integration** 🆕 — Auto-captures `Current.user`, `Current.account`, and any other `ActiveSupport::CurrentAttributes`
- **User tracking**: Associate errors with specific users
- **Custom context**: Add any metadata you need (component, screen, action, etc.)
- **App version tracking**: Git SHA and version number
- **Stack traces** for both Ruby and JavaScript errors

---

## Dashboard & UI

### Modern Interface
- **Bootstrap 5** responsive design
- **Dark/Light mode** toggle with theme persistence
- **Mobile-optimized** layout for on-the-go debugging
- **Clean, professional design** you can show to clients
- **Color-coded severity** badges (Critical, High, Medium, Low)
- **Status indicators** (Resolved, Unresolved)

### Real-Time Updates ⚡
**⚙️ Optional Feature** - Off by default. Turn it on with `config.enable_live_updates = true`.

- **Live error list** - New errors appear at the top of an open error list without a reload
- **In-place row updates** - Rows on the page update when their error recurs or is resolved
- **Live badge** - Shows when the page has subscribed
- **Turbo Streams** over Action Cable
- **Requires** `turbo-rails` and Action Cable in the host app, with a cross-process adapter (Solid Cable, Redis) in production. There is no polling fallback
- See the [Real-Time Updates guide](/rails_error_dashboard/docs/guides/real-time-updates/)

### Search & Filtering
- **Text search** across error messages and types
- **Filter by platform** (iOS, Android, API, plus any platform reported manually)
- **Filter by environment** (production, staging, uat — whatever your deploys are called; v0.11.0)
- **Filter by severity** (Critical, High, Medium, Low)
- **Filter by status** (Resolved, Unresolved, All)
- **Date range filtering** (Today, This Week, This Month, Custom)
- **Combined filters** for precise queries

### Pagination
- **Pagy-powered** (40x faster than Kaminari)
- **Configurable page size** (25, 50, 100 errors)
- **Jump to page** functionality
- **Capped search totals**: a search with more than 1,000 matches shows "1,000+" and pages with next and previous
- **Responsive** on mobile and desktop

### Keyboard Shortcuts
- **r** - Refresh page
- **/** - Focus search
- **a** - Go to analytics
- **s** - Toggle sidebar
- **?** - Show keyboard shortcuts help

---

## Analytics & Insights

### Error Trends
- **7-day trend chart** showing daily error patterns
- **Line chart visualization** with interactive tooltips
- **Trend indicators** (up, down, stable)
- **Pattern recognition** to correlate with deployments

### Severity Breakdown
- **Donut chart** showing distribution by severity
- **Percentage breakdown** (Critical, High, Medium, Low)
- **Visual severity comparison** at a glance

### Spike Detection 🚨
- **Automatic alerts** when errors exceed 2x the 7-day average
- **Smart severity levels**:
  - **Elevated** (2-5x baseline)
  - **High** (5-10x baseline)
  - **Critical** (>10x baseline)
- **Contextual metrics** showing today vs. average with multiplier

### Platform Comparison
- **Side-by-side metrics** for iOS vs Android vs API (plus any platform you report manually)
- **Platform-specific error rates**
- **Cross-platform correlation** analysis
- **Platform health scores** (0-100), comparing each platform's share of the errors with an even split and its resolution time with the fastest platform's

### User Impact Analysis
- **Percentage of users affected** by each error type
- **User correlation** - Find users hit by multiple errors
- **Impact score** based on affected user count

### Smart Priority Scoring
- **0-100 priority score** for each error
- Based on: severity, frequency, recency, user impact
- **Auto-sorting** by priority to focus on critical issues first

### Resolution Tracking
- **Resolution rate** percentage
- **Average time to resolve**
- **Resolver tracking** (who fixed what)
- **Resolution comments** with links to PRs/commits

### Time-Series Analysis
- **Hourly patterns** - Identify when errors occur most
- **Daily patterns** - Spot trends over days
- **Weekly patterns** - See cyclical issues
- **Custom date ranges** (7, 14, 30, 90 days)

---

## Notifications & Alerting

**⚙️ Optional Features** - All notification channels are disabled by default. Enable them during installation or in the initializer:
```ruby
config.enable_slack_notifications = true
config.enable_email_notifications = true
config.enable_discord_notifications = true
config.enable_telegram_notifications = true
config.enable_pagerduty_notifications = true
config.enable_webhook_notifications = true
```

### Slack Integration
- **Rich message formatting** with markdown
- **Color-coded attachments** by severity (red, orange, yellow, blue)
- **Error details** including message, type, platform
- **Direct links** to full error in dashboard
- **Backtrace preview** (first 5 lines)
- **User context** (if available)
- **Instant delivery** via background jobs

### Email Notifications
- **HTML email templates** (professional design)
- **Plain text fallback**
- **Multiple recipients** support
- **Configurable sender address**
- **Full error context** in email body
- **Click to view** in dashboard link

### Discord Integration
- **Rich embeds** with color-coded severity
- **Formatted messages** with markdown
- **Error metadata** in embed fields
- **Backtrace snippets**
- **Webhook-based** (no bot required)

### Telegram Integration
- **Bot API** (`sendMessage`), no gem dependency
- **HTML-formatted messages** with every value escaped
- **Error metadata** (application, environment, platform, occurrences, controller, action, first seen, location)
- **Dashboard link** on every message
- **Storm, burst-summary and baseline alerts** delivered too
- **Token never logged**: redacted from every failure line

### PagerDuty Integration
- **Critical errors only** (to avoid alert fatigue)
- **Incident creation** with full context
- **On-call escalation** for high-severity issues
- **Integration via Events API**

### Custom Webhooks
- **POST to any URL** with error payload
- **Multiple webhook URLs** supported
- **JSON payload** with full error data
- **Retry logic** for failed webhooks
- **Integrate with**: Zapier, IFTTT, custom services

### Notification Throttling 🆕
- **Severity filter** — `config.notification_minimum_severity` skips notifications for low-priority errors
- **Per-error cooldown** — `config.notification_cooldown_minutes` (default: 5) prevents duplicate notifications for the same error. Held in the database, so it applies across all workers and survives restarts
- **Threshold alerts** — `config.notification_threshold_alerts` (default: `[10, 50, 100, 500, 1000]`) sends milestone notifications when errors hit occurrence thresholds
- **New-error burst cap** — `config.notification_burst_limit` (default: 10) per `config.notification_burst_window_seconds` (default: 60), per process. A deploy that throws 200 distinct new errors sends 10 notifications and one summary, not 200; every error is still recorded
- **Environment allowlist** — `config.notification_environments` (default: `nil` = all) keeps staging out of your pager; applies to every channel plus storm and baseline alerts (v0.11.0)

```ruby
config.notification_minimum_severity = :medium  # Skip :low severity
config.notification_cooldown_minutes = 10       # 10-minute cooldown per error
config.notification_threshold_alerts = [10, 50, 100, 500, 1000]  # Milestone alerts
config.notification_burst_limit = 10            # New-error notifications per window, per process (0 = no cap)
config.notification_burst_window_seconds = 60   # ...then one summary replaces the rest
config.notification_environments = %w[production]  # Staging never pages
```

### Notification Callbacks
- **Ruby code hooks** for custom logic
- **Event types**: error_logged, critical_error, error_resolved
- **Access to full error object**
- **Execute custom actions** (create tickets, send metrics, etc.)

---

## Performance & Scalability

**⚙️ Optional Features** - Performance optimizations are disabled by default. Enable as needed:
```ruby
config.async_logging = true           # Async error logging
config.sampling_rate = 0.1            # Error sampling (10%)
config.use_separate_database = true   # Separate database
```

### Async Error Logging
- **Off unless set**: the installer turns `config.async_logging` on; without it, RED captures synchronously
- **Non-blocking** error capture
- **Background job processing** via ActiveJob
- **Supports**:
  - Sidekiq
  - Solid Queue
  - Rails' in-process `:async` adapter
  - Delayed Job
  - Resque
  - Any ActiveJob adapter
- **Dedicated queue** (`:error_notifications`)
- **Configurable** on/off per environment

### Backtrace Limiting
- **70-90% storage reduction** with minimal information loss
- **Configurable line limit** (default: 100 lines)
- **First N lines** (most relevant for debugging)
- **Reduces database size** significantly for high-volume apps

### Error Sampling
- **Probabilistic sampling** for non-critical errors
- **0.0 to 1.0 sampling rate** (0 = none, 1.0 = all)
- **Critical errors ALWAYS logged** (SecurityError, NoMemoryError, etc.)
- **Reduce volume** in high-traffic apps while keeping important errors

### Ignored Exceptions
- **Skip logging** known/expected errors
- **Exact class name matching** (`"ActionController::RoutingError"`)
- **Regex pattern matching** (`/^ActiveRecord::RecordNotFound/`)
- **Reduce noise** from expected exceptions (404s, CSRF, etc.)

### Database Optimization
- **Composite indexes** for 100-2500x query speedups
- **BRIN indexes** 🆕 — PostgreSQL BRIN index on `occurred_at` (72KB vs 676MB B-tree)
- **Functional indexes** 🆕 — `DATE(occurred_at)` index for 70x faster time-group queries
- **Partial indexes** for unresolved errors (PostgreSQL)
- **GIN indexes** for full-text search (PostgreSQL)
- **Query optimization** using CQRS pattern
- **Optimized for**: PostgreSQL, MySQL, SQLite

### Separate Database Support
- **Optional separate database** for error logs
- **Isolate error tables** from main app database
- **Independent scaling** and backup strategies
- **Prevent error logging** from impacting main app
- **Easy configuration** via environment variable

---

## Error Management

### Resolution Workflow
- **Mark as resolved** with one click
- **Add resolution comments** with markdown support
- **Link to PRs/commits** for context
- **Track who resolved** each error
- **Resolution timestamp** for metrics

### Batch Operations
- **Bulk resolve** multiple errors at once
- **Bulk delete** errors, after one confirmation
- **Checkbox selection** UI
- **Action toolbar** for batch operations
- **Plugin events** triggered for batch actions

### Error Grouping
- **Automatic grouping** by error type and message
- **Custom fingerprint lambda** 🆕 — Override grouping logic for specific error types
- **Smart de-duplication** to reduce noise
- **Occurrence counting** for grouped errors
- **Auto-reopen** 🆕 — Resolved errors automatically reopen when they recur (with "Reopened" badge)
- **First/last seen** timestamps

### Error Details Page
- **Full backtrace** with syntax highlighting and numbered frames
- **Request metadata** (URL, params, headers)
- **User information** (if tracked)
- **Platform and version details**
- **Custom context** (component, action, etc.)
- **Resolution history**
- **Related errors** (coming in Phase 4)

---

## Source Code Integration (NEW!)

**⚙️ Optional Feature** - Source code integration is disabled by default. Enable it to see source code directly in the dashboard:

```ruby
config.enable_source_code_integration = true
config.enable_git_blame = true  # Optional: Show git blame info
```

### Features

#### Inline Source Code Viewer
- **View source code** directly in the error details page
- **Context-aware display** showing lines around the error
- **Syntax highlighting** with proper indentation
- **Line numbers** matching your editor
- **Highlighted error line** for quick identification
- **No external tools required** - works entirely within the dashboard

#### Git Blame Integration
- **Author information** for each line of code
- **Commit message** showing what changed
- **Timestamp** showing when the code was last modified
- **Time ago** format for easy understanding
- **Works with any Git repository**
- **Automatic detection** of git configuration

#### Repository Links
- **GitHub integration** - Direct links to source files on GitHub
- **GitLab support** - Links to GitLab repositories
- **Bitbucket support** - Links to Bitbucket repositories
- **Automatic detection** from git remote configuration
- **Branch awareness** - Links to the correct branch
- **Line number preservation** - Opens file at exact error line

### Configuration

```ruby
# Basic setup
config.enable_source_code_integration = true

# Optional: Enable git blame
config.enable_git_blame = true

# Repository links (required for "View Source" links; nothing is auto-detected)
config.git_repository_url = ENV["GIT_REPOSITORY_URL"]  # e.g. "https://github.com/user/repo"
config.git_branch_strategy = :commit_sha  # :commit_sha (default), :current_branch, or :main
```

### How It Works

1. **Source Code Reader**: Reads the actual source file from your filesystem
2. **Git Blame Parser**: Parses `git blame` output to show commit information
3. **Link Generator**: Generates repository links based on your git remote configuration
4. **Caching**: Source code and blame data are cached per request for performance
5. **Security**: Only reads files within your application root directory

### Requirements

- **Git repository**: Your application must be a git repository
- **File access**: Dashboard must have read access to application source files
- **Git installed**: For git blame functionality

### Benefits

- **Faster debugging**: See code without switching to your editor
- **Context awareness**: Understand the code surrounding the error
- **Git history**: See who last modified the code and why
- **Team collaboration**: Share error links with full source context
- **No external tools**: Everything works within your dashboard

### Privacy & Security

- **Self-hosted**: Source code never leaves your infrastructure
- **Read-only access**: Dashboard only reads files, never modifies
- **Path validation**: Only files within app root can be accessed
- **No external API calls**: All processing happens locally

---

## Breadcrumbs — Request Activity Trail (NEW!)

**⚙️ Optional Feature** - Breadcrumbs are disabled by default. Enable them to see a timeline of events leading up to each error:

```ruby
config.enable_breadcrumbs = true
config.breadcrumb_buffer_size = 40  # Max events per request (default: 40)
```

### What Are Breadcrumbs?

When an error occurs, you need to know **what happened before the crash**. Breadcrumbs capture a timeline of events during the request — SQL queries, controller actions, cache operations, background jobs, and mailer deliveries — stored alongside the error for instant debugging context.

Rails Error Dashboard captures breadcrumbs from `ActiveSupport::Notifications` with no configuration beyond the enable flag (`config.enable_breadcrumbs = true`). Honeybadger and Bugsnag enable breadcrumbs by default and Sentry needs one config line, so the mechanism is standard; what is specific to RED is the extra categories — deprecations, LLM calls and tool calls, Rack::Attack and ActiveStorage events — and that the trail is stored in your own database.

### Captured Event Categories

| Category | Events | Example |
|----------|--------|---------|
| `sql` | `sql.active_record` | `SELECT * FROM users WHERE id = 42` (2.1ms) |
| `controller` | `process_action.action_controller` | `UsersController#show` |
| `cache` | `cache_read.active_support`, `cache_write.active_support` | `cache read: users/42` |
| `job` | `perform.active_job` | `SendWelcomeEmailJob` |
| `mailer` | `deliver.action_mailer` | `UserMailer to: [user@example.com]` |
| `deprecation` | `deprecation.rails` | `Method #foo is deprecated` (with caller location) |
| `llm` | `red.llm_call` + OTel GenAI spans + Faraday middleware | `openai · gpt-4o-mini · in:1200/out:350 · $0.0003` |
| `llm_tool` | `red.llm_tool_call` + OTel `execute_tool` spans + Faraday tool-use detection | `tool: search_database` |
| `custom` | Manual API | `checkout started` |

### Timeline Display

Each error's detail page shows a Breadcrumbs card with:
- **Numbered event list** in chronological order
- **Color-coded category badges** (SQL = blue, Controller = green, Cache = teal, Deprecation = red, etc.)
- **Duration highlighting** — slow operations (>100ms) shown in red
- **Metadata display** for custom breadcrumbs

### Deprecation Warnings

When breadcrumbs are enabled, Rails deprecation warnings (`deprecation.rails`) are captured as breadcrumbs.

> **Requires** the host app's deprecation behavior to include `:notify` — for example `config.active_support.deprecation = [:log, :notify]`. Rails only emits `deprecation.rails` for that behavior, and the production default does not, so without it this page stays empty. Only deprecations that fired inside a request that later raised are recorded; for app-wide collection in healthy requests, see the `deprecation_collector` gem. A dedicated red-bordered summary card appears on the error detail page when deprecations are detected, showing:
- The deprecation warning message
- The source caller location (first frame of the callstack)

This helps you identify deprecated code paths that may be contributing to errors — especially useful when upgrading Rails versions.

#### Deprecation Warnings Aggregate Page

Beyond per-error display, the **Deprecations** page (`/errors/deprecations`) provides a view of every deprecation warning seen across errors (it does not see deprecations in requests that did not error):

- **Summary cards** — Unique warnings count, total occurrences, affected errors
- **Sortable table** — Warning message, source caller, occurrence count, linked error IDs, last seen
- **Time range filtering** — 7, 30, or 90 day windows
- **Pagination** — For large result sets

![Deprecation Warnings](/rails_error_dashboard/docs/images/deprecations.png)

This page helps prioritize which deprecations to fix first based on frequency and scope across your entire error history.

### N+1 Query Detection

The N+1 detector analyzes SQL breadcrumbs **at display time** (not on every request) to identify repeated query patterns that suggest missing eager loading:

- Enabled by default when breadcrumbs are on (`enable_n_plus_one_detection = true`)
- Flags patterns where the same normalized query appears 3+ times (configurable via `n_plus_one_threshold`)
- Shows a yellow warning card on the error detail page with repeat count, sample query, and total time
- Normalizes literals (`WHERE id = 42` → `WHERE id = ?`) and IN clauses for fingerprinting
- Pure display-time analysis — zero overhead on requests, O(n) over max 40 breadcrumbs

```ruby
config.enable_n_plus_one_detection = true  # Default: true
config.n_plus_one_threshold = 3            # Min repetitions to flag (default: 3, min: 2)
```

#### N+1 Query Patterns Aggregate Page

The **N+1 Queries** page (`/errors/n_plus_one_summary`) provides an app-wide view of N+1 patterns across all errors:

- **Summary cards** — Unique patterns count, total occurrences (sum of all repeats), affected errors
- **Pattern table** — Sample query (truncated), occurrence count, linked error IDs (first 5 + "N more"), cumulative query time (red if >100ms), last seen
- **Time range filtering** — 7, 30, or 90 day windows
- **Contextual tips** — Each per-error N+1 card now shows the extracted table name with an eager loading suggestion

![N+1 Query Patterns](/rails_error_dashboard/docs/images/n-plus-one-queries.png)

This page helps identify the most impactful N+1 patterns across your entire application.

### Cache Health Analysis

Cache breadcrumbs (`cache_read.active_support`, `cache_write.active_support`) are analyzed per-error to show cache performance at the moment of failure:

- **Per-error card** — Reads, writes, hit rate (color-coded), total cache time, slowest operation
- **Hit rate advisories** — Alerts when hit rate is below 80% with actionable suggestions
- **Rails Caching Guide link** — Direct link to Rails documentation

#### Cache Health Aggregate Page

The **Cache Health** page (`/errors/cache_health_summary`) provides an app-wide view of cache performance across all errors:

- **Summary cards** — Errors with cache activity, average hit rate (color-coded: green >=80%, yellow >=50%, red <50%), total cache operations
- **Per-error table** — Error link, reads, writes, hit rate badge, total time, slowest operation, last seen
- **Sorted worst-first** — Errors with lowest hit rates appear first (nil rates sorted last)
- **Time range filtering** — 7, 30, or 90 day windows

![Cache Health](/rails_error_dashboard/docs/images/cache-health.png)

This page helps identify errors associated with poor cache performance across your application.

### LLM Observability — Calls, Tokens, Cost, Tool Use

LLM breadcrumbs (`llm` for chat completions, `llm_tool` for tool execution) capture your application's LLM calls — through a Faraday middleware, OTel GenAI spans or a manual notification; nothing is auto-instrumented — with model, latency, token counts, estimated USD cost, and tool-use requests:

```ruby
config.enable_breadcrumbs        = true   # required
config.enable_llm_observability  = true
# Optional — override per-model rates for your account
# config.llm_pricing_overrides = { "claude-sonnet-4-6" => { input: 3.0, output: 15.0 } }
```

Three capture paths, all additive:

- **`ruby-openai`** — `f.use RailsErrorDashboard::Integrations::LlmMiddleware` inside `OpenAI::Client.new do |f| ... end` (Faraday middleware)
- **`ruby_llm`** — install `opentelemetry-instrumentation-ruby_llm`; our `LlmSpanProcessor` auto-registers with `OpenTelemetry.tracer_provider` and consumes GenAI-semconv spans
- **Anything else** (Anthropic official, Net::HTTP, Ollama, gRPC) — wrap calls in `ActiveSupport::Notifications.instrument("red.llm_call", payload) { ... }` and mutate the payload after the call to record token counts

#### Where LLM Data Appears

- **Sidebar card** — Per-error totals (calls, tokens, cost, errors), input/output split, per-model rollup, danger banner on failed calls
- **Breadcrumb trail** — Each call inline with provider · model · tokens · cost · status; tool calls visually nested under their parent chat (↪ glyph + 2rem indent)
- **Copy-for-LLM Markdown export** — Full `## LLM Calls` section with one-line totals, By Model table, last-10-calls table, and Failures bullet list (zero-cost rows render `—` for Ollama-style local models)

#### What's Captured (and What Isn't)

Captured: provider, model, input/output tokens, duration, cost (auto-estimated from a built-in pricing table covering Claude 4.x / GPT-4o / o1 / Gemini 2.5), status (success/error/timeout), tool names + counts.

**Never captured**: prompt content, completion text, conversation history. Privacy by design — LLM prompts routinely contain user PII, and recording them by default would silently exfiltrate sensitive data into error reports.

#### Host App Safety

Same guarantees as the rest of the gem. [`bin/benchmark`](https://github.com/AnjanJ/rails_error_dashboard/blob/main/bin/benchmark) has no row for LLM breadcrumbs. Its nearest row, the SQL breadcrumb callback, has a median of 1.18 µs on CI's AMD EPYC 9V45 runner and 1.89 µs on its AMD EPYC 7763 runner, against a 10 µs budget. The Faraday middleware always re-raises upstream exceptions — never interferes with your error handling. See [`docs/LLM_OBSERVABILITY.md`](https://github.com/AnjanJ/rails_error_dashboard/blob/main/docs/LLM_OBSERVABILITY.md) for full reference, including the AS::Notifications payload contract, configuration options, troubleshooting, and FAQ.

### AI Help — Ask an LLM About the Current Error

Opt-in drawer on the error detail page. When an LLM provider is configured, you can ask a follow-up question about the current error and the answer streams back as Markdown inside the dashboard. Supports OpenAI (GPT-5 via the Responses API, GPT-4 family via Chat Completions) and Anthropic (Claude Sonnet via the Messages API).

```ruby
config.llm_provider = :openai   # or :anthropic
config.llm_api_key  = -> { Rails.application.credentials.dig(:openai, :api_key) }
config.llm_model    = "gpt-5"
```

API keys can be passed as a String or a callable — using a callable keeps secrets in Rails credentials rather than the initializer. Responses are streamed via Server-Sent Events and rendered as sanitized Markdown live in the drawer; no chat history is persisted. Error context sent to the provider goes through the same `filter_sensitive_data` pipeline as the rest of the dashboard, so values under sensitive names, and the secret shapes the filter recognises in free text, are redacted as `[FILTERED]` before leaving your app. Free-text redaction is best-effort.

> **Privacy:** AI Help sends error details (backtrace, context, your question) to the configured provider. Keep `config.filter_sensitive_data = true` (the default) so sensitive values are redacted before transmission (best-effort for free text such as the message). Review your provider's data-retention policy before enabling in production.

#### How AI Help differs from LLM Observability

These are two distinct features that happen to both involve LLMs:

| | LLM Observability (above) | AI Help (this section) |
|---|---|---|
| **Direction** | Captures the **host app's** outbound LLM calls | The **dashboard** makes its own LLM calls |
| **Trigger** | Automatic on every host LLM call | User clicks "Ask AI" on an error |
| **Storage** | Breadcrumbs (JSONB) | None — streamed only |
| **Default** | OFF (requires `enable_breadcrumbs`) | OFF (until provider configured) |
| **Cost to you** | Zero (passive observation) | Per-token billing on your provider |

Both are opt-in, privacy-first, and orthogonal. Enable either, both, or neither.

### Manual Breadcrumbs API

Add custom breadcrumbs from anywhere in your application code:

```ruby
RailsErrorDashboard.add_breadcrumb("checkout started", { cart_id: 123, items: 5 })
RailsErrorDashboard.add_breadcrumb("payment processing", { provider: "stripe" })
```

### Configuration

```ruby
RailsErrorDashboard.configure do |config|
  config.enable_breadcrumbs = true           # Master switch (default: false)
  config.breadcrumb_buffer_size = 40         # Max events per request (default: 40)
  config.breadcrumb_categories = nil         # nil = all; or [:sql, :controller, :cache, :job, :mailer, :deprecation, :custom]
  config.enable_n_plus_one_detection = true  # Detect N+1 query patterns (default: true)
  config.n_plus_one_threshold = 3            # Min repetitions to flag (default: 3)
end
```

### Safety & Performance

Breadcrumbs are designed with host app safety as the top priority:

- **Default OFF** — Must opt in, never added silently
- **Fixed-size ring buffer** — Oldest events dropped when buffer is full (no unbounded memory growth)
- **Thread-local storage** — No mutex/lock needed; each request has its own buffer
- **Cleanup guaranteed** — Buffer cleared in `ensure` block (Puma thread reuse safe)
- **Every subscriber wrapped in `rescue`** — Never raises, never blocks, never breaks the host app
- **Message truncation** — SQL capped at 200 chars, messages at 500 chars, metadata at 10 keys
- **Internal queries filtered** — Gem's own SQL queries excluded to prevent recursion
- **Sensitive data filtered** — Passwords, tokens, secrets scrubbed via existing `SensitiveDataFilter`
- **Overhead** — each SQL breadcrumb takes a median of 1.18 µs on CI's AMD EPYC 9V45 runner and 1.89 µs on its AMD EPYC 7763 runner, against a 10 µs budget ([`bin/benchmark`](https://github.com/AnjanJ/rails_error_dashboard/blob/main/bin/benchmark)); the events are already fired by Rails

### Async Logging Compatibility

When async logging is enabled, breadcrumbs are harvested from the current thread **before** the background job is dispatched (since the job runs on a different thread). This ensures breadcrumbs are always captured correctly regardless of logging mode.

---

## System Health Snapshot (NEW!)

**⚙️ Optional Feature** - System health is disabled by default. Enable it to capture runtime metrics at every captured occurrence (the snapshot is stored on the grouped error record and overwritten on recurrence, so the detail page shows the latest failure; a storm-shed capture leaves the previous snapshot in place). The newest occurrences also keep their own copy: see [Occurrence Context History](#occurrence-context-history-v0160):

```ruby
config.enable_system_health = true
```

### What Is System Health?

When debugging errors, you need to know **what the app's runtime state was at the moment of failure**. Was memory spiking? Was the connection pool exhausted? Was GC thrashing? System health snapshots answer these questions automatically.

Each error's detail page shows a System Health card with:

- **GC Stats** — Heap live/free slots, major GC count, total allocated objects
- **GC Context** — Last major/minor GC counts, trigger reason, current GC state
- **Process Memory** — RSS in MB, peak RSS, swap usage, OS thread count (Linux procfs, returns nil on macOS)
- **Thread Count** — Number of active threads
- **Connection Pool** — Size, busy, idle, dead, and waiting connections (with color-coded warnings)
- **Puma Stats** — Running/max threads, pool capacity, backlog (when Puma is the server)
- **RubyVM Cache Health** — Constant cache invalidations, class serial, global state from `RubyVM.stat` (when available)
- **YJIT Runtime Stats** — Compiled ISEQs, code region size, inline/outlined bytes from `RubyVM::YJIT.runtime_stats` (when YJIT is enabled)
- **File Descriptors** — Open count vs ulimit with utilization % (color-coded danger indicator)
- **System Load** — 1/5/15 minute load averages, CPU count, load ratio (color-coded)
- **System Memory** — Total, available, used %, swap used (color-coded)
- **TCP Connections** — Established, close_wait, time_wait, listen counts (color-coded)

### Configuration

```ruby
RailsErrorDashboard.configure do |config|
  config.enable_system_health = true  # Master switch (default: false)
end
```

### Safety Guarantees

System health snapshots are designed with host app safety as the top priority:

- **Around a millisecond for in-process metrics** — GC, memory, threads, pool, VM stats take a median of 0.45 ms on an AMD EPYC 9V45, 0.80 ms on an AMD EPYC 7763, 0.85 ms on an AMD EPYC 9V74, 1.24 ms on an Intel Xeon Platinum 8573C and 1.23 ms on an arm64 Neoverse-N2, against a 1.5 ms budget ([`bin/benchmark`](https://github.com/AnjanJ/rails_error_dashboard/blob/main/bin/benchmark), on CI's shared runners). Job-queue depth counts are the documented exception: they query the queue store, so they are cached per process (`system_health_queue_stats_cache_seconds`, default 10) and can be disabled (`system_health_queue_stats = false`)
- **Every metric individually wrapped** in `rescue => nil` — one failure doesn't affect others
- **Top-level rescue** — If everything fails, returns `{ captured_at: ... }` (never raises)
- **No ObjectSpace** — Never calls `ObjectSpace.each_object` or `ObjectSpace.count_objects` (heap scan)
- **No Thread backtraces** — Only `Thread.list.count` (O(1)), never `.map(&:backtrace)` (GVL hold)
- **No subprocess** — Process memory uses Linux procfs only, no `ps`, no fork, no backtick
- **No new gems** — Uses only Ruby stdlib (`Etc`) and ActiveRecord
- **No global state** — No Thread.current, no mutex; the only memoization is the lock-free per-process cache of the queue-depth counts

### Async Logging Compatibility

When async logging is enabled, system health is captured from the current thread **before** the background job is dispatched (since the job runs on a different thread and may have different runtime state). This ensures the snapshot reflects the actual state at error time.

### Job Health Page

The **Job Health** page (`/errors/job_health_summary`) aggregates the job-queue statistics captured on each error. It is not a live queue monitor — for that use Sidekiq Web or Mission Control — and it needs `config.enable_system_health = true`:

- **Auto-detection** — Automatically captures stats from Sidekiq, SolidQueue, or GoodJob at error time
- **Per-error table** — Error link, adapter badge, failed count (color-coded), queued count, other stats (dead/retry/workers for Sidekiq, claimed/blocked/scheduled for SolidQueue), last seen
- **Summary cards** — Errors with job data, total failed jobs (red if >0), adapters detected
- **Sorted worst-first** — Errors with the highest failed job counts appear first
- **Time range filtering** — 7, 30, or 90 day windows
- **Active Job Guide link** — Direct link to Rails documentation

This page helps identify errors that coincide with job queue problems — a failing job queue can lead to other errors.

### Database Health Page

The **Database Health** page (`/errors/database_health_summary`) is a lightweight PgHero-style database health panel built into the dashboard. It has two sections. Section A is **PostgreSQL-only** (MySQL and SQLite show connection-pool statistics and hide the rest); Section B needs `config.enable_system_health = true`.

#### Section A — Live Database Health

Queries PostgreSQL system views at display time (NOT in the capture path):

- **Connection pool** (all adapters) — Pool size, busy, idle, dead, waiting connections with color-coded warnings
- **Table stats** (PostgreSQL only) — From `pg_stat_user_tables`: table name, estimated rows, size (`number_to_human_size`), sequential scans, index scans, dead tuples (warning badge if >1000), last vacuum/autovacuum timestamp
- **Host vs gem tables** — Host app tables shown by default, error dashboard tables in a collapsible section
- **Unused indexes** (PostgreSQL only) — From `pg_stat_user_indexes`: indexes with zero scans and non-zero size, with warning badges
- **Connection activity** (PostgreSQL only) — From `pg_stat_activity`: connections grouped by state (active, idle, etc.), total count, waiting count
- **Non-PostgreSQL info banner** — SQLite/MySQL users see an info message explaining live stats require PostgreSQL, but connection pool and historical data are still available

The `DatabaseHealthInspector` service is designed with the same safety principles as `SystemHealthSnapshot`:
- Every method individually wrapped in `rescue => nil`
- Top-level rescue returns safe fallback hash (never raises)
- Feature-detects PostgreSQL via `connection.adapter_name`
- No user input in any SQL query (all static SQL)

#### Section B — Historical Connection Pool at Error Time

Extracts `connection_pool` data from the `system_health` JSON column per-error:

- **Summary cards** — Errors with pool data, peak utilization (color-coded), total dead connections, total waiting
- **Per-error table** — Error link, error type, utilization % (progress bar, color-coded: >=80% danger, >=60% warning, else success), busy, idle, dead (red badge if >0), waiting (yellow badge if >0), pool size, last seen
- **Sorted by stress score** — `(busy + dead + waiting)` descending, worst first
- **Time range filtering** — 7, 30, or 90 day windows
- **Database Guide link** — Direct link to Rails database configuration documentation
- **Pagy pagination** — Standard paginated table

This page helps identify errors associated with connection pool exhaustion or database performance issues.

---

## Local Variable Capture (v0.4.0)

**⚙️ Optional Feature** - Local variable capture is disabled by default. Enable it to see the values of local variables at the moment an exception was raised (strings, arrays and hashes are snapshotted one level deep at raise time; other objects are kept by reference):

```ruby
config.enable_local_variables = true
```

### How It Works

Uses `TracePoint(:raise)` to capture local variables from the stack frame where the exception originates — before the stack unwinds and the values are lost. This is the most valuable debugging context possible: instead of guessing what went wrong from a stack trace, you see what the variables contained at raise time. The snapshot is one level deep — strings, arrays and hashes are copied as the exception is raised, while nested containers and other objects are retained by reference, so a value mutated afterwards (in an `ensure` block, say) displays its later state.

Variables are displayed on the error detail page in a dedicated "Local Variables" card with:

- **Variable name** — The local variable identifier
- **Type** — The Ruby class of the value (String, Integer, Array, etc.)
- **Value** — The serialized value (truncated to configured limits)

### Configuration

```ruby
RailsErrorDashboard.configure do |config|
  config.enable_local_variables = true              # Master switch (default: false)
  config.local_variable_max_count = 15              # Max variables per exception (default: 15)
  config.local_variable_max_depth = 3               # Max object nesting depth (default: 3)
  config.local_variable_max_string_length = 200     # Truncate strings beyond this (default: 200)
  config.local_variable_max_array_items = 10        # Max array items to serialize (default: 10)
  config.local_variable_max_hash_items = 20         # Max hash entries to serialize (default: 20)
  config.local_variable_filter_patterns = []        # Additional sensitive name patterns (default: [])
end
```

### Safety & Privacy

- **Never stores Binding objects** — Values are extracted immediately from the TracePoint, then the Binding is discarded for GC
- **Sensitive data filtered** — Rails `filter_parameters` patterns are applied automatically (passwords, tokens, PII). Additional patterns can be added via `local_variable_filter_patterns`
- **Configurable limits** — All size limits are enforced during serialization to prevent memory bloat
- **Opt-in only** — Disabled by default, must be explicitly enabled

---

## Instance Variable Capture (v0.4.0)

**⚙️ Optional Feature** - Instance variable capture is disabled by default. Enable it to see the instance variables of the object that raised the exception:

```ruby
config.enable_instance_variables = true
```

### How It Works

Uses `TracePoint(:raise)` to inspect `tp.self` (the receiver object at the raise point) and capture its instance variables. This shows the internal state of the object that failed — for example, the `@user`, `@order`, or `@connection` that was in a bad state when the exception occurred.

The error detail page shows an "Instance Variables" card alongside the local variables with:

- **Variable name** — The instance variable identifier (e.g., `@user`)
- **Type** — The Ruby class of the value
- **Value** — The serialized value
- **`_self_class`** — Special metadata showing the receiver's class name

### Configuration

```ruby
RailsErrorDashboard.configure do |config|
  config.enable_instance_variables = true             # Master switch (default: false)
  config.instance_variable_max_count = 20             # Max variables per exception (default: 20)
  config.instance_variable_filter_patterns = []       # Additional sensitive name patterns (default: [])
end
```

### Safety

- Same safety guarantees as local variable capture: no Binding storage, sensitive data filtering, configurable limits
- Shares the same TracePoint handler as local variable capture — minimal overhead when both are enabled

---

## Occurrence Context History (v0.16.0)

**⚙️ Follows the context features** - The error record holds its latest capture's context. Each occurrence now also keeps its own copy of the breadcrumbs, system health, local variables and instance variables, so an intermittent failure can be compared across its recent occurrences, not only the last one. Nothing is stored unless at least one of those four features is enabled.

```ruby
config.occurrence_context_limit = 25  # default; 0 stops storing them
```

### How It Works

- At capture, RED stores for that occurrence the same four values it writes to the error record, filtered the same way. A capture with none of them stores nothing, and neither does a storm-protection reduced capture.
- Only the newest `occurrence_context_limit` occurrences of each error keep theirs: each new one pushes the oldest out.
- The error page's **History** tab lists them under **Captured occurrences**. Opening one shows its breadcrumbs, system health and variables in the usual cards, under a banner naming the occurrence and its time. The rest of the page, including the request details and Copy for LLM, still shows the latest capture.
- They are deleted with their error: by retention cleanup, `rails_error_dashboard:cleanup_resolved`, batch delete and destroy.

If storing an occurrence's context fails, the error and the occurrence are still recorded, and nothing is raised in your app. The context lives in its own table, `rails_error_dashboard_error_occurrence_contexts`, which the usual upgrade (the installer, then `rails db:migrate`) adds.

## Swallowed Exception Detection (v0.4.0)

**⚙️ Optional Feature** - Swallowed exception detection is disabled by default. **Requires Ruby 3.3+** (TracePoint `:rescue` event). Enable it to detect exceptions that are raised but silently rescued:

```ruby
config.detect_swallowed_exceptions = true
```

### How It Works

Uses two TracePoint events working together:

1. **TracePoint(`:raise`)** — Tracks every exception raise with its location
2. **TracePoint(`:rescue`)** — Tracks every rescue with its location (Ruby 3.3+ only, Feature #19572)

By comparing raise counts vs rescue counts per location, the system identifies code paths where exceptions are caught but never logged, re-raised, or handled meaningfully. These "swallowed" exceptions are the hardest bugs to find — they silently corrupt state without any visible error.

### Dashboard Page

The dedicated page at `/errors/swallowed_exceptions` shows:

- **Summary cards** — Total swallowed patterns, total rescues, total raises
- **Pattern table** — Exception class, raise location, rescue location, raise count, rescue count, ratio (color-coded), last seen
- **Time range filtering** — 7, 30, or 90 day windows

### Configuration

```ruby
RailsErrorDashboard.configure do |config|
  config.detect_swallowed_exceptions = true           # Master switch (default: false)
  config.swallowed_exception_max_cache_size = 1000    # Max entries per thread-local cache (default: 1000)
  config.swallowed_exception_flush_interval = 60      # Seconds between DB flushes (default: 60)
  config.swallowed_exception_threshold = 0.95         # Rescue ratio to flag as swallowed (default: 0.95)
  config.swallowed_exception_ignore_classes = []      # Exception classes to skip (default: [])
end
```

### Safety & Performance

- **Memory-bounded** — Thread-local caches with configurable max size, background flush to database
- **Hourly bucketing** — Aggregated counts per hour, not per-event
- **Auto-disabled on Ruby < 3.3** — Logs a warning and disables gracefully (no crash)
- **Minimal overhead** — TracePoint `:rescue` is lightweight (same cost as `:raise` which Sentry ships)

---

## On-Demand Diagnostic Dump (v0.4.0)

**⚙️ Optional Feature** - Diagnostic dumps are disabled by default. Enable to snapshot your app's entire system state on demand:

```ruby
config.enable_diagnostic_dump = true
```

### How It Works

Captures a comprehensive snapshot of your application's runtime state — useful for debugging intermittent production issues without reproducing them. The dump includes:

- **Environment** — Ruby version, Rails version, server (Puma/etc.)
- **GC Stats** — Full `GC.stat` output
- **Thread Info** — Thread count and statuses
- **Connection Pool** — Pool size, busy, idle, dead, waiting
- **Memory** — Process RSS (Linux)
- **Job Queue Health** — Adapter stats (Sidekiq/SolidQueue/GoodJob)
- **RubyVM Stats** — Cache health, YJIT stats (when available)

### Triggering a Dump

Two ways to capture a dump:

1. **Dashboard button** — Click "Capture Dump" on the `/errors/diagnostic_dumps` page
2. **Rake task** — `rails rails_error_dashboard:diagnostic_dump` (optionally with `NOTE="deploy check"`)

### Dashboard Page

The page at `/errors/diagnostic_dumps` shows:

- **Summary cards** — Total dumps, threads (latest), memory (latest)
- **Dump history** — PID, uptime, environment, system health summary, GC summary, job queue, expandable details
- **Paginated** — Standard Pagy pagination

---

## Rack Attack Event Tracking (v0.4.0)

**⚙️ Optional Feature** - Rack Attack tracking is disabled by default. Requires the `rack-attack` gem to be installed and configured in your app. Enable it to track Rack::Attack security events:

```ruby
config.enable_rack_attack_tracking = true
```

### How It Works

Subscribes to Rack::Attack's ActiveSupport::Notifications events and persists them to their own table, independently of error capture. This matters because a throttled request returns HTTP 429 without raising — so these events would never be recorded if they depended on an error occurring.

Events are aggregated into hourly buckets by rule, match type, discriminator, and path, so a rate-limit flood collapses into a handful of rows rather than one insert per request.

If breadcrumbs are also enabled, the event is additionally recorded on the request's activity trail, so it shows up as security context on the error detail page when an error does occur in the same request.

### Tracked Events

- **Throttle events** — Request rate exceeded configured limits
- **Blocklist events** — Request matched a blocklist rule
- **Track events** — Custom tracking rules fired

### Dashboard Page

The page at `/errors/rack_attack_summary` shows event breakdown with time range filtering (7, 30, or 90 days), including an **AI Agent Requests** total and the top user agent per rule — so `track` rules can be used to measure which AI crawlers read the app.

### Safety

- **Degrades cleanly** — If the `rack-attack` gem is not loaded, the subscriber never registers and a startup warning is logged (no crash). The dashboard page says so explicitly instead of showing a blank report
- **Zero I/O in the request path** — Events are counted in a thread-local buffer and flushed to the database asynchronously, so a rate-limit flood never turns into a write flood
- **Bounded memory** — LRU eviction caps buffered keys per thread, so an attacker rotating IPs cannot grow the buffer without limit. Evicted counts are added to an overflow total rather than discarded, so the dashboard never silently under-reports
- **Survives restarts and idle threads** — buffers are flushed at the end of the request or job that filled them, and again at process exit, so neither a deploy nor a rule that matches only once discards counts a thread was still holding
- **Zero integration cost** — Rack::Attack already emits AS::Notifications events; this just subscribes to them

---

## Missing Translation Tracking

**⚙️ Optional Feature** - Disabled by default. Enable it to see every I18n key your app looked up and did not have, by locale, with the call site that first hit it:

```ruby
config.enable_missing_translation_tracking = true
```

Then run the migration the feature ships with: `rails rails_error_dashboard:install:migrations && rails db:migrate` (adds `rails_error_dashboard_missing_translations`). Until the table exists the tracker counts and discards, and the page shows its empty state; nothing raises.

### Why

A missing translation is not an error. Rails renders `translation missing: en.users.show.greeting` (or the humanized key) and the request succeeds, so the miss never reaches `error_logs` and no error tracker sees it. With 11 locales in a typical app the misses pile up quietly: a key added in English and forgotten in `pt-BR`, a key renamed in a view and not in the locale file, a key built from user input that never resolves. This page is the list of what your users have actually seen untranslated, most-missed first.

### How It Works

RED wraps `I18n.exception_handler` with a transparent decorator and delegates to the handler your app already had; `I18n.t` calls that handler for every miss. The view helper `t()` is different: before Rails 8.1 it looks the key up with a sentinel default (so I18n never misses) and renders the "translation missing" span itself, and only Rails 8.1 added an exception-handler call there. Templates are where most misses live, so RED also prepends a small hook onto `ActionView::Helpers::TranslationHelper#missing_translation` that counts the miss on every Rails version, once (a thread flag stops 8.1 from counting it twice). There is no `ActiveSupport::Notifications` event for a miss, so subscribing, as the deprecation tracker does, is not an option.

Each miss is counted in a thread-local buffer by (locale, key); the first time a key is seen on a thread its host call site is read from the stack (`app/views/users/show.html.erb:12` — compiled templates keep the template path and line). The buffer is written to the `rails_error_dashboard_missing_translations` table at the end of the request or job that filled it (`Rails.application.executor.to_complete`, after the response body is closed, interval-gated to one write per thread per 5 seconds). An `at_exit` hook drains threads that are still alive; Puma joins its workers before it runs, so at most the last 5 seconds of misses on a worker are lost at a restart. One row per (locale, key, application) carries the count, the first and last time it was seen, and the first source.

**Not counted, by design:** a lookup given a `:default` never misses; and with `config.i18n.raise_on_missing_translations = true` (or `raise: true`) I18n raises before any handler runs, so that miss surfaces as an exception, which RED captures as an error anyway. RED's own dashboard strings never reach the handler either: `I18nStore` resolves them in a private backend.

### Dashboard Page

`/errors/missing_translations` lists keys most-missed first with locale, miss count, first call site, first and last seen, over 7, 30 or 90 days. Fixing a key is adding it to the locale file or passing a `:default`; the row ages out of the window once the key stops missing, and retention cleanup (`retention_days`) deletes it.

### Safety

- **Opt-in** — these are the only places RED touches global I18n and ActionView state. Off by default; the handler wrap is installed in `after_initialize` so the handler your initializers configured is the one wrapped, and it is delegated to unchanged (a Symbol handler is dispatched the way I18n itself would). `MissingTranslationHandler.uninstall!` puts the original back
- **Transparent** — the wrapper changes no return value and swallows no exception the original would have raised; counting is rescued on its own, so a failure there still delegates
- **Zero I/O in the request path** — a hash increment per miss, one `caller_locations` scan per new key per thread, and no database access until the request has been answered
- **Bounded memory** — 500 distinct keys per thread; further new keys are counted in an overflow bucket the page reports, so the total is never silently understated
- **Degrades cleanly** — without the migration, or if the error database is unreachable, the flush logs at debug and drops the batch; the host's lookup result is never affected

---

## ActionCable Connection Monitoring (v0.5.0)

**⚙️ Optional Feature** - ActionCable tracking is disabled by default. **Requires breadcrumbs to be enabled.** Enable it to monitor WebSocket channel health:

```ruby
config.enable_breadcrumbs = true
config.enable_actioncable_tracking = true
```

### How It Works

Subscribes to ActionCable's ActiveSupport::Notifications events and records them as breadcrumbs. When an error occurs during or after WebSocket activity, the breadcrumbs show the ActionCable context — channel actions, transmissions, and subscription lifecycle events.

The system health snapshot also captures the live ActionCable connection count and adapter name at error time.

### Tracked Events

- **perform_action** — Channel action executed (e.g., `ChatChannel#speak`)
- **transmit** — Data transmitted to a subscriber
- **transmit_subscription_confirmation** — Subscription confirmed
- **transmit_subscription_rejection** — Subscription rejected (auth/authz failure)

### Dashboard Page

The page at `/errors/actioncable_health_summary` shows channel breakdown with:
- Summary cards: Active Channels, Total Events, Subscription Rejections
- Per-channel table: Actions, Transmissions, Subscriptions, Rejections, Error Count, Last Seen
- Time range filtering (7, 30, or 90 days)
- Sorted by rejection count descending (most problematic channels first)

### Competitive Advantage

AppSignal instruments ActionCable channels out of the box and Sentry captures channel errors and transactions. What RED adds is per-channel subscription rejection counts and the live connection count stored on the error record, next to the HTTP errors — in your own database.

### Safety

- **Auto-disabled** — If breadcrumbs are not enabled, ActionCable tracking is automatically disabled with a warning
- **Zero integration cost** — ActionCable already emits AS::Notifications events; this just subscribes to them
- **Read-only** — System health snapshot reads `ActionCable.server.connections.count` (<0.1ms, no side effects)

---

## Process Crash Capture (v0.4.0)

**⚙️ Optional Feature** - Process crash capture is disabled by default. Enable it to capture unhandled exceptions that crash the Ruby process:

```ruby
config.enable_crash_capture = true
```

### How It Works

Registers an `at_exit` hook that fires when the Ruby process exits. If the exit is caused by an unhandled exception (`$!` is set), the crash data is written to a JSON file on disk — because the database may be unavailable during process shutdown.

On the next boot, the gem imports any crash files through the same find-or-increment path as every other capture, so a crash that repeats on every restart is one row with a count. The crash file records the app's root, and the import stores the backtrace relative to it, as every other capture stores its frames: a crash that repeats after a deploy to a new release directory stays in its group (from 1.0.0-rc.2). Runtime crashes get `platform: "crash_capture"`; boot crashes get `platform: "boot_crash"`. Severity follows the error class like any other row (`Zeitwerk::NameError` is critical).

**Crash files** (from 1.0.0-rc.3): each crash is a file of its own, `red_crash_<app>-<digest>_<time>_<pid>-<random>.json`, in the system's temp directory or `crash_capture_path`. The app is the name errors are filed under (`application_name`), and the digest covers that name and the Rails environment. An app imports only its own files, also from a directory it shares with other apps. Where two apps have the same name and environment, a file is left to the app whose directory it names while that directory exists; release directories (`releases/<id>`) of one app count as one. If you rename an app, crashes it wrote under the old name are not imported. The file is written under another name (`.json.tmp`) and renamed once complete, so a booting process never reads half of one. No crash replaces another, even in a container, where the process has pid 1 on every start. The temp directory of a container is lost with the container: set `crash_capture_path` to a mounted volume if yours are replaced rather than restarted.

Files that earlier versions wrote, `red_crash_<pid>.json`, are still imported from a `crash_capture_path`. From the temp directory, where any app may have written them, only those that name this app's directory are; files from before 1.0.0-rc.2 name none and are left there. Apps on the same machine that still run an earlier version import every `red_crash_*.json` in a directory they share, so upgrade them all or give each its own `crash_capture_path`.

**A crash's environment** (from 1.0.0-rc.3): the crash file records the environment that raised it (`config.environment`, or `Rails.env`), and the crash is stored under it, so the same crash in two environments makes two groups, and the dashboard's environment filter finds each. A file from an earlier version names none: its crash gets the environment of the process that imports it.

**Who can read them** (from 1.0.0-rc.3): only the user that wrote a crash file can read it (mode 0600), whatever the umask and wherever it is written, because a crash's message and backtrace can hold data that the machine's other users shouldn't see. A process that runs as another user, such as a job worker with a user of its own, leaves the file where it is, and the web server imports it on its own next boot. If the worker should import the web server's crashes too:

- Run both as the same user. In separate containers, also set `crash_capture_path` to a directory on a volume both mount.
- Or keep two users, and set `crash_capture_path` to a directory that a group they share can write to, without the sticky bit: an import deletes the file it has stored. The directory's permissions don't open the files in it, so also give the group each file before the worker boots, for example in the script that starts it, as the web server's user or root: `find /var/lib/shop/crashes -name 'red_crash_*.json' -exec chgrp shop {} + -exec chmod 660 {} +`.

**When the import fails** (from 1.0.0-rc.3): a crash file the database can't take, because it is down or refuses the write, stays where it is and is tried again on the next boot, until it is 7 days old. The first time no connection can be had, or one is lost, ends the import for that boot, so a boot waits for the database once, not once per file. A file that can't be read or parsed, or that the database still refuses after 7 days, is renamed with `.failed` added; an earlier `.failed` file is never replaced. So is a file already over 7 days old the first time the database refuses it, for example after a long stop: it gets no further boots. The renamed file is kept as it was written. Failures are written to the log as `Capture failure in Services::CrashCapture.import!`, at most one line a minute for each kind. Processes that boot together, such as a web server and a job worker, import each file once. So is a file RED can read but not delete, such as another user's in the temp directory or one in a read-only directory: its crash is counted once, however often the app boots, and each boot logs that the file can't be deleted until you remove it.

### Boot Errors

The hook is registered from an engine initializer that runs right after your `config/initializers` and before Rails' `eager_load!` finisher. That ordering is what makes boot crashes visible: a `Zeitwerk::NameError` from a file that defines the wrong constant, a `SyntaxError` in a model, an initializer that raised — all of them kill the process before `config.after_initialize` runs, so a hook registered there (as this one was until 0.15) never saw exactly the crashes a boot check exists for. "Works in development, crashes in production" is this class of failure: autoloading is lazy in development and eager in production.

A crash captured while `Rails.application.initialized?` is still false is marked `phase: "boot"`, with the file and the constant for a `Zeitwerk::NameError` (parsed from its message and made relative to `Rails.root`) or the first application frame for anything else. The **Boot Errors** page under Diagnostics (`/errors/boot_errors`) lists them with file, constant, how many boots failed and first/last seen, each linking to the full error. A process killed by `SIGKILL` or a segfault is never seen by `at_exit`, in any tool.

### What Gets Captured

- **Exception details** — Class, message, backtrace
- **Cause chain** — Full exception cause chain
- **Runtime context** — Ruby version, Rails version, PID, uptime
- **GC stats** — Garbage collector state at crash time
- **Thread count** — Number of active threads

### Configuration

```ruby
RailsErrorDashboard.configure do |config|
  config.enable_crash_capture = true      # Master switch (default: false)
  config.crash_capture_path = nil         # Directory for crash files (default: Dir.tmpdir)
end
```

### Why This Matters

Honeybadger, Bugsnag and AppSignal register `at_exit` reporters too, so this is not unique to self-hosted tools. What differs is where the data goes: RED writes the crash to disk as the last act before exit — the database may already be unavailable — and imports it into your own database on the next boot. Segfaults and `kill -9` are never seen by `at_exit`, in any tool.

---

## Plugin System

### Architecture
- **Event-driven** extensibility
- **Safe execution** - plugin errors don't break the app
- **Easy to create** - Simple Ruby class interface
- **Lifecycle hooks** throughout error handling

### Available Events
- `on_error_logged`, `on_error_recurred`, `on_error_reopened` - An error is recorded, happens again, or reopens
- `on_error_resolved`, `on_error_muted`, `on_error_unmuted` - One error is resolved, muted or unmuted
- `on_errors_batch_resolved`, `on_errors_batch_muted`, `on_errors_batch_unmuted`, `on_errors_batch_deleted` - Batch actions
- `on_error_viewed` - Someone opens the error's page

### Built-in Plugins (Examples)

#### Metrics Plugin
- Send error metrics to StatsD, Datadog, Prometheus
- Track error counts, rates, severities
- Custom metric namespaces

#### Audit Log Plugin
- Log all error management actions
- Track who resolved/deleted what and when
- Compliance and accountability

#### Jira Integration Plugin
- Auto-create Jira tickets for critical errors
- Link errors to existing tickets
- Update tickets on resolution
- Configurable project and issue type

### Custom Plugins
- **Simple interface**: inherit from `RailsErrorDashboard::Plugin`
- **Register easily**: `RailsErrorDashboard.register_plugin(YourPlugin.new)`
- **Access full error object** in hooks
- **Extend functionality** without modifying core code

---

## Security & Privacy

### Authentication
- **HTTP Basic Auth** built-in (default)
- **Custom authentication** via `config.authenticate_with` lambda — use Devise, Warden, session-based, or any auth system
- **Configurable credentials** via environment variables
- **Fail-closed security** — lambda errors are rescued, logged, and result in 403 Forbidden
- **Default credentials protection** — Outside development and test, the app refuses to boot on blank credentials, or on the published default password (`youshallnotpass`) unless `ERROR_DASHBOARD_PASSWORD` sets it explicitly. That covers `staging`, `uat`, `demo` and any other name you deploy under, and the login enforces the same rule. The dashboard shows a reminder banner while the default password is in use. See [Dashboard Credentials](/rails_error_dashboard/docs/guides/configuration/#dashboard-credentials)

### Data Privacy
- **Self-hosted** - all data stays on your infrastructure
- **Sensitive data filtering** 🆕 — Passwords, tokens, secrets, API keys auto-filtered before storage (best-effort in free text such as the error message; see Sensitive Data Filtering)
- **Configurable filter patterns** 🆕 — Add custom patterns via `config.sensitive_data_patterns`
- **No external API calls** (except notifications you configure)
- **No telemetry or tracking**
- **Full control** over who sees error data

### Separate Database Isolation
- **Option to use separate database** for error logs
- **Isolate sensitive error data** from main app database
- **Different access controls** and backup policies

---

## 🏗️ Architecture & Code Quality

### Design Patterns
- **Service Objects** for business logic
- **CQRS (Command Query Responsibility Segregation)**
  - Commands: LogError, ResolveError, BatchOperations
  - Queries: ErrorsList, DashboardStats, AnalyticsStats
- **Value Objects** for immutable data (ErrorContext)
- **Repository pattern** via Query Objects

### Code Quality
- **RSpec suite** (unit, request and browser system specs) run in CI on every supported Rails version
- **Multi-version testing** (Rails 7.2, 8.0, 8.1)
- **Ruby 3.3, 3.4, 4.0 support**
- **CI/CD via GitHub Actions**
- **RuboCop linting**
- **Clean, maintainable code** you can understand and modify

### Extensibility
- **Plugin system** for custom integrations
- **Event hooks** throughout lifecycle
- **Configuration API** for customization
- **Open source** - fork and modify as needed

---

## 🛠️ Developer Experience

### Easy Installation
- **5-minute setup** with generator
- **Automatic migrations**
- **Automatic route mounting**
- **Works immediately** after installation

### Configuration
- **Simple initializer** with sensible defaults
- **Environment variable support** out of the box
- **Documented options** with inline comments
- **Override anything** you need

### Documentation
- **Comprehensive guides** for every feature
- **API reference** with examples
- **Mobile integration guide** (log mobile-originated errors through your own API endpoint)
- **Plugin development guide**
- **Troubleshooting guides**

### Testing Support
- **Multi-version testing** in CI: every supported Ruby (3.3 to 4.0) against every supported Rails (7.2 to 8.1)
- **Factory Bot integration** for test data
- **RSpec matchers** for common assertions
- **Test helpers** for error generation
- **RSpec request spec generator** — `rails generate rails_error_dashboard:rspec_request_specs` generates request specs for all dashboard endpoints

---

## Production Ready

### Performance
- **Handles high volume** with async logging and sampling
- **Database optimized** with proper indexes
- **Memory efficient** with pagination and limiting
- **Fast queries** using CQRS pattern

### Reliability
- **Safe error handling** - errors in error logging don't crash app
- **Plugin safety** - plugin errors logged but don't break dashboard
- **Retry logic** for failed notifications
- **Graceful degradation** when services unavailable

### Monitoring
- **ActiveSupport::Notifications** integration
- **Plugin events** for external monitoring
- **Metrics export** via plugins
- **Logs all actions** for debugging

---

## Advanced Analytics Features

**⚙️ Optional Features** - All advanced analytics are disabled by default. Enable the ones you need:
```ruby
config.enable_similar_errors = true          # Fuzzy error matching
config.enable_co_occurring_errors = true     # Co-occurring patterns
config.enable_error_cascades = true          # Cascade detection
config.enable_baseline_alerts = true         # Baseline anomaly alerts
config.enable_occurrence_patterns = true     # Cyclical/burst patterns
config.enable_error_correlation = true       # Version/user correlation
config.enable_platform_comparison = true     # Platform health comparison
config.enable_source_code_integration = true # Source code viewer (NEW!)
config.enable_git_blame = true               # Git blame integration (NEW!)
```

*All code is complete and covered by the RSpec suite that runs in CI. These advanced features provide powerful insights for production debugging.*

### Fuzzy Error Matching
- **Find similar errors** even with different error hashes
- **Similarity scoring** (0.0 - 1.0)
- **Backtrace pattern matching** using signatures
- **Levenshtein distance** on error messages
- **Configurable similarity threshold** (default: 0.6)

### Co-occurring Error Patterns
- **Detect errors that happen together** in time
- **Configurable time window** (default: 5 minutes)
- **Frequency analysis** for related errors
- **Help identify errors that follow one another**

### Error Cascade Detection
- **Find errors that often follow another** (parent → child) within 60 seconds
- **Detect when one error is followed by another** — temporal association, not proven causation
- **Average delay calculation** between related errors
- **Cascade probability scoring**
- **Background analysis job** — `RailsErrorDashboard::CascadeDetectionJob`, scheduled by you like the other periodic jobs (hourly, with a 24-hour lookback)

### Baseline Monitoring & Anomaly Detection
- **Statistical baseline calculation** (hourly, daily, weekly)
- **Mean, standard deviation, percentiles** (95th, 99th)
- **Outlier removal** (> 3 std devs)
- **Anomaly severity levels**:
  - Elevated (2-3 std devs)
  - High (3-4 std devs)
  - Critical (4+ std devs)
- **Historical baseline tracking**

### Automated Baseline Alerts
- **Proactive notifications** when baselines exceeded
- **Configurable thresholds** (default: 2 std devs)
- **Alert cooldown** to prevent spam (default: 120 minutes)
- **Severity filtering** (only alert on critical/high)
- **Integration with notification system**

### Enhanced Occurrence Patterns
- **Cyclical pattern detection** (daily/weekly rhythms)
- **Business hours vs night patterns**
- **Weekend patterns**
- **Burst detection** (many errors in short time)
- **Pattern strength scoring**
- **Hourly heatmap visualization**

### Error Correlation Analysis
- **Version correlation** - which releases have more errors
- **User correlation** - users affected by multiple error types
- **Time-based correlation** - errors at same time of day
- **Release quality tracking**
- **Problematic version identification**

### Platform-Specific Baselines
- **Separate baselines per platform** (iOS, Android, Web, API)
- **Platform health comparison**
- **Cross-platform correlation**
- **Platform stability scores**

---

## v0.2 Quick Wins (NEW!)

All v0.2 features are production-safe and designed around the core principle: **never break the host app**.

### Exception Cause Chain

When exceptions wrap other exceptions (common with network errors, database failures, etc.), the full cause chain is captured:

```
RuntimeError: Failed to load user profile
  └── caused by: SocketError: Connection refused
        └── caused by: Errno::ECONNREFUSED: Connection refused - connect(2) for 127.0.0.1:6379
```

Stored as structured JSON in the `exception_cause` column. Displayed on the error detail page with a collapsible cause chain viewer. No configuration needed.

### Custom Fingerprint Lambda

Override the default error grouping with a lambda:

```ruby
config.custom_fingerprint = ->(exception, context) {
  case exception
  when ActiveRecord::RecordNotFound
    "record-not-found-#{context[:controller_name]}"
  when ActionController::RoutingError
    "routing-error"  # Group all 404s together
  else
    nil  # Fall back to default fingerprinting
  end
}
```

### CurrentAttributes Integration

Automatically captures all values from your `ActiveSupport::CurrentAttributes` subclasses:

```ruby
# Your app defines:
class Current < ActiveSupport::CurrentAttributes
  attribute :user, :account, :request_id
end

# We auto-capture: { user: ..., account: ..., request_id: ... }
# Zero configuration needed
```

### Enriched HTTP Context

Every error from an HTTP request automatically captures:

| Field | Example | Description |
|-------|---------|-------------|
| `http_method` | `GET` | Request method |
| `hostname` | `api.myapp.com` | Server hostname |
| `content_type` | `application/json` | Request content type |
| `request_duration_ms` | `342` | Time elapsed before error |

### Environment Info

Captured once at error time, so you can see exactly what was running:

```json
{
  "ruby_version": "3.3.0",
  "rails_version": "8.1.1",
  "gem_versions": { "puma": "6.4.0", "sidekiq": "7.2.0" },
  "server": "Puma",
  "database_adapter": "postgresql"
}
```

### Sensitive Data Filtering

Automatically scrubs sensitive data from error context before storage:

```ruby
# Enabled by default. Configure patterns:
config.filter_sensitive_data = true
config.sensitive_data_patterns = [
  /password/i, /token/i, /secret/i, /api_key/i,
  /authorization/i, /credit_card/i, /ssn/i
]
```

Values under keys matching these patterns are replaced with `[FILTERED]`: in request params, the query string of the request URL, breadcrumbs and captured variables.

**Messages are free text, so their redaction is best-effort.** In the error message and its cause chain, RED redacts `key=value`, `key: value`, JSON pairs such as `"token":"…"`, `Bearer` tokens and card numbers, when the key matches the patterns above. A secret in any other shape is stored as it appears, so if your messages can carry secrets in another form, raise them with a sanitised message.

**Filtering fails closed.** If a filter step fails, the field it was cleaning is stored as `[FILTERED]`, never the raw value.

**Size limits.** A message keeps its first 10,000 characters plus a marker saying how many were cut. Request params over 64,000 bytes keep their smaller values, with the largest replaced by `[TRUNCATED]` and `"_truncated": true` added. Any other text value over 65,535 bytes is cut, or left out when it holds JSON, so an error is always recorded, on MySQL too.

**Session IDs.** While filtering is on, the session ID recorded on each occurrence is stored as a keyed digest (`h1:` followed by 32 hex characters, an HMAC keyed with your `secret_key_base`), never the raw ID. Occurrences from one session still share a value, so `ErrorOccurrence.for_session(raw_id)` keeps working, but the stored value cannot be used to resume a session. Rotating `secret_key_base` breaks that correlation across the rotation. After upgrading from 0.12.x or earlier, run `rails rails_error_dashboard:digest_session_ids` once to convert rows stored before the change; it is idempotent. With `filter_sensitive_data = false` the raw ID is stored. An app with no `secret_key_base` stores no session ID: a digest under a key everyone knows would protect nothing.

### Auto-Reopen on Recurrence

When a resolved error occurs again, it automatically:
1. Sets `resolved = false` and `status = "new"`
2. Records `reopened_at` timestamp
3. Increments `occurrence_count`
4. Shows a "Reopened" badge in the dashboard

This applies to `resolved` errors only. A **Won't Fix** error is sticky: its recurrences are counted on the same row, at any age, and it is never reopened or notified about — see the [glossary](/rails_error_dashboard/docs/reference/glossary/#wont-fix).

### Notification Throttling

Three layers to prevent alert fatigue:

- **Severity filter** — Only notify for errors above a minimum severity
- **Per-error cooldown** — Don't re-notify for the same error within N minutes
- **Threshold alerts** — Notify at milestone occurrence counts (10, 50, 100, 500, 1000)

### BRIN Indexes

PostgreSQL BRIN index on `occurred_at` for time-series performance:
- 72KB index vs 676MB B-tree equivalent
- Functional index on `DATE(occurred_at)` for 70x faster dashboard queries
- Automatic retention cleanup job for old errors

### Structured Backtrace

Uses `backtrace_locations` (Ruby 2.0+) when available for richer data:
- Proper `path`, `lineno`, and `label` fields
- Falls back gracefully to string parsing

### Reduced Dependencies

Core gem requires 4 runtime gems: `rails`, `pagy`, `groupdate`, and `concurrent-ruby`. Four previously-required dependencies are now optional:
- `browser` — for User-Agent platform detection
- `chartkick` — for chart helpers (falls back to CDN-only JS)
- `httparty` — for webhook/notification HTTP calls (falls back to Net::HTTP)
- `turbo-rails` — for live updates, with `enable_live_updates` (without it the dashboard does not auto-refresh)

---

## Metrics & Reporting

### Dashboard Metrics
- **Today's errors** count with trend
- **This week's errors** with comparison
- **Unresolved errors** count
- **Resolved errors** count
- **Resolution rate** percentage

### Analytics Page
- **Error trends over time** (line charts)
- **Error count by severity** (donut charts)
- **Top error types** (bar charts)
- **Platform breakdown** (pie charts)
- **Error rate calculations**

### Developer Insights
- **Priority scoring** for triage
- **User impact percentage**
- **Platform stability scores**
- **Resolution time averages**
- **Error velocity** (increasing/decreasing)

---

**🎉 That's every feature!** Rails Error Dashboard is a comprehensive, production-ready error tracking solution built specifically for Rails developers who value ownership and privacy.

---

## 🔧 How to Enable/Disable Features

### During Installation

When you run the installer, you'll be prompted to select which optional features to enable:

```bash
rails generate rails_error_dashboard:install
```

**Interactive Mode** (default):
```text
━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
  Rails Error Dashboard - Installation
━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━

[1/23] Slack Notifications
    Send errors to Slack channels instantly
    Enable? (y/N): y
    ✓ Enabled

[2/23] Email Notifications
    Email error alerts to your team
    Enable? (y/N): n
    ✗ Disabled

... (continues for all features)
```

**Non-Interactive Mode** (for automation/CI):
```bash
rails generate rails_error_dashboard:install \
  --no-interactive \
  --slack \
  --async_logging \
  --baseline_alerts \
  --platform_comparison
```

**Available CLI Flags**:
- `--slack` - Enable Slack notifications
- `--email` - Enable email notifications
- `--discord` - Enable Discord notifications
- `--telegram` - Enable Telegram notifications
- `--pagerduty` - Enable PagerDuty notifications
- `--webhooks` - Enable webhook notifications
- `--async_logging` - Enable async error logging
- `--error_sampling` - Enable error sampling
- `--separate_database` - Use separate database
- `--baseline_alerts` - Enable baseline anomaly alerts
- `--similar_errors` - Enable fuzzy error matching
- `--co_occurring_errors` - Enable co-occurring error detection
- `--error_cascades` - Enable error cascade detection
- `--error_correlation` - Enable error correlation analysis
- `--platform_comparison` - Enable platform comparison
- `--occurrence_patterns` - Enable occurrence pattern detection
- `--source_code_integration` - Enable source code viewer
- `--git_blame` - Enable git blame integration
- `--breadcrumbs` - Enable breadcrumbs (request activity trail)
- `--system_health` - Enable system health snapshot
- `--local_variables` - Enable local variable capture via TracePoint
- `--instance_variables` - Enable instance variable capture via TracePoint
- `--detect_swallowed_exceptions` - Enable swallowed exception detection (Ruby 3.3+)
- `--diagnostic_dump` - Enable on-demand diagnostic dump
- `--rack_attack_tracking` - Enable Rack Attack event tracking (requires breadcrumbs)
- `--crash_capture` - Enable process crash capture via at_exit hook

### After Installation

All features can be enabled or disabled at any time by editing your initializer:

**Location**: `config/initializers/rails_error_dashboard.rb`

#### To Enable a Feature

1. Open the initializer file
2. Find the feature section (use Cmd/Ctrl+F to search)
3. Uncomment the configuration lines if needed
4. Set `config.enable_[feature_name] = true`
5. Add any required settings (webhook URLs, etc.)
6. Restart your Rails server

**Example** - Enabling Slack notifications:
```ruby
# Before:
# config.enable_slack_notifications = false
# config.slack_webhook_url = ENV["SLACK_WEBHOOK_URL"]

# After:
config.enable_slack_notifications = true
config.slack_webhook_url = ENV["SLACK_WEBHOOK_URL"]
config.dashboard_base_url = ENV["DASHBOARD_BASE_URL"]  # For clickable links
```

**Example** - Enabling baseline alerts:
```ruby
# Before:
# config.enable_baseline_alerts = false

# After:
config.enable_baseline_alerts = true

# Optional tuning:
config.baseline_alert_threshold_std_devs = 2.0  # Sensitivity (default: 2.0)
config.baseline_alert_severities = [:critical, :high]  # Which severities to alert on
config.baseline_alert_cooldown_minutes = 120  # Minutes between alerts
```

#### To Disable a Feature

1. Open the initializer file
2. Find the feature section
3. Set `config.enable_[feature_name] = false`
4. Or comment out the entire section
5. Restart your Rails server

**Example** - Disabling email notifications:
```ruby
# Before:
config.enable_email_notifications = true
config.notification_email_recipients = ENV.fetch("ERROR_NOTIFICATION_EMAILS", "").split(",")

# After:
config.enable_email_notifications = false
# config.notification_email_recipients = ENV.fetch("ERROR_NOTIFICATION_EMAILS", "").split(",")
```

#### Restart Required

After changing any configuration, you must restart your Rails server:

```bash
# Development
rails server

# Production
systemctl restart myapp
# or
touch tmp/restart.txt  # For Passenger
```

### Feature Combinations

You can enable/disable any combination of features. Here are some recommended configurations:

#### Minimal Setup (Small Apps)
```ruby
config.enable_slack_notifications = true  # Just one notification channel
# Everything else disabled
```

#### Production SaaS
```ruby
# Notifications
config.enable_slack_notifications = true
config.enable_pagerduty_notifications = true

# Performance
config.async_logging = true

# Analytics
config.enable_baseline_alerts = true
config.enable_platform_comparison = true
config.enable_error_correlation = true

# Debugging
config.enable_breadcrumbs = true
config.enable_system_health = true
```

#### Enterprise/High-Scale
```ruby
# All notifications
config.enable_slack_notifications = true
config.enable_email_notifications = true
config.enable_pagerduty_notifications = true

# All performance features
config.async_logging = true
config.sampling_rate = 0.1  # Sample 10% of non-critical errors
config.use_separate_database = true

# All advanced analytics
config.enable_baseline_alerts = true
config.enable_similar_errors = true
config.enable_co_occurring_errors = true
config.enable_error_cascades = true
config.enable_error_correlation = true
config.enable_platform_comparison = true
config.enable_occurrence_patterns = true

# Developer tools
config.enable_source_code_integration = true
config.enable_breadcrumbs = true
config.enable_system_health = true
```

### Environment-Specific Configuration

You can enable different features per environment:

```ruby
RailsErrorDashboard.configure do |config|
  # Core settings (all environments)
  config.dashboard_username = ENV.fetch("ERROR_DASHBOARD_USER", "gandalf")
  config.dashboard_password = ENV.fetch("ERROR_DASHBOARD_PASSWORD", "youshallnotpass")

  # Production-only features
  if Rails.env.production?
    config.enable_slack_notifications = true
    config.enable_pagerduty_notifications = true
    config.async_logging = true
    config.enable_baseline_alerts = true
  end

  # Development-only features
  if Rails.env.development?
    # Note: Authentication is always required and cannot be disabled
    config.sampling_rate = 0.5  # Reduce noise in development
  end

  # Staging-specific
  if Rails.env.staging?
    config.enable_slack_notifications = true  # Notify #staging-errors channel
    config.enable_baseline_alerts = true  # Test alert logic
  end
end
```

### Checking Enabled Features

To see which features are currently enabled, you can check in the Rails console:

```ruby
# Rails console
config = RailsErrorDashboard.configuration

# Check specific features
config.enable_slack_notifications  # => true or false
config.enable_baseline_alerts      # => true or false

# List all advanced analytics features
{
  similar_errors: config.enable_similar_errors,
  co_occurring: config.enable_co_occurring_errors,
  cascades: config.enable_error_cascades,
  baselines: config.enable_baseline_alerts,
  correlation: config.enable_error_correlation,
  platform_comparison: config.enable_platform_comparison,
  patterns: config.enable_occurrence_patterns
}

# v0.2 features
{
  filter_sensitive_data: config.filter_sensitive_data,
  custom_fingerprint: config.custom_fingerprint.present?,
  notification_minimum_severity: config.notification_minimum_severity,
  notification_cooldown_minutes: config.notification_cooldown_minutes,
  notification_threshold_alerts: config.notification_threshold_alerts
}
```

### Feature Documentation

For detailed information about what each feature does and when to use it, see the relevant sections above:

- **Notifications**: [🚨 Notifications & Alerting](#notifications--alerting)
- **Performance**: [⚡ Performance & Scalability](#performance--scalability)
- **Advanced Analytics**: [🎯 Advanced Analytics Features](#advanced-analytics-features)

---

**📚 [Back to Documentation →](/rails_error_dashboard/docs/documentation/)**
