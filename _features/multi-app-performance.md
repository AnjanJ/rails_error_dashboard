---
layout: default
title: "Multi-App Performance Monitoring"
order: 1
---

# Multi-App Performance Monitoring

This guide covers performance monitoring and optimization for Rails Error Dashboard's multi-app support feature.

## Architecture Overview

Multi-app support is designed for high-concurrency scenarios with multiple Rails applications writing errors simultaneously to a shared database.

### Key Design Decisions

1. **Row-Level Locking**: A capture locks the rows of its own error, found by `(application_id, error_hash)`, not the table. Captures of the same error take turns. On MySQL a lock can also cover the gap beside a row, so captures of two new errors can wait for each other
2. **Application Lookups by Name**: each capture finds its application by name, one query on a unique index. `Rails.cache` isn't used, so an error is recorded under the right application whatever state your cache is in
3. **Composite Indexes**: Optimized indexes on `[application_id, occurred_at]` and `[application_id, resolved]`
4. **Per-App Deduplication**: Error hashes include application_id to track same errors independently across apps
5. **One Group per Error**: two processes creating the same new error at once are stopped by a unique index on the error group (on MySQL from 1.0.0-rc.2) and a retry on `RecordNotUnique`

## Database Performance

### Index Usage Monitoring (PostgreSQL)

Check if multi-app indexes are being used effectively:

```sql
-- Index usage statistics
SELECT
  schemaname,
  tablename,
  indexname,
  idx_scan as scans,
  idx_tup_read as tuples_read,
  idx_tup_fetch as tuples_fetched
FROM pg_stat_user_indexes
WHERE tablename = 'rails_error_dashboard_error_logs'
  AND (indexname LIKE '%application%' OR indexname LIKE '%\_app\_%')
ORDER BY idx_scan DESC;
```

**Expected Results**:
- `index_rails_error_dashboard_error_logs_on_application_id` should have high scan count
- `index_error_logs_on_app_occurred` should be used for time-based queries
- `index_error_logs_on_app_resolved` should be used for filtering unresolved errors

If scan counts are low (<100), the indexes may not be used. Check:
1. Are you filtering by application_id?
2. Is the query planner choosing a different strategy? (Run `EXPLAIN ANALYZE`)

### Slow Query Detection

Find slow queries involving applications:

```sql
-- Requires pg_stat_statements extension
SELECT
  query,
  calls,
  total_exec_time / calls as avg_time_ms,
  min_exec_time as min_ms,
  max_exec_time as max_ms,
  stddev_exec_time as stddev_ms
FROM pg_stat_statements
WHERE query LIKE '%rails_error_dashboard_error_logs%'
  AND query LIKE '%application_id%'
ORDER BY avg_time_ms DESC
LIMIT 20;
```

**Optimization Targets**:
- Average query time < 10ms for error writes
- Average query time < 50ms for dashboard queries
- Max query time < 500ms for analytics

### Buffer Cache Hit Rate (PostgreSQL)

This measures PostgreSQL's own buffer cache for the applications table, not `Rails.cache`:

```sql
-- PostgreSQL cache hit ratio
SELECT
  sum(heap_blks_read) as heap_read,
  sum(heap_blks_hit) as heap_hit,
  sum(heap_blks_hit) / NULLIF((sum(heap_blks_hit) + sum(heap_blks_read)), 0) as cache_ratio
FROM pg_statio_user_tables
WHERE relname = 'rails_error_dashboard_applications';
```

**Target**: Cache ratio > 0.99 (99%+)

If lower:
- Applications table should be tiny (usually <100 rows)
- All reads should hit cache

A capture reads its application's row by name, once. Up to 1.0.0-rc.2 the row's id was kept in
`Rails.cache`, which saved no query: the row was read again by that id.

### Lock Monitoring

Check for lock contention between applications:

```sql
-- Active locks on error_logs table
SELECT
  l.pid,
  l.mode,
  l.granted,
  a.application_name,
  a.query_start,
  a.state,
  substring(a.query, 1, 100) as query
FROM pg_locks l
JOIN pg_stat_activity a ON l.pid = a.pid
WHERE l.relation = 'rails_error_dashboard_error_logs'::regclass
ORDER BY l.granted, a.query_start;
```

