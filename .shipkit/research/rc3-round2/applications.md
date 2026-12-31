# Applications: one lookup, no Rails.cache (items 12 and 13 / T112 follow-up, T128)
Base 5e1e4efa. Rails 8.1.4.1 on SQLite, PostgreSQL, MySQL (Trilogy); the no-cache variant also on 7.2/SQLite.
Probes: probe_spec.rb, probe2_spec.rb, probe3_spec.rb, variants.rb; raw figures out.txt, out2.txt; suite_nocache.log, suite_base.log.
Stores in the probes are a real FileStore on an unwritable directory, and stand-in stores that raise or sleep. No real Redis, Memcached or Solid Cache was run; what they do is from their source.

## 1. Why the lookup fails
FindOrCreateApplication.call reads Rails.cache, reads the row by the cached id, reads it by name on a miss, creates it, writes Rails.cache.

Cache errors that reach the rescue:
- FileStore, Rails' default store (railties configuration.rb:58): write_serialized_entry has no rescue, so a read-only or wrongly owned tmp/cache raises Errno::EACCES. Reproduced.
- Solid Cache 1.0.10: failsafe.rb rescues six transient errors. A missing solid_cache_entries table is a plain StatementInvalid, so it raises. (Simulated.)
- RedisCacheStore: rescues Redis::BaseError and ConnectionPool errors (8.1 adds RedisClient::Error). MemCacheStore: Dalli and pool errors. With these an outage is a MISS: the lookup carries on, and the fallback is never reached.
- Custom and third-party stores: anything.

Database errors: missing table, refused write, connection lost, lock timeout on the INSERT, RecordInvalid for a name over 255 characters. A killed idle PostgreSQL connection is not one: 5 of 5 captures stored, Rails retries that SELECT.

Even a hanging or down store that never raises costs the request: a store taking 100 ms a call made one recurrence take 209-217 ms (3-4 ms without the cache). RedisCacheStore's default timeouts are 1 s each. Its error handler also reports each failure to Rails.error: 2 extra reports per capture to the host's other error reporters (simulated).

## 2. The cache saves nothing
f678cbc0 (2026-01-08) cached the record, which saved the SELECT. 8b022bab (two days later) cached the id and re-reads the row by id, for test isolation. Since then a hit is 1 cache call + 1 SELECT; a read by name on the unique index is 1 SELECT.

Microseconds per warm lookup, min-max of 5 x 1,000:
| | memory store | file store | null store | no cache (all three) |
|---|---|---|---|---|
| SQLite | 99-123 | 127-132 | 121-137 | 74-99 |
| PostgreSQL | 146-160 | 180-196 | 182-222 | 121-141 |
| MySQL | 147-195 | 190-207 | 184-196 | 120-146 |

A cached id can also be WRONG, with everything healthy: find_from_cache never checks the name. With B's key holding A's id (one cache shared by two databases with the same app name; a database reset or restored within the hour) B's capture was filed under A, on all three databases. A row renamed in the database keeps receiving the old name's errors for up to an hour. Neither the current fallback nor the proposed one touches this.

## 3. Why "the only application" exists, and the renamed host
It is what was left of f678cbc0's Application.first ("must always have an application"). REQ-21 only removed the second wait after a connection timeout; T112 (2026-12-29) narrowed .first to "the only one". No requirement asks for it.
The rename cost doesn't exist: a host that changes its name gets a second row today on its first healthy capture (["B", "B2"]). The fallback only makes the result depend on whether the cache was down.

## 4. Reproduced (today / proposed / no cache; same on the three databases)
| | today | proposed (create by name after a failure) | no cache |
|---|---|---|---|
| 10 captures of B, store raises, only A stored | 10 under A | 10 under B | 10 under B |
| same, A and C stored | 0 stored | 10 under B | 10 under B |
| storm flush of 10, store raises or file store unwritable, B stored or not | 0 stored, success=false | 0 stored | 10 stored |
| crash file, same | .failed | .failed | imported |
| B's cached id is A's | under A | under A | under B |
| INSERT of B blocked past a 1 s lock timeout, only A stored (PG, MySQL) | 1.08 s, filed under A | 2.15 s, given up | 1.04-1.07 s, given up |
| store at 100 ms a call | 209-217 ms | 209-215 ms | 3-4 ms |
A flush failing on EACCES or IOError is retryable=false; the job still tries 3 times and then loses the counts, and Gate.drain! at exit loses them at once.

## 5. Alternatives for the lookup
1. Create by name after a failed lookup (proposed): fixes the misfiling when the store raises. Leaves the wrong cached id, the slow store, the flush and the crash import, and waits twice on a database failure.
2. Never fall back, keep the cache: loses captures for a cache fault.
3. Rescue cache errors as a miss inside FindOrCreateApplication: fixes the raising cases everywhere; keeps the wrong id, the wait and the extra reports, for a cache that saves nothing.
4. Resolve once per process (boot or memo): saves one SELECT of about 0.13 ms; goes stale when the row is deleted (a foreign key failure on every capture until restart) or the database is reset; at boot the database may be down or absent (builds). REQ-99 keeps the check for this reason.
5. Key the cache by database, or check the name on a hit: fixes the wrong id only.
6. Cache the whole record: saves the SELECT, brings back 8b022bab's stale record.
7. Rails' find_or_create_by!: read in 7.2.4 and 8.1.4.1. Handles RecordNotUnique, not RecordInvalid from the uniqueness validation, nor Deadlocked. T110's create does both.
8. INSERT ... ON CONFLICT DO NOTHING, then read: skips validation; no gain over T110.
9. No Rails.cache: find_by(name:) || create. RECOMMENDED.

