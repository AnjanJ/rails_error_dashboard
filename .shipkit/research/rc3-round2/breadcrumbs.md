# Breadcrumbs: a trail holds the host's activity only (item 19, T130, REQ-121)

Base 5e1e4efa. Rails 8.1.4.1, Ruby 3.4.5, PostgreSQL and SQLite. MySQL and Rails 7.2/8.0 not run.
Probes: probe_spec.rb, page_spec.rb, edge_spec.rb, bench.rb; prototype: proto.rb (monkeypatches, no tracked file changed).

## Reproduced on 5e1e4efa (PostgreSQL)
| Case | Host did | On the trail | RED's |
|---|---|---|---|
| (a) user count, called directly | 1 SELECT | 5 | 4: BEGIN, SET LOCAL, COUNT, ROLLBACK |
| (a) pages user_impact and settings | the auth lambda's SELECT | 6 | 4 (plus the page's controller crumb) |
| (b) one Slack notification, Solid Queue 1.7.2, sync: 2nd error | 1 SELECT | 7 | 6 |
| (b2) one async capture, Solid Queue, no rack.response_finished | nothing after it | 6 | 6 |
| (c) NEW: Rails.cache is Solid Cache 1.0.10: 1st / 2nd error | 1 SELECT each | 3 / 2 | 2 / 1 |
| (d) NEW: RED's Slack job on :inline | nothing after it | 1 | 1 (job: RailsErrorDashboard::SlackErrorNotificationJob) |
| (e) RED's job enqueued from a notification callback | 3 | 9 | 6 |
| NEW: page database_health_summary | the auth lambda's SELECT | 6 | 4 pg_stat queries |

- (a) is reachable only from dashboard pages (UserImpactSummary, the settings badge), once per 5 minutes per process.
  It never reaches the trail of an ordinary host request.
- (c) is the most common one: c2b28569 filters the cache event's key, but Solid Cache also sends SQL naming
  solid_cache_entries. The crumb is on the error's OWN trail, for every sync capture. Rails' generator installs
  Solid Cache and Solid Queue in new apps (railties app_base.rb:753).
- SQLite: the same for b, b2, c, d, e. (a) is one crumb there (a plain COUNT).

## Alternatives
1. More per-site flags (T117's way). Needs one for the user count, each queue, Solid Cache, pg_stat, inline jobs. Every
   new gem or query is a new leak found by a user. Rejected.
2. Classify by event payload (:connection, :name, :binds, :async, :transaction). One database means one connection;
   BEGIN's name is TRANSACTION for all; Solid Queue's and Solid Cache's rows look the same whoever caused them. Cannot work.
3. Discard the trail when the capture ends. Fixes only the NEXT error: the application lookup runs before the
   harvest, so (c)'s crumbs stay. Also drops what host callbacks did.
4. Close at harvest, reopen after. Same hole before the harvest.
5. Scope with a separate flag that each subscriber checks. Correct, but every handler (SQL, cache, job, mailer, deprecation,
   ActiveStorage, ActionCable, LLM, custom) must remember the check.
6. Scope that sets the trail itself aside. Every handler already returns when no trail is open, so all are covered with no change.
7. Swap Active Record's instrumenter (Solid Cache's disable_instrumentation). Also hides RED's SQL from the host's log and
   APM, and covers SQL only. Rejected.

Other tools, source read 2026-12-30:
- sentry-ruby 7f66d92: no scope. Skips its own HTTP by DSN host and its own logger by progname; sends from a worker thread.
- honeybadger-ruby 209d967: no scope. Skips SCHEMA and begin/commit for everyone, and its logger by progname; uses
  save/restore thread flags for nested loggers.
- bugsnag-ruby 33bf51a: I found no self-exclusion in its Rails breadcrumb list (that file only).
- None of the three writes to the host's database, so they don't have RED's problem.
- OpenTelemetry Ruby does: `Common::Utilities.untraced { }` is a scope for the instrumentation's own work. Same design as 6.