**Expected Behavior**:
- Most locks should be `granted = true`
- `RowShareLock` and `RowExclusiveLock` are normal
- `AccessExclusiveLock` (table-level) should NEVER appear during error logging

If you see ungranted locks:
1. Check for long-running transactions
2. Verify row-level locking is working (`FindOrIncrementError#find_unresolved` uses `.lock`)
3. Look for deadlocks in PostgreSQL logs

### Deadlock Detection

```sql
-- Check PostgreSQL logs for deadlocks
-- In postgresql.conf: log_lock_waits = on, deadlock_timeout = 1s

-- Or read the deadlock counter for this database
SELECT deadlocks FROM pg_stat_database
WHERE datname = current_database();
```

**Target**: a count that stays low. A few are possible, and RED recovers from most of them:
- A capture can hold two error groups, in an order it can't choose: it reopens one, for example, and
  counts on another. It can then deadlock with another write that needs the same two.
- RED's other writers of several groups (storm flushes, deletes, cascade detection) lock them in one
  order, by id, so they wait for each other in turn.
- A capture the database ends as a deadlock is tried again for up to `capture_connection_timeout` (0.1 s)
  after the first one. PostgreSQL looks for a deadlock only after `deadlock_timeout` (1 s), so there it is
  usually tried again once. RED's jobs are also retried by the queue.

