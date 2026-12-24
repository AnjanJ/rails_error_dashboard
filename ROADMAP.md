# Rails Error Dashboard — Roadmap

> Last updated: December 7, 2026 | Current version: v1.0.0-rc.1 | Next: 1.0.0-rc.2 (due December 11), then 1.0.0 by December 31
>
> **Working analysis docs are local-only, by design.** Earlier revisions of this file linked to
> `DEEP_INTROSPECTION_ANALYSIS.md`, `FAULTLINE_COMPARISON.md`, `TIMESERIES_ANALYSIS.md` and
> `HOST_APP_SAFETY.md`. All four exist on the maintainer's machine but are listed in `.gitignore`
> and have never been committed, so the links were dead for every reader of the
> public repo. The links are removed here rather than repaired.
>
> **The safety knowledge itself is committed and current** — `HOST_APP_SAFETY.md` was distilled
> into `.claude/skills/host-app-safety/SKILL.md`, which carries its rules (7 expanded to 11),
> performance budgets, incident post-mortems and code-review checklist. `CLAUDE.md` rule 1 is the
> one-line form. Nothing load-bearing depends on the uncommitted originals.

## The Big Picture

The gem sits in a **sweet spot**: more capable than Solid Errors (488 stars, minimal by design) and Faultline (87 stars, young), but infinitely simpler to run than self-hosted Sentry (12+ Docker services). The positioning is clear:

> **"It's just a gem."** No Docker Compose, no separate services, no DevOps team. `bundle install`, migrate, mount, done.

### Competitive Landscape

| Metric | rails_error_dashboard | solid_errors | faultline | findbug | exception_notification |
|--------|-----------------------|-------------|-----------|---------|----------------------|
| Total Downloads | 47,992 | 377,820 | N/A (git-only) | 2,542 | 23,958,401 |
| GitHub Stars | 92 | 488 | 87 | 25 | 2,173 |
| Last Commit | 2026-09-25 (active) | 2025-11-24 (stale) | 2026-05-14 (slowing) | 2026-02-25 (active) | 2025-03-22 (dormant) |
| Dashboard UI | Yes (Bootstrap 5) | Yes (minimal) | Yes (Tailwind) | Yes | No |
| Notifications | Slack, Email, Discord, Telegram, PagerDuty, Webhooks | Email | Telegram, Slack, Email, Webhooks | Slack, Email, Discord, Webhooks | Email, Slack, many more |
| Issue Trackers | GitHub, GitLab, Codeberg, Linear | No | No | No | No |
| i18n | 11 locales (v0.9.0) | No | No | No | No |
| OpenTelemetry | Exports its own spans; consumes GenAI spans (v0.7.0/v0.8.0) | No | No | No | No |
| LLM Observability | Yes (v0.7.0) | No | No | No | No |
| Rails Versions | 7.2 - 8.1 | 7.1+ | 8.0+ | 7.0+ | 7.1+ |
| Dependencies | 3 required (pagy, groupdate, concurrent-ruby) + optional | 0 extra | 0 extra | 7 (incl. Redis) | 2 |
| Local Variables | Yes (TracePoint) | No | Yes (TracePoint) | No | No |
| Auth | HTTP Basic + Custom Lambda | N/A | Devise/Warden/Lambda | ? | N/A |
| Error Model | Single record + count | Single record | Group + Occurrences | Single record | N/A |
| GitHub Issues | Yes (GitHub, GitLab, Codeberg, Linear) | No | Yes | No | No |
| Auto-Reopen | Yes | No | Yes | No | N/A |
| Copy for LLM | Yes (v0.5.3+) | No | No | No | No |
| Telegram | Yes (v0.15.0) | No | Yes | No | No |
| Performance Monitoring | Deferred, see (Z) | No | No | Yes (Redis-based) | No |

> RED's downloads, stars and last commit re-verified against RubyGems and the GitHub API on 2026-09-25.
> Every other project's figures are as of 2026-08-25 and were not re-checked. `faultline` is
> git-only, so its RubyGems row stays N/A; its star count is the `dlt/faultline` repo.

### vs SaaS (Sentry, Honeybadger, Rollbar, Bugsnag, Airbrake)

- **Zero recurring cost** — the biggest pain point with every SaaS is pricing at scale
- **Data sovereignty** — all data stays on your server
- **No external dependencies** — runs on your existing Rails + Postgres stack
- **5-minute setup** — versus Sentry self-hosted needing a DevOps team

### The Unfair Advantage: We're Inside the App

No SaaS can do what a gem running inside the Rails process can do. Sentry gets an error payload over HTTP. We get the entire Ruby VM, the database connection pool, the request lifecycle, `ActiveSupport::Notifications`, `GC.stat`, `ObjectSpace`, the middleware stack, and every model in the app.

Rails already instruments **everything** via `ActiveSupport::Notifications`:
- Every SQL query (`sql.active_record`) — duration, cached?, row_count
- Every controller action (`process_action.action_controller`) — view_runtime, db_runtime, allocations
- Every partial/template render (`render_partial.action_view`) — identifier, allocations
- Every cache read/write (`cache_read.active_support`) — key, hit/miss
- Every job enqueue/perform (`enqueue.active_job`, `perform.active_job`) — adapter, db_runtime
- Every email delivery (`deliver.action_mailer`) — mailer, subject, to
- Every transaction (`transaction.active_record`) — outcome (commit/rollback)
- Deprecation warnings (`deprecation.rails`) — message, callstack
- Unpermitted parameters (`unpermitted_parameters.action_controller`) — rejected keys

Plus direct access to:
- `GC.stat` — heap_live_slots, major_gc_count, total_allocated_objects
- `Process` RSS — memory usage at error time
- `Thread.list` — thread count, backtraces
- `ActiveRecord::Base.connection_pool.stat` — pool size, busy, waiting, dead
- `Puma.stats` — worker capacity, backlog, thread utilization
- `ActiveSupport::CurrentAttributes` — auto-detect current user, tenant, request context
- `Sidekiq::Stats` / `SolidQueue::FailedExecution` — background job health
- `Rails.cache.redis.info` — cache hit rates, memory usage
- Database introspection — table sizes, unused indexes, active queries, lock contention

**Tagline: "Everything Sentry shows you, minus the $442/month bill, plus things only a gem inside your app can know."**

---

## Tier 0 — Insider Advantage Features (only possible because we're inside the process)

These features depend on running inside the process. Not all of them are unique — SaaS agents also ship breadcrumbs, `at_exit` capture and N+1 detection (see the verified ledger in `.shipkit/research/`) — but attaching runtime state to the error record is found nowhere else.

### A. Breadcrumbs via ActiveSupport::Notifications (zero config) — DONE
- **What:** Subscribe to Rails instrumentation events, keep a rolling buffer per-request (last 25-50 events). When an error fires, attach the buffer as a timeline. The developer sees every SQL query, cache hit/miss, partial render, and job enqueue that happened before the crash
- **Why:** Sentry and Honeybadger have breadcrumbs, but they require SDK configuration. We get them **automatically** because Rails already emits the events. Zero config for the user
- **Implementation:** `ActiveSupport::Notifications.subscribe` for key events, store in `Thread.current[:error_dashboard_breadcrumbs]`, flush on error capture
- **Effort:** 2-3 days
- **Impact:** Differentiation +++ (neither Solid Errors nor Faultline have this)
- **Implemented:** Ring buffer (40 items), thread-local, 7 event categories (sql, controller, cache, job, mailer, deprecation, custom), color-coded timeline UI, async-compatible. Safe by design: every subscriber wrapped in rescue, message truncation, internal queries filtered, sensitive data filtered

### B. Per-Request SQL Analysis & N+1 Detection — DONE
- **What:** Subscribe to `sql.active_record`, count queries per request, detect repeated query patterns. When an error fires, attach: total query count, total DB time, and flagged N+1 patterns (same query fingerprint executed 3+ times)
- **Why:** N+1 queries are the #1 Rails performance problem. The Bullet gem only works in development. Prosopite is typically disabled in production. We can do lightweight N+1 detection on every request that errors, for free
- **Effort:** 1-2 days
- **Impact:** Differentiation ++ (Sentry, AppSignal, Scout and Skylight detect N+1 with tracing on; RED does it on the errored request without tracing, self-hosted)
- **Implemented:** Per-error N+1 detection card (display-time analysis, zero request overhead), smart SQL normalization, configurable threshold (default 3). v0.3.0 added: aggregate N+1 Queries page (`/errors/n_plus_one_summary`) grouped by SQL fingerprint across all errors, eager loading tips with extracted table names

### C. System Health Snapshot at Error Time — DONE
- **What:** At the moment an error is captured, snapshot: process RSS (memory), `GC.stat` (heap pressure, GC count), `Thread.list.count`, `ActiveRecord::Base.connection_pool.stat` (pool exhaustion), and `Puma.stats` if available (server capacity)
- **Why:** Developers always ask "was the server under pressure when this happened?" Memory leaks, connection pool exhaustion, and thread starvation all cause errors that are impossible to diagnose without this context. Every APM has GC, pool and Puma metrics as time-series graphs; none attaches them to the error record
- **Effort:** 1 day
- **Impact:** Differentiation ++ (unique: stored on the error, not a graph beside it)
- **Implemented:** Sub-millisecond capture, every metric individually rescue-wrapped, no ObjectSpace, no Thread backtraces, no subprocess. Displays GC stats, process memory, thread count, connection pool, and Puma stats on error detail page