## Cost (ns, median of 9 x 200,000, two runs; includes ActiveSupport's own ~950)
| | today | 6 set aside | 5 flag |
|---|---|---|---|
| host statement, trail open | 1,299-1,318 | same code path | 1,265-1,364 |
| statement inside RED's work | 1,077-1,106 (table filter) | 942-986 | 957-963 |
| host cache read | 2,810-2,959 | 1,583-1,709 (key pattern gone) | not measured |
| entering and leaving | - | 117 (25 with no trail) | not measured |
Differences between 5 and 6 on a host statement are inside the noise; coverage decides, not speed.

## Prototype results
Scope added: (b), (b2), (c), (d) leave 0 of RED's crumbs; (e) keeps the host's 3; every page keeps only the auth lambda's SELECT and the
controller crumb. (a) called directly still leaks, because the prototype scopes the dashboard, not the detector.
Scope ALONE (c2b28569's pattern and 5e1e4efa's mark switched off):
- probes: the same.
- T113's, T117's and the health pages' specs: 46 examples, 8 fail, both databases. All 8 call RED's models or replay RED's keys from
  the test itself, outside any capture, job or page. (Recorded as pending, so a pass would turn red.)
- 162 spec files touching breadcrumbs, captures, jobs, plugins, storm: 3,309 examples, 0 failures on PostgreSQL and SQLite.
- 7 edge examples, both databases: raise, throw, nesting, trail closed inside, no trail, raising callback, inline host job in a
  callback, deferred capture, storm-lite.
Not run: full suite, system specs, chaos, WebhooksController and RateLimiter scoping, custom_fingerprint and dashboard_actor.

## Decision record
**Context.** RED runs on the host's thread and connection, through the host's queue and cache. Whose a statement is depends on
who is running, not on what it says.
**Decision.** Alternative 6. `BreadcrumbCollector.without_trail { }` sets the thread's trail aside and puts it back in ensure;
`with_trail { }` brings it back around host code RED calls. harvest, current_breadcrumbs, init_buffer_unless_present and
clear_buffer must know about the set-aside trail.
Enter the scope at: LogError.call; CaptureWriteGuard.as_reporter (a capture run at the host's commit); RED's ApplicationJob
(around_enqueue and perform_now, which covers every queue and every tracker flush); an around_action in ApplicationController and
in WebhooksController (it does not inherit from it); RateLimiter's two cache calls; UserModelDetector.query_user_count.
Leave it for: PluginRegistry.dispatch, trigger_callbacks, emit_instrumentation_events, ResolutionCallbacks, dashboard_actor,
custom_fingerprint (Gate and ErrorHashGenerator). authenticate_with already runs before the around_action.
**Replace** both earlier commits' mechanisms: OWN_CACHE_KEY, FILE_STORE_ENTRY, own_cache_key?, OWN_TRANSACTION_KEY,
own_transaction and ErrorLogsRecord's two overrides. Keep the one-line table filter as a net, and keep both specs, rewriting the 8.
**One thing to carry over.** Rails sends BEGIN at the first query. With isolate_capture_writes = false, a host transaction not used
yet would send its BEGIN inside the scope and lose it, so LogError.call must materialize it first (the prototype does; T117's
example passes).
**Case for.** One rule covers queues, caches and queries not written yet; less code; host cache reads about 1.2 us cheaper; no
override of Rails' with_transaction_returning_status.
**Case against.** A new entry point that forgets the scope leaks, and new host callbacks must be wrapped or the host's activity is
lost silently. Two mechanisms already pass their tests and would be rewritten just before rc.3. A host that calls RED's models
directly gets BEGIN/COMMIT crumbs again.
**Reverse if** a host's activity is found missing from a trail because of the scope, or a second leak appears from a path that cannot be wrapped.

## Also found, not in the brief
A capture reported inside a host transaction takes its trail at the report, but its write at the commit harvests again and throws
the result away (log_error.rb, `current = harvest`). The host's INSERT and COMMIT made in between are on neither error's trail. Same on 5e1e4efa
today. Fix: harvest there only when there is no _serialized_breadcrumbs, with a check that a worker's own buffer is still cleared
(its around_perform does that already).

## Questions for the maintainer
1. Host callbacks during a capture: keep recording what they do (today's behaviour, pinned by T117's spec; recommended)?
2. Replace the two landed mechanisms now (recommended), or add the scope and remove them after rc.3?
3. Fix the deferred-capture loss in the same change (recommended)?