## Decision A: one lookup, by name, without Rails.cache  (REQ-112, T112, T128)
Context: above.
Decision:
- FindOrCreateApplication.call(name = RailsErrorDashboard.resolved_application_name) is Application.find_by(name:) || create, with T110's create as it is. Remove find_from_cache, remember, the cache constants, and the public .create that 71526b1d added.
- LogError#find_or_create_application becomes that call. Remove its rescue and application_after_failed_lookup. What still fails is the database; #capture already handles it: nil and one line on a request, a raise in the worker so the job retries. REQ-21 holds: one wait.
- Every caller uses the default name: the flush (which passes its application to record_timing_gap! instead of asking again), the crash import, the dashboard's diagnostic dump, the rake dump. Four copies of the name chain differ today: with application_name = "" captures go to the module's name while the crash import fails validation and sets the file aside (reproduced). The three find_by readers (swallowed, Rack::Attack, translations) already use the shared name.
- Drop error_dashboard/application_id/ from BreadcrumbSubscriber::OWN_CACHE_KEY; correct DATABASE_OPTIMIZATION.md:450 and MULTI_APP_PERFORMANCE.md:18,159,346.
Case for: less code, one path, never the wrong application, faster in every measured case, no cache wait on the host's request. Same SELECT counts (4 new, 5 with a user, 3 recurrence). No migration, no setting; old keys expire within the hour.
Case against (my own choice): a real database failure on a first-ever capture now loses it in sync mode where a second try might have stored it; the other writes of a capture have the same rule. It reverses choices of 2026-12-29 and 2026-12-30.
I would reverse this if the lookup by name is over 10% of a capture's time on a real host, or an issue shows captures lost to a transient database error at the lookup.
Existing specs with this variant loaded on PostgreSQL: 1,012 examples, 32 failures; without it, 0. The 32 assert the cached id, the key list, the by-id SELECT or the fallback, or stub methods the variant bypasses; they need rewriting, not weakening. The full suite was not run with it.

## Decision B: the crash import keeps a file the store couldn't take  (T128)
Reproduced: 5 files, database down at boot: 5 lookups, 5 .failed; next boot, database up: 0 of 5 imported. A crash caused by the database being down is the likely one to meet this. Each file asks again on the boot thread, so each can wait a connect timeout. Two processes importing one file at once count the crash twice (PostgreSQL and MySQL). The failure is logged at debug only.
Alternatives: retry with a sleep (blocks boot); a job (the queue may be the same database); re-import .failed files (a broken file never ends); an attempt counter in the name (more states); retry every error (same); keep on store errors, bounded by age (chosen).
Decision:
- An error in LogError::RETRYABLE_STORE_ERRORS leaves the file for the next boot, until it is 7 days old; then .failed. Any other error: .failed at once, as now.
- ActiveRecord::ConnectionNotEstablished (timeouts included) ends the import for this boot, so boot waits once.
- The import holds flock(LOCK_EX | LOCK_NB) on the file and checks it still exists, so one crash counts once. The kernel releases it if the process dies.
- Failures go through CaptureFailureLog.
Prototype (probe3_spec.rb), SQLite, PostgreSQL, MySQL: 1 lookup, 5 of 5 imported next boot; broken file set aside and the rest imported; a refused file gone after a week; two importers count 1.
Case against: a file the store will always refuse costs one failed statement per boot for a week. Files are named by pid, so in a container (pid 1) a second crash during the outage overwrites the first; that also bounds them.
I would reverse this if kept files measurably slow a boot (over 1 s) or a host reports duplicate crashes.
batch_query_growth_spec.rb:540 pins "sets aside only the file whose lookup failed" with ConnectionNotEstablished; it changes with this.

## Rails.cache elsewhere: no wrapper for capture, one for the pages
Guarded already: FilterOptions, AnalyticsCacheManager, source and blame helpers, retention banner, issue fetches, ErrorBroadcaster.
Not guarded, reproduced with a store that raises:
- GET errors/analytics: 500 (AnalyticsStats).
- Middleware::RateLimiter raises, so with rate limiting on every dashboard page fails.
- By reading: DashboardStats turns a cache error into "data unavailable" though the database is fine. The pages returned 200.
Recommend a small Services helper (fetch, read and write where a cache error is a miss, the block's own errors pass through, and the block never runs twice) used by these three; the limiter lets the request through. Separate task: it isn't the capture path.
With live updates on, a new error still makes 6 cache calls in the thread that commits it (column visibility). Their errors are caught; their waits aren't bounded.

## For the maintainer
1. Reverse 2026-12-29's "only application" rule and drop 71526b1d's create-after-failure in favour of the cache-free lookup?
2. Is 7 days right for a crash file the store refuses?
3. Analytics, the rate limiter and DashboardStats: a new task before rc.3 (No Known Gaps)? And the live-updates cache wait?