### C2. Refresh or version the runtime snapshot on recurrence — DONE (v0.11.1)
- **What:** `FindOrIncrementError#increment_existing` (and `reopen_existing`) update only `occurrence_count`, `last_seen_at`, user/request fields and environment. `system_health`, local/instance variables and breadcrumbs are written once, when the grouped error row is created, and `error_occurrences` stores only user/request/session ids. For a 21-occurrence error the health snapshot is from occurrence #1
- **Why:** The headline claim is "the state of the process at the moment of failure"; today that is true only for the first failure in a 24 h dedup window. Either overwrite the snapshot on each recurrence (cheap, keeps the row small, loses history) or persist it per occurrence (honest version of the claim, needs a column on `error_occurrences` and a UI to browse them)
- **Effort:** Half a day (overwrite) / 2 days (per-occurrence + UI)
- **Impact:** Credibility +++ — found 2026-08-27 while verifying README copy
- **Implemented:** the overwrite option. `FindOrIncrementError::REFRESHED_CONTEXT` (breadcrumbs, system_health, local/instance variables, http_method, hostname, content_type, request_duration_ms) is copied onto the row on every increment, reopen and race-retry; keys the occurrence did not capture (storm :lite, feature off, column missing) leave the stored payload untouched, and app_version/git_sha/occurred_at are never refreshed because release tracking depends on first-seen. Per-occurrence history remains a follow-up