[A Deadlock on MySQL](/rails_error_dashboard/docs/reference/troubleshooting/#a-deadlock-on-mysql) says when a capture or a batch delete can
still fail, and what to do.

## Rails Application Monitoring

### Application Lookup Performance

Time the lookup every capture makes:

```ruby
# In Rails console. The first call creates the application if there is none.
require 'benchmark'

name = RailsErrorDashboard.resolved_application_name
RailsErrorDashboard::Application.find_or_create_by_name(name)

ActiveRecord::Base.logger.silence do
  seconds = Benchmark.realtime do
    1000.times { RailsErrorDashboard::Application.find_or_create_by_name(name) }
  end
  puts "#{seconds.round(2)} ms per lookup"
end
```

**Expected**:
- One query per call, by name, on the unique index
- About the round trip to your database: 0.1 ms to a database on the same machine

### Query Object Performance

Measure analytics query performance by application:

```ruby
# Benchmark dashboard stats
require 'benchmark'

apps = RailsErrorDashboard::Application.pluck(:id).sample(5)

Benchmark.bm(20) do |x|
  x.report("All apps:") do
    RailsErrorDashboard::Queries::DashboardStats.call
  end

  apps.each do |app_id|
    x.report("App #{app_id}:") do
      RailsErrorDashboard::Queries::DashboardStats.call(application_id: app_id)
    end
  end
end
```

**Targets**:
- All apps query: < 100ms
- Single app query: < 50ms

### Error Write Performance

Benchmark error logging with multiple apps:

```ruby
require 'benchmark'

apps = 5.times.map { |i| RailsErrorDashboard::Application.create!(name: "BenchApp#{i}") }

Benchmark.bm(20) do |x|
  x.report("Sequential writes:") do
    100.times do
      app = apps.sample
      RailsErrorDashboard::ErrorLog.find_or_increment_by_hash(
        "test_#{rand(10)}",
        application_id: app.id,
        error_type: "TestError",
        message: "Benchmark test",
        occurred_at: Time.current
      )
    end
  end

  x.report("Concurrent writes:") do
    threads = 10.times.map do
      Thread.new do
        10.times do
          app = apps.sample
          RailsErrorDashboard::ErrorLog.find_or_increment_by_hash(
            "concurrent_#{rand(10)}",
            application_id: app.id,
            error_type: "ConcurrentError",
            message: "Thread test",
            occurred_at: Time.current
          )
        end
      end
    end
    threads.each(&:join)
  end
end
```

**Targets**:
- Sequential: 5-10ms per write
- Concurrent: similar per-write time
- Should see occurrence_count increments (not duplicates)

## Production Monitoring

### Metrics to Track

1. **Error Write Latency**
   - P50, P95, P99 for `LogError.call`
   - Target: P95 < 50ms, P99 < 200ms

2. **Application Lookup Time**
   - Duration of `find_or_create_by_name`, one query by name
   - Target: about one round trip to your database

3. **Query Performance**
   - Dashboard stats query time
   - Analytics query time
   - Filtering query time
   - Target: All < 100ms P95

4. **Database Metrics**
   - Lock wait time
   - Deadlock count (should stay low; look into a rise)
   - Index scan ratio (vs sequential scans)

### New Relic / APM Integration

```ruby
# In config/initializers/rails_error_dashboard.rb

# Count new and reopened errors per application (error_logged doesn't fire for
# other recurrences). RED's own events are sent after the write, so their
# duration is about zero.
ActiveSupport::Notifications.subscribe("error_logged.rails_error_dashboard") do |*args|
  event = ActiveSupport::Notifications::Event.new(*args)
  app_name = event.payload[:error_log].application&.name
  NewRelic::Agent.increment_metric("Custom/ErrorDashboard/Application/#{app_name}")
end

# Time the write itself (async logging): Active Job reports each job's duration
ActiveSupport::Notifications.subscribe("perform.active_job") do |*args|
  event = ActiveSupport::Notifications::Event.new(*args)
  next unless event.payload[:job].is_a?(RailsErrorDashboard::AsyncErrorLoggingJob)

  NewRelic::Agent.record_metric("Custom/ErrorDashboard/LogError", event.duration)
end

# Instrument find_or_create_by_name
RailsErrorDashboard::Application.class_eval do
  def self.find_or_create_by_name_with_instrumentation(name)
    ActiveSupport::Notifications.instrument("application.find_or_create", application: name) do
      find_or_create_by_name_without_instrumentation(name)
    end
  end

  class << self
    alias_method :find_or_create_by_name_without_instrumentation, :find_or_create_by_name
    alias_method :find_or_create_by_name, :find_or_create_by_name_with_instrumentation
  end
end
```

### Alerting Thresholds

Set up alerts for:

1. **High Error Write Latency**
   - Alert if P95 > 200ms for 5 minutes
   - Action: Check database load, slow queries

2. **Slow Application Lookups**
   - Alert if P95 > 20ms for 10 minutes
   - Action: Check the network to the database, its load, and the unique index on the applications' `name`

3. **Dashboard Query Slowness**
   - Alert if dashboard stats > 500ms
   - Action: Check error log count, consider archiving old errors

4. **Lock Contention**
   - Alert if lock wait events > 10/minute
   - Action: Check for long transactions, review locking strategy

## Performance Checklist

Use this checklist to verify multi-app performance:

### Database Layer

- [ ] Applications table index on `name` (unique)
- [ ] Error logs index on `application_id`
- [ ] Composite index on `[application_id, occurred_at]`
- [ ] Composite index on `[application_id, resolved]`
- [ ] Foreign key constraint exists
- [ ] `pg_stat_statements` enabled (PostgreSQL)
- [ ] Index scan ratio > 95%
- [ ] Cache hit ratio > 99%
- [ ] Deadlock count is low and not rising

### Rails Application Layer

- [ ] Application lookups use `find_or_create_by_name` (one query, by name)
- [ ] Cache backend configured (Redis, Memcached, or memory), for the dashboard's statistics; captures don't need it
- [ ] Query objects use `base_scope` helper
- [ ] All dashboard queries scoped by application_id
- [ ] Row-level locking in `FindOrIncrementError` (which `ErrorLog.find_or_increment_by_hash` calls)
- [ ] Error hash includes application_id

### Monitoring

- [ ] APM tracking for error writes
- [ ] Dashboard for application lookup time
- [ ] Alerts for slow queries
- [ ] Alerts for lock contention
- [ ] Periodic index usage review
- [ ] Weekly deadlock check

## Troubleshooting

### Problem: Slow Error Writes (>200ms)

**Diagnosis**:
```sql
-- Check if indexes are used
EXPLAIN ANALYZE
SELECT * FROM rails_error_dashboard_error_logs
WHERE application_id = 1 AND error_hash = 'abc123' AND resolved = false;
```

The plan should use an existing index (`index_error_logs_on_group_identity` on PostgreSQL and
SQLite, `index_error_logs_on_hash_resolved_occurred` on all three). Don't add another: the
fingerprint already includes the application.

**Solutions**:
1. Check every RED migration has run: `bin/rails db:migrate:status | grep -i 'rails error dashboard'`
2. Check database load and connection pool
3. Enable async logging in config

### Problem: Dashboard Statistics Are Never Cached

The dashboard's statistics are kept in `Rails.cache`. Recording errors doesn't use it to find the
application.

**Diagnosis**:
```ruby
# Check if cache backend is working
Rails.cache.write("test", "value")
Rails.cache.read("test") # Should return "value"
```

**Solutions**:
1. Check Rails cache backend (config/environments/production.rb)
2. Verify cache size limits aren't being hit
3. Check if cache is being cleared too frequently

### Problem: Deadlocks

**Diagnosis**:
```bash
# Check PostgreSQL logs
grep "deadlock detected" /var/log/postgresql/postgresql-*.log
```

On MySQL, `SHOW ENGINE INNODB STATUS` shows the latest one.

**Solutions**:
1. A few that name RED's tables are expected under load, and RED tries again: see
   [A Deadlock on MySQL](/rails_error_dashboard/docs/reference/troubleshooting/#a-deadlock-on-mysql)
2. Check for queries of your own that write to several of RED's error rows; lock them in order of `id`
3. Look for long transactions that hold RED's rows

### Problem: Ungranted Locks

**Diagnosis**:
```sql
SELECT * FROM pg_locks WHERE NOT granted;
```

**Solutions**:
1. Check for long-running transactions blocking writes
2. Verify no table-level locks (DDL operations during writes)
3. Consider increasing `max_locks_per_transaction` if hitting limit

## Benchmarks

These are reference benchmarks from testing multi-app support:

### Write Performance

| Scenario | Throughput | P95 Latency | P99 Latency |
|----------|------------|-------------|-------------|
| 1 app, sequential | 200 writes/sec | 5ms | 10ms |
| 5 apps, sequential | 195 writes/sec | 6ms | 12ms |
| 5 apps, 10 threads | 950 writes/sec | 25ms | 45ms |
| 5 apps, 50 threads | 2800 writes/sec | 85ms | 150ms |

*Test environment: PostgreSQL 14, 4 CPU, 8GB RAM, local network*

### Application Lookup

| Database | Median time per lookup |
|----------|------------------------|
| SQLite | 0.08ms |
| PostgreSQL | 0.12ms |
| MySQL | 0.13ms |

*1,000 lookups by name, seven times, with the database on the same machine (Apple silicon, Rails 8.1)*

### Query Performance

| Query | All Apps | Single App | Reduction |
|-------|----------|------------|-----------|
| Dashboard stats | 45ms | 12ms | 73% |
| Analytics (7 days) | 180ms | 55ms | 69% |
| Error list (paginated) | 25ms | 8ms | 68% |

*Based on database with 100,000 errors across 5 applications*

## Optimization Tips

1. **Use Async Logging**: Enable `config.async_logging = true` to move error writes out of request cycle

2. **Archive Old Errors**: Schedule `RailsErrorDashboard::RetentionCleanupJob` (see [Schedule the periodic jobs](/rails_error_dashboard/docs/production/#2-schedule-the-periodic-jobs)), or run the `rails_error_dashboard:cleanup_resolved` rake task by hand to remove old resolved errors (it asks for confirmation)

3. **Separate Database**: Consider dedicated database for error dashboard to isolate performance impact

4. **Connection Pooling**: Increase connection pool size if seeing "could not obtain connection" errors

5. **Sampling**: Enable error sampling for high-frequency errors to reduce write volume

## Contact

For performance issues or optimization questions:
- GitHub Issues: https://github.com/AnjanJ/rails_error_dashboard/issues
- Performance label: `performance` + `multi-app`

Include:
- Database type and version
- Number of applications
- Error write rate (per second)
- Relevant query plans (`EXPLAIN ANALYZE` output)
- APM screenshots if available