### C3. Per-occurrence context history — DONE (v0.16.0)
- **Implemented (0.16.0, #290):** each occurrence keeps its own breadcrumbs, system health and local and instance variables in `rails_error_dashboard_error_occurrence_contexts`, for the newest `config.occurrence_context_limit` occurrences of an error (default 25; 0 stores none). The History tab lists them under Captured occurrences, and opening one shows its cards. See [Occurrence Context History](docs/FEATURES.md#occurrence-context-history-v0160). The design below is what was planned
- **What:** Keep the moment-of-failure context for the last N occurrences of an error, not only the latest (C2). A 1:1 side table `rails_error_dashboard_error_occurrence_contexts` (`error_occurrence_id`, `payload`, `created_at`) written after the `ErrorOccurrence` insert whenever `FindOrIncrementError#latest_context` is non-empty; trimmed to `config.occurrence_context_limit` (default 25, matching the calm-weather sampling threshold) per error; retention cascades through the existing occurrence cleanup. The History tab links each occurrence that has a context row to `?occurrence=ID`, and the detail page renders the existing system-health, breadcrumb and variable cards from that payload instead of the row's latest
- **Why:** C2 makes the error row show the *latest* failure; this is the honest long form of "the state of the process at the moment of failure" — every captured failure, browsable. A separate table (not a column on `error_occurrences`) keeps `CoOccurringErrors` and the cascade queries, which load occurrence rows with `SELECT *`, from paying for multi-KB blobs; a storm-shed capture simply has no row
- **Constraints:** storage is bounded by the same storm ladder that limits full-context captures today; needs an incremental migration, so it is a minor release (feat), with the installer/upgrade-path test and the demo repo's schema dumps updated in step
- **Effort:** 1–2 days incl. specs (command, model, request, one system spec)
- **Impact:** Credibility +++ — completes C2; deferred from 0.11.1 on 2026-08-27

### D. Auto-Enriched User Context via CurrentAttributes — DONE
- **What:** At error time, check `ActiveSupport::CurrentAttributes.subclasses` for the host app's `Current` class. If `Current.user` exists, auto-capture user email/name/id without requiring configuration
- **Why:** Currently the gem requires config or relies on `controller.current_user`. With CurrentAttributes detection, user context is captured automatically — true zero-config. This is how Honeybadger's auto-context works, but we can do it more deeply because we're in-process
- **Effort:** Half day
- **Impact:** Polish ++ (zero-config appeal)

### E. Error Replay — "Copy as curl" / "Copy as RSpec" — DONE
- **What:** Capture HTTP method, path, headers (filtered), params, and body at error time. Generate a one-click "Copy as curl" command and "Copy as RSpec request spec" on the error detail page
- **Why:** The hardest part of fixing a production error is reproducing it. Handing the developer a ready-to-run curl command or test gets them from "I see the error" to "I can reproduce it" in seconds. **Sentry offers a curl view of the request; no competitor generates a runnable test**
- **Effort:** 1-2 days
- **Impact:** Novel +++ (the RSpec generator is unique; curl is shared with Sentry)
- **Implemented:** `CurlGenerator` service + "Copy as curl" button, `RspecGenerator` service + "Copy as RSpec" button. Both in Request Context card on error detail page. Shell-escaped, fail-safe, handles all HTTP methods and edge cases. 14 test cases for RSpec generator

### F. Deprecation Warning Tracker — DONE
- **What:** Subscribe to `deprecation.rails` notifications. Capture deprecation warnings with their callstack and display on a dedicated "Deprecations" tab. Group by warning type, show frequency, and flag which code paths trigger them
- **Why:** Deprecation warnings are "future errors" — things that will break on the next Rails upgrade. No error tracker integrates these (deprecation_collector does it as a standalone gem). This turns the dashboard into a Rails upgrade planning tool. Needs the host's deprecation behaviour to include `:notify`, and only sees requests that later raised
- **Effort:** 1 day
- **Impact:** Unique among error trackers ++ (no error tracker integrates this; deprecation_collector does it standalone)
- **Implemented:** Per-error red summary card with warning message and caller location. v0.3.0 added: aggregate Deprecations page (`/errors/deprecations`) grouped by message+source across all errors, with occurrence counts, affected error links, and 7/30/90 day filtering. Rails Upgrade Guide link

### G. Background Job Health Panel — DONE
- **What:** If Sidekiq is loaded, read `Sidekiq::Stats` (retry queue, dead queue, queue latencies). If SolidQueue, read `SolidQueue::FailedExecution`. Show a "Background Jobs" health panel alongside errors. Correlate failed jobs with error logs
- **Why:** Failed background jobs ARE errors, but most dashboards miss them entirely. Showing retry queue growing, dead jobs accumulating, and queue latency spiking alongside error rates gives a complete operational picture
- **Effort:** 1-2 days
- **Impact:** Operational value ++ (fills a real gap)
- **Implemented:** `SystemHealthSnapshot` service auto-detects and captures Sidekiq (enqueued/processed/failed/dead/scheduled/retry/workers), SolidQueue (ready/scheduled/claimed/failed/blocked), and GoodJob (queued/errored/finished) stats in `system_health` JSON column. Job Health page (`/errors/job_health_summary`) displays per-error job queue stats sorted by failed count, with summary cards (errors with job data, total failed, adapters detected), adapter badges, color-coded failed counts, and 7/30/90 day filtering. Active Job Guide link. Sidebar nav link under `enable_system_health` guard

### H. Database Health Panel — DONE
- **What:** Query `pg_stat_user_tables` (table sizes), `pg_stat_user_indexes` (unused indexes, scan counts), `pg_stat_activity` (active/blocked queries), and connection pool stats. Show as a "Database Health" tab
- **Why:** This is what PgHero does as a standalone gem. Having it built into the error dashboard means developers see database issues in the same context as errors. "Your users table is 4.2GB with 3 unused indexes" next to "ActiveRecord::StatementTimeout errors spiked 3x this week"
- **Effort:** 1-2 days
- **Impact:** Operational value ++ (lightweight PgHero built-in)
- **Implemented:** Two-section DB Health page (`/errors/database_health_summary`). **Section A (Live):** `DatabaseHealthInspector` service queries PostgreSQL system views at display time (not capture path) — connection pool stats (all adapters), table stats from `pg_stat_user_tables` (size, rows, scans, dead tuples, vacuum timestamps), unused indexes from `pg_stat_user_indexes`, connection activity from `pg_stat_activity` (aggregates only). Host app vs gem tables separated, gem tables collapsible. Non-PostgreSQL adapters get info banner with pool stats still shown. **Section B (Historical):** `DatabaseHealthSummary` query extracts `connection_pool` data from `system_health` JSON per-error, with utilization % (color-coded: >=80% danger, >=60% warning), stress-score sorting (busy+dead+waiting), dead/waiting badges, and 7/30/90 day filtering. Database Guide link. Sidebar nav link under `enable_system_health` guard

### I. Cache Health Monitoring — DONE
- **What:** Subscribe to `cache_read.active_support`, track hit/miss ratio over time. Show cache effectiveness on the dashboard. Alert when hit rate drops below threshold
- **Why:** A sudden cache hit rate drop often **precedes** error spikes (Redis went down, cache keys changed after deploy). Sentry's Caches module reports miss rate and throughput with tracing; RED's aggregate is computed only from cache operations inside errored requests, without tracing
- **Effort:** 1 day
- **Impact:** Operational value + (useful correlation)
- **Implemented:** Per-error cache card with reads, writes, hit rate (color-coded), total time, slowest operation. Hit rate advisories when below 80%. v0.3.0 added: aggregate Cache Health page (`/errors/cache_health_summary`) sorted worst-first across all errors. Rails Caching Guide link

### J. Enriched Error Context (Low-Hanging Fruit) — DONE
- **What:** Capture these additional data points at error time — all trivially available from the Rack env and Rails internals:
  - HTTP method (`request.method`) — GET vs POST matters enormously
  - Response status code — 500? 422? 503?
  - Request headers (filtered allowlist: Content-Type, Accept, Referer, X-Request-Id)
  - Server hostname (`Socket.gethostname`)
  - Request duration at point of failure (timer from middleware entry)
  - Queue time from `X-Request-Start` header (time in load balancer)
  - Database query count and total time for the request
  - Rails environment (`Rails.env`)
- **Why:** These are the data points developers most frequently say are "missing" from error reports. Every SaaS captures HTTP method and headers. We currently don't
- **Effort:** 1 day
- **Impact:** Parity +++ (closes the biggest context gap vs. SaaS)
- **Implemented:** HTTP method, hostname, content type, request duration captured via migrations + ErrorContext value object

---

## Deep Introspection — Ruby VM-Level Capabilities

> The research behind this section — competitive analysis, implementation architecture, benchmarks and sources — lived in an uncommitted working doc. The conclusions that survived it are stated inline below, including the performance budget table at the end of this section.

These features use Ruby's VM-level APIs and TracePoint to capture context that, taken together, **no other error tracker** provides (local variables alone are table stakes — Sentry, Honeybadger and Rollbar all capture them; instance variables of `self`, the runtime snapshot on the error and the swallowed-exception aggregate are the parts nobody else has). The research validates that these are production-safe — Sentry ships TracePoint(:raise) globally, and all system health APIs are read-only with <1ms overhead.

### The Killer Combination (Our Unique Differentiator)

No existing tool — not Sentry, not New Relic, not Datadog — combines **all of these** in a single, self-hosted gem:
- Local variables at raise point + instance variables of `self`
- Exception cause chain (root cause detection)
- System health snapshot (GC, memory, connection pool, threads, Puma)
- Breadcrumb trail (SQL, cache, controller actions, log messages)
- Zero-config user context via CurrentAttributes
- Swallowed exception detection (Ruby 3.3+)

**What the developer sees** (unified error report):
```
Error: NoMethodError — undefined method 'email' for nil
  at app/controllers/users_controller.rb:42 in `show`

Local Variables:
  user_id = 123
  user = nil                    <- THE BUG
  format = "html"

Cause Chain:
  1. NoMethodError: undefined method 'email' for nil
  2. ActiveRecord::RecordNotFound: Couldn't find User with id=123  (ROOT CAUSE)

Instance Variables (@self = UsersController):
  @current_user = User#1 (admin@example.com)
  @_request = GET /users/123

Breadcrumbs (last 15 events):
  12:00:01.001  [sql]     SELECT "users".* FROM "users" WHERE id = 1  (0.3ms)
  12:00:01.005  [ctrl]    UsersController#show started
  12:00:01.010  [sql]     SELECT "users".* FROM "users" WHERE id = 123  (0.2ms, 0 rows)
  12:00:01.012  [log]     WARN: User 123 not found
  12:00:01.015  [raise]   ActiveRecord::RecordNotFound at user.rb:15
  12:00:01.016  [rescue]  Rescued at users_controller.rb:38  <- SWALLOWED!
  12:00:01.018  [raise]   NoMethodError at users_controller.rb:42

System Health:
  Memory: 412 MB RSS | GC: 7 major, 35 minor | heap_free: 132,000
  DB Pool: 3/15 busy | 0 waiting | 0 dead
  Puma: 2/5 threads busy | backlog: 0

Environment:
  Ruby 3.3.0 | Rails 7.1.3 | Server: web-1 (PID 12345)
  User: Current.user = User#1 (admin@example.com)
  Request: POST /users/123 (18ms, db: 0.5ms)
```

### K. Local Variable Capture at Raise Point (TracePoint :raise) — DONE (v0.4.0)
- **What:** Enable `TracePoint.new(:raise)` to capture `tp.binding.local_variables` at the exact moment an exception is raised. Store on the exception object as inspected strings (never hold Binding references). Display on error detail page
- **Why:** The single most impactful debugging feature. Sentry is the **only** SaaS offering this — they shipped it in production ([PR #1580](https://github.com/getsentry/sentry-ruby/pull/1580), [PR #1589](https://github.com/getsentry/sentry-ruby/pull/1589)) and measured 3.53x slowdown on exception raising — but since exceptions are rare, real-world impact was "not observable" after a week of production testing. **Faultline also ships this** (their v0.1.0 has it on by default)
- **Implementation:**
  - Opt-in: `config.capture_local_variables = false` (default off, like Sentry)
  - **Two modes (learned from Faultline):**
    - **Efficient mode (default):** Single `:raise` TracePoint only (Sentry pattern). Captures locals at raise point. Misses app-code context when exceptions originate in gems
    - **Detailed mode (opt-in):** Dual `:line` + `:raise` TracePoint (Faultline pattern). `:line` tracks last app-code binding on every line. When `:raise` fires in gem code (e.g., `ActiveRecord::RecordNotFound`), falls back to the last app binding. Shows variables from the user's code that *triggered* the error, not gem internals. Higher overhead but more useful context
  - Filter to app code: `next unless tp.path&.start_with?(Rails.root.to_s)`
  - Skip system exceptions: `SystemExit`, `SignalException`, `Interrupt`
  - Skip re-raises: check `instance_variable_defined?(:@_red_locals)` (Sentry pattern)
  - Extract immediately, truncate to 200 chars, never store Binding (prevents GC leaks)
  - **Critical**: Use `Rails.application.config.filter_parameters` to scrub sensitive values
  - **Variable serializer (learned from Faultline):** Implement circular reference detection (thread-local `Set` of `object_id`s), depth limit (4), array limit (20), hash limit (30), auto-filter sensitive variable *names* (password, secret, token, api_key, etc.)
- **Effort:** 2-3 days
- **Impact:** Differentiation +++ (game-changing for debugging)

### L. Exception Cause Chain Analysis (Root Cause Detection) — DONE
- **What:** Walk `Exception#cause` chain (Ruby 2.1+) to find root cause. Display as collapsible chain on error page. Auto-label: "Surface error: ActionView::Template::Error → Root cause: PG::ConnectionBad (3 levels deep)"
- **Why:** Developers fix the surface error without seeing the root cause. The chain reveals hidden issues. **Zero overhead** — just walking object references, no TracePoint needed
- **Implementation:** Walk `exception.cause` with max depth 10. If TracePoint locals were captured, include locals at each cause level. Add `cause_chain` JSONB column
- **Effort:** 1 day (half day without UI)
- **Impact:** Debugging value ++ (zero overhead, high value)
- **Implemented:** `CauseChainExtractor` service walks cause chain (max depth 5, circular detection), stored as JSON in `exception_cause` column

### M. Instance Variable Capture on `self` — DONE (v0.4.0)
- **What:** At raise point, capture `tp.self.instance_variables` with safe truncation. Show: "The controller had `@user = User#42`, `@order = nil`"
- **Why:** Combined with locals, gives complete object state. Like `better_errors` in development, but production-safe
- **Implementation:** Same TracePoint as K (no additional overhead). Filter sensitive names (`@password`, `@token`, `@secret`). Truncate each value to 200 chars. Configurable via `config.capture_instance_variables = false`
- **Effort:** Half day (additive to K)
- **Impact:** Debugging value ++

### N. Swallowed Exception Detection (TracePoint :rescue, Ruby 3.3+) — DONE (v0.4.0)
- **What:** Subscribe to `:rescue` TracePoint to track silently rescued exceptions. Build a "Swallowed Exceptions" dashboard showing exceptions raised frequently but never reaching the error handler
- **Why:** **Only Datadog's paid APM detects rescued exceptions** (dd-trace-rb ≥ 2.16, Ruby 3.3+, needs an active span) and it keeps no raise-vs-rescue aggregate; no free or self-hosted tracker does it at all. Silent `rescue => e; nil; end` hides real problems. Example output: "NoMethodError raised 500/hr, 497 silently rescued at `payment_processor.rb:89`"
- **Implementation:**
  - `TracePoint.new(:rescue)` stores rescue location on exception via `@_red_rescues` instance variable
  - Compare raise vs rescue counts per exception class per location
  - Aggregate hourly, show on dedicated dashboard tab
  - Requires Ruby 3.3+ (version gate with `RUBY_VERSION >= "3.3"`)
  - Note: Ruby uses `tp.raised_exception` (not `tp.rescued_exception`) for both events
- **Effort:** 2-3 days (including dashboard UI)
- **Impact:** Novel +++ (the per-location aggregate is unique; detection itself is shared with Datadog)

### O. Process Crash Capture (at_exit hook) — DONE (v0.4.0)
- **What:** Register `at_exit` hook to capture fatal exception (`$!`), GC state, thread state. Write to disk synchronously (DB may be unavailable during crash). Import on next boot
- **Why:** Last safety net for process-killing errors. Does NOT run on `exit!` or `SIGKILL`
- **Implementation:** `at_exit { capture_crash($!) if $! && !($!.is_a?(SystemExit) && $!.success?) }`
- **Effort:** Half day
- **Impact:** Reliability ++

### P. On-Demand Diagnostic Dump — DONE (v0.4.0)
- **What:** A dashboard button (`POST /errors/create_diagnostic_dump`) or `rake rails_error_dashboard:diagnostic_dump` generates a full diagnostic snapshot (threads, GC, memory, pools, breadcrumbs) into the `diagnostic_dumps` table. Zero overhead until triggered. No `Signal.trap` — host-app safety rule #9
- **Why:** Standard Unix practice (Puma, Sidekiq, Unicorn all do this). Operators send `kill -USR1 <pid>` during incidents
- **Implementation:** `DiagnosticDumpGenerator` composes the system-health snapshot, `Thread.list` (names and status only), `GC.stat` and `ObjectSpace.count_objects`; the dashboard lists and displays dumps
- **Effort:** Half day
- **Impact:** Operational value ++

### Q. Method Complexity Analysis at Error Point — ICEBOX
- **What:** Use `RubyVM::InstructionSequence.of(method).disasm` to report complexity of the failing method (instruction count, branch count, call count). MRI-only
- **Why:** Complex methods cluster errors. Surfacing complexity helps prioritize refactoring
- **Effort:** 1 day
- **Impact:** Unique + (niche)
- **Status:** Moved to ICEBOX — niche feature, will revisit when there's user demand

### R. Rack Attack Event Tracking — DONE (v0.4.0)
- **What:** Subscribe to `throttle.rack_attack` and `blocklist.rack_attack` instrumentation events. Show throttled/blocked requests alongside errors on a dedicated panel. Correlate rate-limit events with error spikes
- **Why:** Rate-limited users often trigger errors immediately after. Seeing "429 throttled 50 times then 500 errors spiked" reveals causation. Rack Attack already emits AS::Notifications events — zero integration cost
- **Implementation:** `ActiveSupport::Notifications.subscribe("throttle.rack_attack")`, guard with `defined?(Rack::Attack)`, store as breadcrumbs or dedicated counter
- **Effort:** Half day
- **Impact:** Operational + (useful if Rack Attack is installed)
- **Reworked three times since.** v0.8.3 (#143) made events persist independently of error capture — they were previously lost unless an error happened to fire. v0.8.4 (#150) surfaced a missing `rack-attack` gem instead of failing silently. **v0.10.0 (#177, shipped 2026-08-25)** fixes the remaining three defects found via issue [#170](https://github.com/AnjanJ/rails_error_dashboard/issues/170): `track` events never set a discriminator (so "Unique IPs" always read 0 next to a real count), counts were silently lost on LRU eviction, and there was no flush on shutdown. It also adds AI-agent classification from the User-Agent header

### S. ActionCable Connection Monitoring -- DONE (v0.5.0)
- **What:** Track WebSocket connection counts, channel actions, transmissions, subscription confirmations/rejections. Surface ActionCable health alongside errors
- **Why:** WebSocket connection exhaustion causes cascading failures in apps with real-time features. No error tracker surfaces this data
- **Implementation:** `ActionCableSubscriber` subscribes to 4 AS::Notifications events as breadcrumbs. `SystemHealthSnapshot` captures live connection count + adapter. Dashboard page at `/errors/actioncable_health_summary`
- **Config:** `enable_actioncable_tracking = true` (requires `enable_breadcrumbs = true`)
- **Shipped:** v0.5.0 (March 24, 2026)

### T. Zeitwerk Loading Error Capture — DONE
- **Status (2026-10-10):** Shipped as part of crash capture rather than as a new flag. The at_exit hook moved from `config.after_initialize` (which runs after `:eager_load!` and was never reached by a boot crash) to an engine initializer that runs after the host's initializers and before eager loading. A crash while `Rails.application.initialized?` is false is marked `phase: "boot"`, a `Zeitwerk::NameError`'s file and constant are parsed out, and the import lands on `platform: "boot_crash"` through find-or-increment (which also fixed a unique-index collision on the second identical crash). The Boot Errors page under Diagnostics lists them; `Zeitwerk::NameError` classifies as critical. Proven by a chaos step that injects a misnamed model, boots, and asserts the row
- **What:** Capture `Zeitwerk::NameError` events during `eager_load!` — when a file doesn't define the expected constant. Surface on a "Boot Errors" panel
- **Why:** Autoloading errors are silent in development (lazy loading) but crash in production (eager loading). Catching them at boot and surfacing them prevents deploy surprises
- **Implementation:** Guard with `defined?(Zeitwerk)`, register callback via `Rails.autoloaders.main.on_load` or rescue `Zeitwerk::NameError`
- **Effort:** Half day
- **Impact:** Reliability + (prevents deploy surprises)

### U. ActiveStorage Service Health — DONE
- **Status (2026-10-10):** The breadcrumb-based page shipped in v0.5 (`Queries::ActiveStorageSummary`). The live reachability probe (`Services::ActiveStorageProbe`: one `exist?` for a never-stored key against `ActiveStorage::Blob.service`) now opens that page and is the `active_storage` check of `GET /health`, where an unreachable service degrades the answer rather than taking it down. Skipped on hosts without storage configured
- **What:** Check storage service reachability (`ActiveStorage::Blob.service.exist?` with a known key) and capture blob stats. Surface storage health on the system health panel
- **Why:** Storage service failures (S3 outage, disk full, permission issues) cause errors that are hard to diagnose without service health context
- **Implementation:** Guard with `defined?(ActiveStorage)`, read service config, attempt lightweight health check. Add to diagnostic dump
- **Effort:** Half day
- **Impact:** Operational + (useful for apps with file uploads)

### V. Production Code Path Coverage — DONE (v0.5.11)
- **What:** Use Ruby's `Coverage.setup(oneshot_lines: true)` (near-zero ongoing overhead) combined with `Coverage.suspend/resume` (Ruby 3.2+) to track which code paths were executed before an error occurred. Show "executed lines" overlay on source view
- **Why:** Knowing exactly which lines ran before a crash narrows debugging scope dramatically. `oneshot_lines` mode fires each line callback only once, making it practical for production
- **Implementation:** Enable in diagnostic mode only. Suspend/resume around error capture. Store as compact bitset per file. **Caveat:** Coverage is process-global (not thread-local), so results may blend in multi-threaded Puma. Best for diagnostic/single-threaded use
- **Effort:** 2-3 days
- **Impact:** Debugging ++ (no error tracker integrates production coverage; Coverband does it standalone, with persistence)
- **Implemented:** Diagnostic mode — `CoverageTracker` service wraps Ruby Coverage API. Enable/disable via dashboard button on error detail page. Source code viewer overlays green checkmarks (executed) / gray dots (not executed). Zero overhead when off. SimpleCov-compatible. No migration (live in-memory `Coverage.peek_result`). 19 service specs + 7 request specs

### W. YJIT Runtime Stats — DONE (v0.4.0)
- **What:** Capture `RubyVM::YJIT.runtime_stats` (Ruby 3.1+) at error time — JIT code region size, compilation count, cache invalidations. Surface on system health panel
- **Why:** YJIT invalidations can cause sudden performance degradation that correlates with error spikes. Seeing "YJIT invalidation count jumped 10x" alongside errors reveals JIT-related regressions
- **Implementation:** Guard with `defined?(RubyVM::YJIT) && RubyVM::YJIT.enabled?`, read `runtime_stats`. Add to system health snapshot and diagnostic dump
- **Effort:** Half day
- **Impact:** Operational + (useful for YJIT-enabled apps)

### X. RubyVM Cache Health — DONE (v0.4.0)
- **What:** Capture `RubyVM.stat` — `global_method_state`, `global_constant_state`, `class_serial`. Detect rapidly incrementing counters that indicate hot-path monkey-patching invalidating all method/constant caches
- **Why:** Method cache invalidation is a subtle performance killer. If `global_method_state` jumps rapidly, something is redefining methods in a hot path — this causes all cached method lookups to be re-resolved
- **Implementation:** Read `RubyVM.stat` in the system health snapshot (shipped). Delta tracking between captures is **not** implemented
- **Effort:** Half day
- **Impact:** Debugging + (niche but diagnostic)

### Z. Performance Monitoring (Request Timing and SQL Analysis) — MAYBE (future, not committed)
- **Status:** A possible *future* direction, explicitly **not** a near-term commitment. Gated behind a deliberate priority: we want to be unambiguously best-in-class at what we already do — error tracking and runtime monitoring (system / job / database / cache health) — **before** we consider broadening into a new category. APM is a different product with a much higher bar (sampling, aggregation, percentile storage at scale). We will only revisit this once the core experience is excellent and there is clear user demand. Depth before breadth.
- **What (if pursued):** Lightweight request performance tracking using `ActiveSupport::Notifications`. Subscribe to `process_action.action_controller` for total request time, view time, and DB time. Subscribe to `sql.active_record` for query counts and slow-query detection. A "Performance" page could show slowest endpoints, request-duration percentiles (p50/p95/p99), slow query patterns, and throughput over time
- **Why it's plausible:** We already subscribe to `ActiveSupport::Notifications` for breadcrumbs (SQL, controller, cache events), so the instrumentation surface largely exists. The natural correlation would be linking performance data to errors that occur inside slow requests — a debugging angle, not standalone APM
- **Why it's deliberately deferred:** Shipping shallow APM invites comparison to mature tools and dilutes our core strength. Our real edge is *depth of debugging context from inside the process* (locals, cause chains, breadcrumbs, swallowed-exception detection, health panels) — that advantage compounds the further we push it, and APM doesn't draw on it. If we ever build this, it must be excellent and Redis-free, with a strict host-app-safety budget (opt-in, sampled, async, ring-buffer pattern, never blocks the request), not a checkbox
- **Effort / Impact:** Not estimated — out of scope until core excellence is achieved

### AA. Dashboard Internationalization — DONE (v0.9.0)
- **Status:** Shipped 2026-08-24 in v0.9.0. All 7 phases of `tasks/i18n-sprint-plan.md` are complete and merged (#155)
- **What shipped:** A private I18n backend isolated from the host app, request-scoped locale state, the `red_t` helper family, plural/relative-time/date-format helpers, a dynamic `<html lang>`, the full ~1,500-key extraction across views, inline JS, mailers and notification payloads, a JS translation payload, a session-persisted language picker, and `bin/i18n-check` to verify locale files mechanically. **Eleven locales ship** — `en` (source) plus `de`, `es`, `fr`, `pt-BR`, `ja`, `ru`, `uk`, `pl`, `it` and `zh-CN`
- **Translation quality is explicitly unreviewed outside French.** Every non-English locale shipped machine-translated, because the maintainer reads only English; French has since been reviewed by a native speaker (v0.11.5, #201, closing #158), leaving nine of the ten unreviewed. `bin/i18n-check` enforces what a script can verify — key parity, interpolation variables, CLDR plural categories — and the English fallback means a wrong translation degrades to English rather than a broken page. Wording, register and idiom are labelled unreviewed rather than pretended away
- **Open follow-up:** issues [#156–#165](https://github.com/AnjanJ/rails_error_dashboard/issues/156) — one per locale, tagged `good first issue` / `translation:needs-review`, inviting native speakers to correct wording. #158 (French) is closed, reviewed in v0.11.5 via #201; the remaining nine stay open by design; they are the contribution path, not a backlog
- **That path has already paid for itself.** The first reviewer to take one up (@gmarziou, French, #158) reported not a wording problem but two real bugs: chart date axes rendering in English in every locale, and inverted axis titles on the horizontal bar chart — plus a latent third (issue #178, fixed in #179, shipped in v0.10.0). Worth stating plainly, because `bin/i18n-check` could not have caught any of it: it verifies key structure, interpolation variables and plural categories, not what reaches a `<canvas>`. **A locale can pass every mechanical check and still render English on every chart.** When auditing i18n coverage, grep for `strftime` and `to_json` in views, not only for missing `red_t` calls — data serialized to JS is the blind spot
- **Two follow-up fixes landed after the release:** pagination rendering in the dashboard's own locale (v0.8.4, #152) and authenticating every dashboard controller rather than only `ErrorsController` (v0.9.0, #167)
- **Demand signal:** still no user request and zero i18n issues filed before the work started. It proceeded because the foundation made it incremental, not because demand appeared
- **Effort (actual):** foundation 2-3 days · extraction + tooling ~14 days · locales ~4 days · verification and release ~2 days
- **Impact:** Reach ++ (adoption in non-English-speaking teams)

### Y. Lazy Backtrace via Thread.each_caller_location (Ruby 3.2+) — DONE (as far as it applies)
- **Status (2026-10-10):** Re-verified against the code: `LocalVariableCapturer` and `SwallowedExceptionTracker` never walk the stack — both read `tp.path`/`tp.lineno` straight off the TracePoint, and `ErrorHashGenerator` reads `exception.backtrace_locations`, which Ruby has already materialised at raise time. The one real stack walk in the gem was `MissingTranslationTracker#host_call_site` (added with 0.15.0's missing-translation tracking); it now uses `Thread.each_caller_location` with an early return, so a new key costs the frames down to the host's call site rather than a 40-element Location array. Nothing else to convert
- **What:** Use `Thread.each_caller_location` (Ruby 3.2+) as a more efficient alternative to `caller_locations`. Stops iterating after finding the first app-code frame instead of generating the full backtrace
- **Why:** `caller_locations` generates the entire call stack as an array. `Thread.each_caller_location` is lazy — it yields frames one by one and can stop early. For deep stacks (100+ frames), this reduces allocation and speeds up app-frame detection
- **Implementation:** Guard with Ruby version check. Use in `LocalVariableCapturer` and `SwallowedExceptionTracker` for faster app-frame filtering
- **Effort:** Half day
- **Impact:** Performance + (optimization, not user-facing)

### Performance Budget for Deep Introspection

All overhead numbers validated against Sentry's production benchmarks and Ruby documentation.

| Feature | Normal Operation | During Error | Production Safe? | Evidence |
|---------|-----------------|-------------|-----------------|----------|
| TracePoint :raise (locals) | ~0% | 3.53x on raise (~μs) | **Yes** | Sentry ships globally, tested 1 week+ in prod |
| TracePoint :rescue | ~0% | Same as :raise | **Yes** | Same frequency profile as :raise |
| Exception#cause chain | 0% | Negligible (pointer walk) | **Yes** | Pure Ruby, no allocation |
| Instance variables on self | 0% | <0.1ms with truncation | **Yes** | Read-only object inspection |
| System health snapshot | 0% | <1ms (all read-only APIs) | **Yes** | GC.stat, pool.stat are instant |
| Breadcrumbs (AS::Notifications) | <0.01ms/event | 0% (already collected) | **Yes** | Events already fired by Rails |
| CurrentAttributes capture | 0% | <0.1ms (thread-local read) | **Yes** | Read-only, per-thread |
| at_exit hook | 0% | N/A (process dying) | **Yes** | Standard Ruby pattern |
| Signal handler | 0% until triggered | ~100ms for snapshot | **Yes** | Standard Unix practice |
| RubyVM::InstructionSequence | 0% | ~1ms (read-only) | **Yes** | MRI only |
| Rack Attack event tracking | <0.01ms/event | 0% (already collected) | **Yes** | Events already fired by Rack Attack |
| ActionCable connection count | 0% | <0.1ms | **Yes** | Read-only connection list |
| YJIT runtime stats | 0% | <0.1ms | **Yes** | Read-only, Ruby 3.1+ |
| RubyVM.stat | 0% | <0.01ms | **Yes** | Read-only, instant |
| Coverage oneshot_lines | Near-zero after first fire | N/A (diagnostic mode) | **Conditional** | Process-global, not thread-safe |

**Total overhead for ALL always-on features during error**: < 2ms
**Total overhead for breadcrumb collection during normal requests**: < 0.1ms/request

---

## Tier 1 — High Impact, Builds Credibility (do these first)

### 1. JSON API — ICEBOX
- **What:** Add RESTful JSON endpoints for errors CRUD, stats, and applications
- **Why:** This is the #1 gap. Without an API, no external tool can integrate — no CI/CD checks ("fail deploy if error spike"), no custom dashboards, no mobile app, no Zapier/n8n webhooks. Every SaaS competitor has this. It also unblocks many features below
- **Community impact:** Enables an entire ecosystem of integrations. Developers who need programmatic access currently have zero options with self-hosted Rails gems
- **Effort:** 2-3 days
- **Status:** Moved to ICEBOX — will revisit when there's user demand

### 2. Breadcrumbs (Activity Trail Before Error)
- **What:** Capture the last N events (HTTP requests, SQL queries, cache operations, log entries, job enqueues) that happened before an error occurs. Display as a timeline on the error detail page
- **Why:** This is the single most-loved feature in Sentry and Honeybadger. It answers the question every developer asks: *"What happened right before this crashed?"* Rails makes this easy via `ActiveSupport::Notifications` — the instrumentation hooks already exist
- **Community impact:** Genuine differentiator vs. Solid Errors and Faultline, neither of which have breadcrumbs. The kind of feature that makes people tweet about a tool
- **Effort:** 2-3 days

### 3. Deploy/Release Tracking — DONE (v0.5.10)
- **What:** Add `config.current_release` (git SHA, version tag, or custom string). Track which release each error first appeared in. Show a "New in this release" badge. Add a releases timeline view
- **Why:** Rollbar and Bugsnag built their brands on this. Developers want to answer: *"Did this deploy introduce new errors?"* and *"Is this release stable?"* The gem already captures `git_sha` in error context — this is about surfacing it as a first-class concept
- **Community impact:** Release tracking is a top-3 feature request across all error tracking discussions. Self-hosted tools rarely have it
- **Effort:** 2 days
- **Implemented:** Dedicated `/errors/releases` page with `ReleaseTimeline` query. Per-release stats: total errors, unique types, "new in this release" count (error hashes first seen in that version), stability indicator (green/yellow/red based on error rate vs average), delta from previous release. Current release highlighted. Uses existing `app_version` and `git_sha` columns — no new migration. SQL aggregation (GROUP BY), column guards, rescue-wrapped. 29 query specs + 10 request specs

### 4. Notification Rules & Throttling — DONE
- **What:** Replace "all errors trigger all notifications" with configurable rules: alert on first occurrence only, alert when threshold exceeded (5+ in 5 min), alert by severity, per-error-type suppression, notification cooldown periods. Add per-error `last_notified_at` timestamp and configurable cooldown (default 5 min)
- **Why:** Alert fatigue is the #1 complaint about error tracking tools. Without throttling, a single bug in a hot endpoint generates hundreds of Slack messages. Every SaaS competitor has this. Faultline already ships with per-error cooldown, threshold alerts (10/50/100/500/1000), critical exception override, and environment gating
- **Community impact:** Separates "toy" from "production-ready" in most developers' minds
- **Effort:** 1-2 days
- **Implemented:** `NotificationThrottler` service — severity minimum filter, per-error cooldown (5 min default), threshold milestones (10/50/100/500/1000). In-memory Mutex-protected, fail-open, zero DB changes

### 4a. Auto-Reopen Resolved Errors on Recurrence — DONE
- **What:** When a new exception matches the fingerprint of a resolved error, auto-transition it back to `new` status instead of creating a duplicate record. Add `recently_reopened?` method. Include special "reopened" messaging in notifications
- **Why:** Currently `find_or_increment_by_hash` only searches `unresolved` errors, creating duplicate records when resolved errors recur. Faultline, Sentry, and Honeybadger all auto-reopen. This is the expected behavior for error tracking tools
- **Community impact:** Prevents duplicate error records, gives developers clear signal that a "fixed" bug is back
- **Learned from:** Faultline comparison (their `ErrorGroup.find_or_create_from_exception` searches all statuses)
- **Effort:** Half day
- **Implemented:** `FindOrIncrementError` searches unresolved → resolved/wont_fix → create new. Preserves full history, sends reopen notifications, dispatches `:on_error_reopened` plugin event

### 4b. Flexible Authentication (Devise/Warden/Custom Lambda) — DONE
- **What:** Add `config.authenticate_with` lambda support alongside existing HTTP Basic auth. Execute via `instance_exec` for controller context access. Keep HTTP Basic as default for backward compatibility
- **Why:** HTTP Basic Auth with a single shared password doesn't work for real teams. Faultline's lambda-based auth supports Devise, Warden, and fully custom auth with zero hard dependencies
- **Community impact:** Unblocks adoption for any app using Devise (majority of Rails apps)
- **Learned from:** Faultline's `authenticate_with = ->(request) { ... }` pattern via `instance_exec`
- **Effort:** 1 day
- **Implemented:** `config.authenticate_with` lambda runs in controller context via `instance_exec`. Returns truthy to allow access, falsy for 403 Forbidden. Falls back to HTTP Basic Auth when nil

### 4c. Custom Fingerprint Lambda — DONE
- **What:** Add `config.custom_fingerprint = ->(exception, context) { ... }` that returns a hash merged into the fingerprint components. Allow users to customize error grouping without modifying gem internals
- **Why:** Faultline ships this. Power users need control over grouping — e.g., group by tenant, or ignore line numbers for certain error types
- **Learned from:** Faultline comparison
- **Effort:** Half day
- **Implemented:** `config.custom_fingerprint` lambda receives `(exception, context)`, returns String used as fingerprint. Validated in `validate!`

### 5. Data Retention & Cleanup — DONE
- **What:** Configurable retention policies — auto-delete errors after N days via background job. Batch deletion (`in_batches(of: 1000).delete_all`) to prevent table locks. Rake task for manual cleanup. Verify task integration
- **Why:** `retention_days` defaults to 90 days. In production, the error_logs table would grow unbounded without enforcement. Self-hosted tools must handle their own data lifecycle. GlitchTip uses the same pattern (`GLITCHTIP_MAX_EVENT_LIFE_DAYS`)
- **Community impact:** Every production deployment will eventually hit this. Having it from day one signals maturity
- **Effort:** 1 day
- **Implemented:** `RetentionCleanupJob` with batch deletion (dependents pre-deleted, then errors in 1000-record batches). Default 90-day retention. `rails rails_error_dashboard:retention_cleanup` rake task with confirmation prompt. Verify task checks retention policy. Scheduling guidance in initializer template

### 5a. BRIN Index + Functional Index for Time-Series Queries (PostgreSQL) — DONE
- **What:** Add conditional migration that uses BRIN index on `occurred_at` for PostgreSQL (72KB vs 676MB for B-tree, near-identical time-range query performance). Add functional index on `date_trunc('day', occurred_at)` to speed up Groupdate queries by up to 70x
- **Why:** Error logs are insert-heavy, naturally time-ordered data — the exact use case BRIN indexes are designed for. Our DashboardStats makes 7+ COUNT queries per page load; AnalyticsStats does `group_by_day` over 30 days. These indexes make both instant. Zero runtime dependency, just smarter indexing
- **Community impact:** Dashboard stays responsive at 100K+ rows without any user configuration
- **Learned from:** Time-series database research (working doc, not committed)
- **Effort:** Half day
- **Implemented:** Migration adds BRIN index on `occurred_at` + functional index for Groupdate (PostgreSQL only, graceful SQLite fallback)

---

## Tier 2 — Competitive Parity Features (close the gap with SaaS)

### 6. User Impact Scoring — DONE (v0.5.11)
- **What:** Surface "this error affected 847 unique users in the last 24 hours" prominently. Rank errors by user impact, not just occurrence count. Show affected user trend over time
- **Why:** The gem already captures `user_id` with errors — this is about aggregating and surfacing it. Sentry and Honeybadger both highlight user impact as a key prioritization metric. An error hitting 1 user 1000 times is very different from an error hitting 1000 users once each
- **Community impact:** Helps teams prioritize what to fix first. Directly translates to business value
- **Effort:** 1 day

### 7. Smarter Error Grouping Controls
- **What:** Allow custom fingerprinting rules (user-provided lambda/proc for grouping). Add a "merge errors" UI action. Add a "split error" action for over-grouped errors. Show grouping confidence score
- **Why:** Error grouping is either too aggressive (lumps unrelated errors) or too loose (same error appears as 50 entries). Sentry lets users define custom fingerprints. The gem's current SHA256 hash approach is good but not user-tunable
- **Community impact:** Power users care deeply about this. Frequent source of complaints with every error tracker
- **Effort:** 2-3 days

### 7a. Telegram Notifications — DONE (v0.15.0)
- **Shipped:** `config.enable_telegram_notifications`, `telegram_bot_token`, `telegram_chat_id` (and `telegram_api_base_url` for a self-hosted Bot API server). `TelegramErrorNotificationJob` posts one HTML-formatted `sendMessage` per error through `Services::TelegramDelivery`, which also carries storm, burst-summary and baseline alerts and redacts the token from every log line. HTML parse mode rather than MarkdownV2: MarkdownV2 reserves eighteen characters and one unescaped `_` in a class name fails the whole message. `--telegram` on the installer, Settings page group, 11 locales, NOTIFICATIONS and CONFIGURATION guides.
- **What:** Add Telegram Bot API integration for error notifications. Configure with `config.enable_telegram_notifications = true` and `config.telegram_bot_token` / `config.telegram_chat_id`. Send formatted error alerts to Telegram channels or groups
- **Why:** Faultline has Telegram and we don't. Telegram is the dominant messaging platform in Eastern Europe, CIS countries, and parts of Asia. Adding it closes a competitive gap and opens the gem to a large developer community
- **Implementation:** `TelegramErrorNotificationJob` using the Telegram Bot API (`https://api.telegram.org/bot<token>/sendMessage`). No gem dependency needed, just HTTP POST via `Net::HTTP` (already in stdlib). Format with Markdown, include error type, message, URL, and severity badge
- **Effort:** Half day
- **Impact:** Adoption ++ (closes gap with faultline, reaches new developer communities)

### 8. GitHub/GitLab Issue Creation — DONE (v0.5.8, extended v0.8.1)
- **What:** One-click "Create GitHub Issue" from the error detail page. Pre-fill with error details, backtrace, context. Link back to the error in the dashboard. Track issue status
- **Why:** Faultline (a direct competitor) already has this and it's likely contributing to their faster star growth (64 vs 28). This bridges the gap between "I see the error" and "I'm working on it"
- **Community impact:** Most-requested integration across all error tracking tools. Natural next step after "see error -> assign error"
- **Effort:** 1-2 days
- **Implemented:** Four providers — GitHub, GitLab and Codeberg in v0.5.8, Linear added in v0.8.1 (#133). Manual creation, auto-create, lifecycle sync and inbound webhooks

### 9. Environment/Stage Awareness — DONE (v0.11.0)
- **What:** Track which environment errors come from (development/staging/production). Filter by environment. Show environment badge on errors. Separate notification rules per environment
- **Why:** Currently there's no concept of environment — all errors are treated equally. In practice, a staging error is very different from a production error. Every SaaS competitor separates these
- **Community impact:** Any team with staging + production environments needs this
- **Effort:** 1 day
- **Implemented (#187, 2026-08-26):** every error records its environment — a free-form name defaulting to `Rails.env`, overridable with `config.environment` / `ERROR_DASHBOARD_ENVIRONMENT`, never an enum (the v0.9.1 advisory was a check that knew one environment name). Index filter + chip, row and sidebar badges, an Errors-by-Environment chart, all shown only when more than one environment exists. **Environment is a match dimension in dedup, not a fingerprint input**: the same error in staging and production is two rows with independent status, hashes are unchanged, and rows captured before the column existed are adopted by their next occurrence (`rails_error_dashboard:backfill_environments` for history). `config.notification_environments` is one allowlist checked at the notification choke point plus storm and baseline alerts; every payload names the environment and the email subject becomes `[App · env] …`. Spec and three decision records in `.shipkit/specs/_shipped/environment-awareness/`. This feature existed in v0.1.x and was removed wholesale in `a69e77b` — the roadmap should not lose it a second time

### 10. Reduce Runtime Dependencies — DONE
- **What:** Make `turbo-rails`, `browser`, `httparty`, and `chartkick` optional. Core gem should only require `pagy` and `groupdate`. Load optional features only if the dependency is available
- **Why:** 8 runtime dependencies (Rails included) is a red flag for production Rails apps. Solid Errors has zero extra dependencies. Every unnecessary dependency is a potential version conflict, security surface, and bundle bloat
- **Community impact:** Dependency count is one of the first things experienced Rails developers check before adding a gem. Reducing from 8 to 4 required deps (3 beyond Rails) significantly lowers the adoption barrier
- **Effort:** 1 day
- **Implemented:** Reduced from 8 runtime dependencies to 4 (352c936): rails, pagy, groupdate and concurrent-ruby. browser, httparty, chartkick, turbo-rails are optional with graceful degradation

---

## Tier 3 — Polish & Production Hardness

### 11. RBAC (Role-Based Access Control)
- **What:** Add roles: admin (full access), developer (resolve/comment/assign), viewer (read-only). Support multiple credential sets. Build on top of the flexible auth system added in v0.2 (item 4b)
- **Why:** The v0.2 flexible auth (Devise/Warden/lambda) handles authentication and basic authorization. RBAC adds granular permission levels on top. Currently all authenticated users have full delete/resolve/modify access
- **Community impact:** Required for any team larger than a solo developer. Blocker for enterprise adoption
- **Note:** Basic auth flexibility (Devise/Warden/custom lambda) was accelerated to v0.2 based on Faultline comparison
- **Effort:** 2-3 days

### 12. Audit Logging
- **What:** Track who resolved, deleted, assigned, or commented on errors. Show audit trail on each error
- **Why:** In a team environment, accountability matters. When an error is re-opened, you need to know who resolved it and when
- **Community impact:** Standard expectation for any production tool that modifies state
- **Effort:** 1 day

### 13. Scheduled Digests — DONE (v0.5.11)
- **What:** Daily/weekly email digest summarizing: new errors, top errors by impact, resolution rate, MTTR trends. Configurable schedule and recipients
- **Why:** Not everyone lives in the dashboard. A morning email saying "12 new errors yesterday, 3 critical, MTTR improved 20%" keeps the team informed without context-switching
- **Community impact:** Low-effort, high-visibility feature that makes the gem feel "enterprise-ready"
- **Effort:** 1-2 days

### 14. Health Check Endpoint — DONE
- **What:** Add `/error_dashboard/health` that returns JSON with: database connectivity, error count, last error timestamp, queue status
- **Status:** Shipped. `GET /health` under the engine mount (authenticated like every dashboard route) reports the error database (`SELECT 1` on `ErrorLogsRecord`'s pool, so a separate database is probed, plus table presence), last capture time and last-24h count, the Active Job adapter and Solid Queue config problems, the storm breaker state and the gem version. 503 when the error database is down, 200 with `status: degraded` for a storm or a queue misconfiguration. `Queries::HealthStatus`; documented in docs/API_REFERENCE.md
- **Why:** "Who watches the watchmen?" If the error dashboard itself is broken, you need to know
- **Community impact:** Small feature, big signal of production maturity
- **Effort:** Half day

### 15. Performance Fixes
- **What:** Fix the N+1 query in `top_errors_by_impact` (calls `ErrorLog.find()` in a loop). Batch user email lookups in analytics. Add database partitioning guidance for large tables
- **Why:** The dashboard will get slow at scale. The N+1 in the main dashboard stats query is the most critical
- **Community impact:** Performance issues are discovered at the worst time (when you have lots of errors to look at)
- **Effort:** 1 day

---

## Tier 4 — Differentiators (stand out from the crowd)

### 15a. Ruby 4.0 in the CI test matrix — DONE
- **Status (2026-10-10):** `.github/workflows/test.yml` runs Ruby 3.2, 3.3, 3.4 and 4.0 against Rails 7.0–8.1; every pair is green, no `exclude:` needed. The one blocker was `rdoc` (no longer a default gem on 4.0; the gemspec-description spec needs it), now in the dev bundle. The README caveat is gone
- **What:** `.github/workflows/test.yml` runs Ruby 3.2, 3.3 and 3.4 against Rails 7.0–8.1 (re-checked 2026-09-25: the matrix is still `['3.2', '3.3', '3.4']`). Add Ruby 4.0 (and future 4.x) so every version the README and gemspec claim ("Ruby 3.2–4.0") is exercised in CI rather than only on the maintainer's machine
- **Why:** The README beta note currently has to say "CI runs Ruby 3.2–3.4; Ruby 4.0 is verified by the maintainer" — an honest caveat, but one that should not need to exist. Known blockers to check first: `ostruct` is no longer a default gem on 4.0 and sqlite3 2.8.1 does not compile on macOS (see CLAUDE.md gotchas); the Linux runner may not hit the second
- **Effort:** Half a day
- **Impact:** Credibility ++ — found 2026-08-27 while verifying README compatibility claims

### 16. AI-Powered Error Summaries — DONE as AI Help (v0.8.1)
- **Implemented (0.8.1, #123):** AI Help, an opt-in drawer on the error page that sends the error, filtered, to the user's own OpenAI or Anthropic key and streams the answer back. It answers a question about the error rather than writing a summary up front. See [AI Help](docs/FEATURES.md#ai-help--ask-an-llm-about-the-current-error)
- **What:** Optional integration with OpenAI/Anthropic API to generate plain-English summaries of errors: "This NoMethodError on line 42 of users_controller.rb is likely caused by a nil user object when the session expires"
- **Why:** Sentry launched "Seer" for AI-assisted grouping and it's their most talked-about feature. For a self-hosted gem, even a simple "summarize this error" button using the user's own API key would be genuinely useful and highly shareable
- **Community impact:** Would generate significant buzz. "Self-hosted error tracking with AI summaries" is a headline that writes itself
- **Effort:** 2-3 days

### 17. Error Replay (Request Reproduction) — DONE
- **What:** Capture enough request context (method, path, headers, params, body) to generate a reproducible curl command or RSpec request spec. One-click "Copy as curl" or "Copy as test"
- **Why:** The hardest part of fixing an error is reproducing it. If the dashboard can hand you a ready-to-run curl command, that's a massive time-saver. Sentry offers a curl view; no competitor generates a runnable test
- **Community impact:** The RSpec half is genuinely novel; curl is shared with Sentry
- **Effort:** 2 days
- **Status:** Fully implemented — `CurlGenerator` + `RspecGenerator` services with copy-to-clipboard buttons on error detail page

### 18. Inline Error Resolution (Fix Suggestions)
- **What:** For common error patterns (nil method calls, missing keys, type mismatches), show a suggested fix with the relevant code snippet
- **Why:** Goes beyond "here's the error" to "here's how to fix it." Could be done with pattern matching (no AI needed) for the top 20 error types
- **Community impact:** Turns the dashboard from a monitoring tool into a debugging assistant
- **Effort:** 2-3 days

### 19. Comparison Mode
- **What:** Compare two time periods side-by-side: "This week vs last week" — new errors, resolved errors, error rate change, MTTR change
- **Why:** Trend analysis is more actionable than point-in-time stats
- **Community impact:** Useful for sprint retros and weekly standups
- **Effort:** 1-2 days

### 20. Webhook Signature Verification (HMAC) — DONE
- **What:** Sign outbound webhook payloads with HMAC-SHA256 so receivers can verify authenticity
- **Status:** Shipped. `config.webhook_signing_secret` (ENV `WEBHOOK_SIGNING_SECRET`) adds `X-Error-Dashboard-Signature-256` (`sha256=HMAC(secret, "timestamp.body")`) and `X-Error-Dashboard-Timestamp` to every POST to `webhook_urls` — per-error, storm, burst-summary and baseline alerts alike. `Services::WebhookSigner.valid?` is the receiver-side check; docs/guides/NOTIFICATIONS.md has Ruby and Node examples
- **Why:** Without signatures, anyone who discovers the webhook URL can send fake error notifications. Standard practice for production webhooks
- **Community impact:** Security-conscious teams won't use unsigned webhooks
- **Effort:** Half day

---

## Tier 5 — Community & Growth (not code, but critical)

### 21. Submit to awesome-ruby — DONE (merged 2026-08-13)
- The [awesome-ruby](https://github.com/markets/awesome-ruby) list is the most-referenced curated list for Ruby gems
- Not being on it means most developers will never discover the gem
- **Single highest-leverage action for visibility**
- **Done.** The list requires 30K+ downloads; earlier revisions recorded us at ~11K and therefore ineligible. At 37,381 the bar was cleared, and [markets/awesome-ruby#1246](https://github.com/markets/awesome-ruby/pull/1246) **merged upstream on 2026-08-13**. This roadmap went on saying "not yet submitted" for eighteen days afterwards — verify a listing upstream before repeating a status line here

### 22. Submit to Ruby Toolbox — SUBMITTED, AWAITING MERGE
- Ruby Toolbox categorizes gems and shows comparative stats
- Being listed under "Exception Notification" alongside exception_notification, solid_errors, and airbrake would immediately surface the gem
- **Status:** [rubytoolbox/catalog#1033](https://github.com/rubytoolbox/catalog/pull/1033) is still open and unmerged as of 2026-09-25; its last activity was 2026-08-27. Nothing further to do on our side

### 23. Write a Launch Blog Post
- "Why I built a self-hosted error dashboard for Rails" on dev.to or Medium
- Include comparison table vs. Solid Errors vs. Sentry self-hosted
- Show screenshots, link to live demo
- This is how gems get their first 100 stars

### 24. Fix Default Credentials Warning — DONE (hardened in v0.9.1)
- Raise an error on startup if `dashboard_username` is still "gandalf" and `dashboard_password` is still "youshallnotpass" in production
- Users will ship with demo credentials — this is a security issue that will come up in every code review
- **Implemented, then found insufficient.** The original guard asked `Rails.env.production?`, which tests one literal string — an internet-facing app deployed as `staging`, `uat`, `demo`, `preprod` or `qa` booted fine on credentials this project publishes in its own README. Reported by [@rajnisht7](https://github.com/rajnisht7) as [GHSA-qhgm-3pxf-mvc6](https://github.com/AnjanJ/rails_error_dashboard/security/advisories/GHSA-qhgm-3pxf-mvc6) (high). v0.9.1 replaces the check with an **allowlist**: only `development` and `test` may run on built-in credentials; every other environment name — including ones that do not exist yet — is refused. This is a breaking boot-time change and is called out in the changelog
- **Loop closed:** the advisory now carries **CVE-2026-94549** (on the advisory since 2026-09-22), and the maintainer has notified the reporter

---

## Priority Matrix & Release Plan

### Where we actually are

Nine months, 721 commits, 94 published versions, currently **v0.14.0**. The version-by-version
table that used to live here had gone stale in a way that made it actively misleading — it still
targeted i18n at "v1.1+" months after it shipped in v0.9.0, and listed features at v0.5/v0.6 that
had been done since spring. It has been replaced by the shipped history below plus a short,
honest forward list.

### Shipped, by release

| Release | Date | Headline |
|---------|------|----------|
| v0.2–v0.3 | Dec 2025 – Feb 2026 | Capture, dedup, notifications, health panels, flexible auth, dependency reduction (9 → 2) |
| v0.4.0 | Mar 2026 | TracePoint era — local variables, instance variables, swallowed-exception detection, crash capture, diagnostic dump, Rack Attack, YJIT/RubyVM stats |
| v0.5.x | Mar – Apr 2026 | ActionCable monitoring, issue trackers (GitHub/GitLab/Codeberg), release tracking, user impact scoring, scheduled digests, production code-path coverage |
| v0.6.x | Apr – May 2026 | Stored-XSS fix ([GHSA-4rwp-83g9-78gv](https://github.com/AnjanJ/rails_error_dashboard/security/advisories/GHSA-4rwp-83g9-78gv)), hardening |
| v0.7.x | May – Jun 2026 | LLM observability — call breadcrumbs, tool-call tracking, per-model health page, LLM context in Copy-for-LLM |
| v0.8.0–v0.8.2 | Jun 2026 | Outbound OpenTelemetry export + self-instrumentation, Linear issue tracker, storm protection (circuit breaker + adaptive sampling) |
| v0.8.3–v0.8.4 | Jul – Aug 2026 | Rack Attack persistence independent of error capture, missing-gem diagnostics, pagination locale isolation |
| v0.9.0 | Aug 23 2026 | **Internationalization — eleven locales**, plus authenticating every dashboard controller |
| v0.9.1 | Aug 24 2026 | Default-credential allowlist ([GHSA-qhgm-3pxf-mvc6](https://github.com/AnjanJ/rails_error_dashboard/security/advisories/GHSA-qhgm-3pxf-mvc6)) |
| v0.10.0 | Aug 25 2026 | Rack::Attack `track` discriminator, count loss on eviction, shutdown flush, AI-agent classification (#177, closes #170); localized chart date axes and corrected horizontal bar chart axis titles (#179, closes #178) |
| v0.11.0 | Aug 26 2026 | **Environment awareness** (#187, item 9) — filter, badges, chart, per-environment notification allowlist, migration; plus the mobile sideways-scroll fix and offline system specs (#184) |
| v0.11.1 | Aug 27 2026 | Runtime snapshot, local/instance variables and breadcrumbs refreshed on every recurrence, not just the first (#190, item C2) |
| v0.11.2 | Aug 29 2026 | Rack::Attack buffered events drained at the end of each request, so one throttled request is visible without waiting for a second (#195) |
| v0.11.3 | Aug 29 2026 | GitHub Copilot classified as an AI agent; RubyGems description rendered as RDoc sections (#197) |
| v0.11.4 | Aug 30 2026 | Chart date axes repaired and reordered, and chart plural rules matched to the server (#199, closes #178) |
| v0.11.5 | Sep 7 2026 | French translation reviewed by a native speaker, @gmarziou (#201, issue #158) |
| v0.11.6 | Sep 7 2026 | 0.11.5 review findings — storm counts, redaction, row lock, async capture, release and baseline analytics (#204) |
| v0.11.7–v0.11.8 | Sep 8 2026 | PostgreSQL indexes fresh installs never got, and the search index PostgreSQL actually uses; CI rows on PostgreSQL and MySQL built from the migrations (#206, #209) |
| v0.11.9 | Sep 14 2026 | Active Job retry backoff that Rails 7.2+ accepts (#211, @BarnabeD); source links only for http(s) repository URLs (#214) |
| v0.12.0 | Sep 15 2026 | Nine correctness findings from an independent review of 0.11.9 — capture, event counting, storm accounting, group identity, redaction before enqueue; four migrations and a one-time fingerprint regrouping (#215) |
| v0.12.1 | Sep 16 2026 | Analytics page counts events, not groups (#218) |
| v0.13.0 | Sep 18 2026 | Deep-QA hardening of 0.12.1 (tracking issue #223) — capture of invalid bytes, sticky "won't fix", storm breaker, capture cost; advisory [GHSA-xmv7-mg68-3v2f](https://github.com/AnjanJ/rails_error_dashboard/security/advisories/GHSA-xmv7-mg68-3v2f); one migration |
| v0.14.0 | Sep 20 2026 | Evidence integrity — events counted in their own reporting window, storm counts in 15-minute buckets, bounded variable serialization, job breadcrumbs; three migrations |

Note the shape: the first three quarters were feature build-out (156 commits in March alone), the
last two months are hardening and correctness (37 commits and nine releases in August, with a
security advisory; 50 commits and nine more releases in September to date, with a second). That
shift is deliberate. Depth before breadth.

### Next up

| When | Item | State |
|------|------|-------|
| **Now** | 1.0.0-rc.2 | The 1.0 hardening sprint, tracked in #374, its spec in `.shipkit/specs/hardening-1-0-rc2/`. Twelve of its thirteen pull requests had merged by 2026-12-07 (#373–#388); the thirteenth closes its known gaps. Due 2026-12-11; anything late goes into an rc.3 by 2026-12-17 |
| **Next** | 1.0.0 | After about two quiet weeks on rc.2, by 2026-12-31. The public API and the overhead budgets freeze then (decision 0002, [docs/PUBLIC_API.md](docs/PUBLIC_API.md)) |
| **Demo** | Live demo tracks each gem release | On 1.0.0.pre.rc.1 (checked 2026-12-07). A workflow in the demo repo (`update-demo-release.yml` in `AnjanJ/rails_error_dashboard_demo_app`) moves it to each published version |
| **Waiting** | Ruby Toolbox listing | [rubytoolbox/catalog#1033](https://github.com/rubytoolbox/catalog/pull/1033) is open and unmerged (checked 2026-12-07). The awesome-ruby entry merged on 2026-08-13 ([markets/awesome-ruby#1246](https://github.com/markets/awesome-ruby/pull/1246)) |
| **Community-owned** | Native-speaker review of nine locales (#156, #157, #159–#165) | Open by design: the contribution path, not a backlog. French was reviewed first (#201, in v0.11.5) |

### Open, uncommitted

Nothing below is scheduled. These are the genuine remaining candidates, in rough order of appeal:

| Item | Effort | Impact | Note |
|------|--------|--------|------|
| Smarter grouping controls (7) | 2-3 days | Power users ++ | Custom fingerprint lambda done; merge/split UI is not |
| RBAC (11) | 2-3 days | Enterprise ++ | |
| Audit logging (12) | 1 day | Enterprise ++ | |
| Comparison mode (19) | 1-2 days | Analytics ++ | |
| Inline fix suggestions (18) | 2-3 days | DX ++ | |
| Full Context Error Report — unified view | 3-5 days | Flagship +++ | 1.1 (1.0 is a stability release, decision 0002) |
| PostgreSQL partitioning / TimescaleDB generator | 1-3 days | Scale ++ | |
| Rollup/summary tables | 1-2 days | Performance +++ | |

### Icebox

JSON API · method complexity analysis (Q) · performance monitoring / APM (Z) · GitHub App with
check runs · PR comments warning about errors · CODEOWNERS auto-assignment · bidirectional comment
sync. All deferred for want of demand, not feasibility — except (Z), which is deferred on
principle (see its entry above).

## Internal Audit Summary (Current Strengths & Weaknesses)

> Scores are the maintainer's own judgement, not a benchmark. The Testing, Community and
> Dependencies figures were re-verified on 2026-09-25; every other figure is as of 2026-08-25.

### What's Strong Today
- Error capture & deduplication (9/10) — SHA256 hashing, smart normalization, custom fingerprint, auto-reopen, cause chain
- Error context (9.5/10) — request (HTTP method, hostname, duration, params), job, platform, user (CurrentAttributes), git SHA, environment info, sensitive data filtering, local/instance variables (TracePoint), breadcrumbs, system health snapshot
- Configuration (9/10) — 127 options, sensible defaults, env var support, comprehensive validation, default-credential allowlist
- Error lifecycle (8.5/10) — 5 states, assignment, priority, snooze, mute/unmute, comments, batch ops, auto-reopen on recurrence
- Notifications (8.5/10) — 5 channels (Slack, Email, Discord, PagerDuty, Webhooks), severity filter, per-error cooldown, threshold milestones, mute suppression, plugin callbacks
- Analytics (8/10) — baseline alerts, similar errors, cascades, correlation, patterns
- Deep debugging (9/10) — local variable capture, instance variable capture, swallowed exception detection, process crash capture, diagnostic dump, Rack Attack tracking, ActionCable monitoring
- System health (9/10) — GC stats + context, process memory (RSS/peak/swap), file descriptors, system load, system memory, TCP connections, DB pool, Puma, job queue, RubyVM, YJIT
- Copy for LLM (9/10) — source code snippets, filtered variables omitted, conditional sections, signal-to-noise optimized for AI debugging
- LLM observability (9/10) — call breadcrumbs, tool-call tracking, per-model health page, OTel span ingestion
- OpenTelemetry (9/10) — inbound (spans → breadcrumbs) and outbound (gem operations → spans), plus self-instrumentation so users can verify the overhead budget themselves
- Storm protection (9/10) — circuit breaker + adaptive sampling for error floods (v0.8.2)
- Internationalization (7.5/10) — eleven locales, isolated private backend, mechanical verification via `bin/i18n-check`. Held back from higher only because nine of the eleven are machine-translated and unreviewed
- Search & filtering (8/10) — 11 filters, PostgreSQL full-text search, pagination
- Source code integration (8/10) — source reader, git blame, GitHub links
- Multi-tenancy (8/10) — per-app isolation, auto-detection, shared DB
- Deployment (8/10) — 3-step install, works with Thruster, API-only mode, MySQL + PostgreSQL + SQLite supported
- Dependencies (9/10) — only 3 required besides Rails (pagy, groupdate, concurrent-ruby), 4 optional with graceful degradation (browser, chartkick, httparty, turbo-rails)
- Testing (9.5/10) — 5,300+ RSpec examples across 315 spec files (5,338 in CI on 2026-09-25); a pre-release chaos suite that ran 1,483 assertions in production mode on 2026-09-25; CI runs Ruby 3.2–4.0 × Rails 7.0–8.1, PostgreSQL and MySQL rows built from the migrations, plus system, schema-parity, integration, upgrade-path and audit jobs (29 checks per pull request, all required)
- Community (growing) — 9 contributors, 121 merged PRs, 47,992 downloads, 92 stars

### What Needs Work
- API (3/10) — no JSON endpoints at all (ICEBOX)
- User management (7/10) — HTTP Basic Auth + custom lambda (Devise/Warden/session), no RBAC yet
- Integrations (8.5/10) — four issue trackers (GitHub/GitLab/Codeberg/Linear) with manual + auto-create + lifecycle sync + webhooks, and Telegram since v0.15.0 (7a), which closed the last channel gap vs Faultline
- Translation quality (unscored) — nine locales are machine-translated and unreviewed. Mechanically verified, honestly labelled, but a native speaker has reviewed only French (v0.11.5, #201). Issues #156–#165, less the closed #158, are the open invitation
- Performance monitoring (0/10) — no request timing or slow query tracking. Deferred on principle, not backlog (see Z)
- Dashboard performance (7.5/10) — no rollup tables, no partitioning guidance. BRIN + functional indexes added
- Environment awareness (9/10) — shipped in v0.11.0: first-class column, filter, badges, chart and a notification allowlist. What is left is per-channel routing (Slack everywhere, PagerDuty production-only), which today needs a callback lambda
- Community growth — awesome-ruby **merged 2026-08-13** ([markets/awesome-ruby#1246](https://github.com/markets/awesome-ruby/pull/1246)). Ruby Toolbox PR still open ([rubytoolbox/catalog#1033](https://github.com/rubytoolbox/catalog/pull/1033))

### Security Track Record
Six advisories published. One was reported by an outside researcher and five were found
internally; each was published on the same day as the release that fixed it:
- [GHSA-4rwp-83g9-78gv](https://github.com/AnjanJ/rails_error_dashboard/security/advisories/GHSA-4rwp-83g9-78gv) (2026-05-04, high) — stored XSS in `resolution_comment` rendering. Found by an internal security audit; patched in 0.6.4
- [GHSA-qhgm-3pxf-mvc6](https://github.com/AnjanJ/rails_error_dashboard/security/advisories/GHSA-qhgm-3pxf-mvc6) (2026-08-24, high) — default credentials accepted outside production. Reported by [@rajnisht7](https://github.com/rajnisht7); patched in 0.9.1; **CVE-2026-94549**
- [GHSA-xmv7-mg68-3v2f](https://github.com/AnjanJ/rails_error_dashboard/security/advisories/GHSA-xmv7-mg68-3v2f) (2026-09-18, medium) — stored XSS through a linked issue URL, and an unauthenticated 500 (instead of 401) on a malformed Basic auth header. Found by the maintainer during a deep QA pass over 0.12.1; patched in 0.13.0
- [GHSA-qh4g-qc9x-9f83](https://github.com/AnjanJ/rails_error_dashboard/security/advisories/GHSA-qh4g-qc9x-9f83) (2026-09-27, high) — the default-credentials guard could be bypassed by partial, blank or non-string credential settings. Found internally; patched in 0.14.2
- [GHSA-q7r3-w7p3-95h5](https://github.com/AnjanJ/rails_error_dashboard/security/advisories/GHSA-q7r3-w7p3-95h5) (2026-10-15, medium) — the source viewer and Copy for LLM could read non-source files named in a stored backtrace. Found internally; patched in 0.15.0
- [GHSA-6xp8-wxmw-c7hp](https://github.com/AnjanJ/rails_error_dashboard/security/advisories/GHSA-6xp8-wxmw-c7hp) (2026-10-22, low) — async logging instantiated a class named by a client-supplied error type. Found internally; patched in 0.16.2

Another hardening fix, authenticating every dashboard controller rather than only `ErrorsController`
(#167), shipped in v0.9.0 without an advisory — it was found internally before disclosure.
