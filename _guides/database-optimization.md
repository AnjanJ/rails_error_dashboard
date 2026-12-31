---
layout: default
title: "Database Optimization Guide"
order: 3
---

# Database Optimization Guide

This guide explains the database optimizations in RailsErrorDashboard and how to get the best performance.

## Index Strategy

RailsErrorDashboard uses a comprehensive indexing strategy to ensure fast queries even with millions of error records.

### Single-Column Indexes

These indexes support basic filtering and sorting:

```ruby
# From initial migration
add_index :error_logs, :user_id
add_index :error_logs, :error_type
add_index :error_logs, :resolved
add_index :error_logs, :occurred_at
add_index :error_logs, :platform
add_index :error_logs, :error_hash
add_index :error_logs, :first_seen_at
add_index :error_logs, :last_seen_at
add_index :error_logs, :occurrence_count
```

### Composite Indexes

These indexes optimize common query patterns that filter + sort:

#### 1. **Resolved + Occurred At**
```ruby
add_index :error_logs, [:resolved, :occurred_at]
```

**Use case:** Dashboard stats showing unresolved errors from last 7/30 days
```ruby
# Query optimized by this index:
ErrorLog.where(resolved: false).where("occurred_at >= ?", 7.days.ago).count
```

**Performance gain:** 100x faster on large datasets

---

#### 2. **Error Type + Occurred At**
```ruby
add_index :error_logs, [:error_type, :occurred_at]
```

**Use case:** Filtering by specific error type with time ordering
```ruby
# Query optimized by this index:
ErrorLog.where(error_type: "NoMethodError").order(occurred_at: :desc)
```

**Performance gain:** 50-100x faster on large datasets

---

#### 3. **Platform + Occurred At**
```ruby
add_index :error_logs, [:platform, :occurred_at]
```

**Use case:** Mobile error dashboards filtering by iOS/Android
```ruby
# Query optimized by this index:
ErrorLog.where(platform: "iOS").order(occurred_at: :desc)
```

**Performance gain:** 50-100x faster on large datasets

---

#### 4. **Error Hash + Resolved + Occurred At** (CRITICAL)
```ruby
add_index :error_logs, [:error_hash, :resolved, :occurred_at]
```

**Use case:** Error deduplication (happens on EVERY error log)
```ruby
# Query optimized by this index (runs on every error). Simplified: the real
# lookup also filters by application and environment and skips "Won't fix" errors.
ErrorLog
  .where(error_hash: hash)
  .where(resolved: false)
  .where("occurred_at >= ?", 24.hours.ago)
  .first
```

A unique index on the error group (`index_error_logs_on_group_identity`) also stops two processes from
creating the same error twice. MySQL has no partial indexes, so there it indexes a generated column,
`group_identity`, that holds an open group's identity and is NULL for resolved ones.

**Performance gain:** 1000x faster - this is the hot path
**Impact:** Without this index, error logging slows down linearly with DB size

---

### PostgreSQL-Specific Optimizations

If you're using PostgreSQL (recommended for production), you get additional optimizations:

#### 1. **Partial Index for Unresolved Errors**
```ruby
add_index :error_logs, :occurred_at, where: "resolved = false"
```

**Why partial?** Only indexes unresolved errors
- **Smaller index** = faster queries
- **Less maintenance** = faster writes
- **Better caching** = more fits in memory

**Use case:** Most dashboard queries filter by `resolved = false`

---

#### 2. **GIN Full-Text Search Index**
```sql
CREATE INDEX index_error_logs_on_searchable_text
ON rails_error_dashboard_error_logs
USING gin(to_tsvector('english',
  COALESCE(message, '') || ' ' || COALESCE(backtrace, '') || ' ' || COALESCE(error_type, '')
))
```

**What is GIN?** Generalized Inverted Index for full-text search
- **Case-insensitive** by default
- **Handles word stemming** (searching "fail" finds "failed", "failing")

**Use case:** the dashboard's search box. On PostgreSQL it matches against
message, backtrace and error type together, and PostgreSQL uses an expression
index only when the query's expression is identical to the index's — which is
why the index covers exactly that concatenation and nothing else.
```ruby
# Uses index_error_logs_on_searchable_text on PostgreSQL:
RailsErrorDashboard::Queries::ErrorsList.call(search: "payment failed")
```

**Measured** (PostgreSQL 16, 200,000 error logs, a term present in one row,
searching all errors): 992 ms without the index, 0.012 ms with it. A common
term looks fast either way because the query stops at the first page of hits.

**The total is capped.** Counting every match of a common term would test each
row, so on every database the list counts at most 1,001 matches of a search.
Above 1,000 it shows "1,000+" and pages with next and previous, without
numbering the pages ahead; every match is still reachable.

**Upgrading:** installs created from the squashed migration before 0.11.8 had
no usable search index (0.11.7 added one on `message` alone, which the search
never matches). [Upgrade](/rails_error_dashboard/docs/upgrading/#the-upgrade) to 0.11.8 or later to
get `index_error_logs_on_searchable_text`; the migration also drops the
unused `message`-only index.

---

## Query Optimization Examples

### Before Optimization
```ruby
# Slow: Full table scan
ErrorLog.where(error_type: "NoMethodError").order(occurred_at: :desc).limit(50)
# Execution time: 1500ms on 1M records
```

### After Optimization
```ruby
# Fast: Uses composite index on (error_type, occurred_at)
ErrorLog.where(error_type: "NoMethodError").order(occurred_at: :desc).limit(50)
# Execution time: 5ms on 1M records
```

---

## Index Maintenance

### Monitoring Index Usage

**PostgreSQL:**
```sql
-- Check index usage
SELECT
  schemaname,
  tablename,
  indexname,
  idx_scan as index_scans,
  idx_tup_read as tuples_read
FROM pg_stat_user_indexes
WHERE tablename = 'rails_error_dashboard_error_logs'
ORDER BY idx_scan DESC;
```

**MySQL:**
```sql
-- Check index cardinality
SHOW INDEX FROM rails_error_dashboard_error_logs;
```

### Rebuilding Indexes (PostgreSQL)

If indexes become bloated over time:

```sql
-- Rebuild all indexes (requires EXCLUSIVE lock)
REINDEX TABLE rails_error_dashboard_error_logs;

-- Or rebuild concurrently (PostgreSQL 12+, no lock)
REINDEX TABLE CONCURRENTLY rails_error_dashboard_error_logs;
```

### Analyzing Tables

Help the query planner make better decisions:

```sql
-- PostgreSQL
ANALYZE rails_error_dashboard_error_logs;

-- MySQL
ANALYZE TABLE rails_error_dashboard_error_logs;
```

---

## Database-Specific Recommendations

### PostgreSQL (Recommended)

**Best for:**
- Production applications
- High-volume error logging
- Full-text search requirements

**Configuration:**
```ruby
# config/database.yml
production:
  adapter: postgresql
  pool: 25  # Set based on concurrency needs
  timeout: 5000

  # PostgreSQL-specific optimizations
  variables:
    work_mem: '16MB'  # For sorting/hashing
    maintenance_work_mem: '256MB'  # For index creation
    effective_cache_size: '4GB'  # Help query planner
```

**Index sizes (approximate):**
- 1M records: ~500MB total indexes
- 10M records: ~5GB total indexes

---

### MySQL

**Good for:**
- Moderate-volume applications
- Shared hosting environments
- Simpler deployments

**Limitations:**
- No partial indexes (indexes are larger)
- No GIN or FULLTEXT index: the search box uses `LIKE`, which scans the table

**Configuration:**
```ruby
# config/database.yml
production:
  adapter: trilogy  # or mysql2
  pool: 25

  # Session variables, in bytes. Rails sets these with SET @@SESSION, so
  # server-wide settings such as innodb_buffer_pool_size belong in my.cnf.
  variables:
    sort_buffer_size: 2097152
    read_buffer_size: 2097152
```

---

### SQLite

**Good for:**
- Development/testing
- Small applications (<100K errors)
- Embedded deployments

**Limitations:**
- No partial indexes
- No GIN indexes: the search box uses `LIKE`
- Limited concurrency: see [Several writers at once](#several-writers-at-once)
- Not recommended for production high-volume apps

**Configuration:**
```ruby
# config/database.yml
development:
  adapter: sqlite3
  timeout: 5000

  # SQLite pragmas for better performance
  pragmas:
    journal_mode: :wal
    synchronous: :normal
    cache_size: 10000
```

#### Several writers at once

SQLite lets one connection write at a time. With more than one process or thread writing (Puma workers, a
job worker, a console), use **Rails 8 or newer**: it takes the write lock when a transaction begins and waits
for it while your other threads run.

Before Rails 8, SQLite refuses a transaction that reads and then writes as soon as another one has written,
whatever `timeout` says, and a wait that does happen stops every Ruby thread in the process. On Rails 7.2,
RED therefore never waits inside SQLite. It asks for the lock, sleeps for a moment when it is refused, and
starts that write again:

| RED writes | It tries for up to |
|------------|--------------------|
| A capture, or a counter flush, on your request's own thread | `capture_connection_timeout` (0.1 s) for all of that capture's writes together, from the first refusal |
| RED's jobs, the dashboard, webhooks and rake tasks | 5 s for each write |

What to expect there:

- While something else keeps the lock for longer than that, a capture is dropped, with one line in your log,
  or its group is counted without that occurrence's own row. RED's capture job is retried. Async capture
  (`config.async_logging = true`) waits the longer time.
  A longer `capture_connection_timeout` loses fewer captures and can hold a request for longer.
- Your connection's `timeout` is 0 while RED's write runs, and is put back before its `COMMIT`, so your own
  queries and commit callbacks keep it. A busy handler of your own is left as it is, and RED's writes wait as
  long as it does.
- Inside a transaction of yours, with `config.isolate_capture_writes = false`, RED doesn't try again: only
  you can start that transaction again.
- In a journal mode other than WAL (Rails' default), `COMMIT` waits for readers inside SQLite, as any
  write of yours does.

How many captures that loses, on Rails 7.2 at the default 0.1 s. We made 1,600 captures for each number, from
two processes with two threads each and no pause, beside a writer that held its transaction open for 4 ms at
a time. Under the heavy load each process also had a thread that kept the CPU busy:

| | Lost, log level `:info` | Lost, log level `:debug` |
|---|---|---|
| Lighter load | 13 (0.8%) | 8 (0.5%) |
| Heavy load | 117 (7.3%) | 837 (52%) |

Your own numbers depend on the machine and on how much your app writes. Don't run production with Rails' log
level at `:debug` there: under the heavy load it lost half the captures.

Two things lost none in the same test:

- **`config.async_logging = true`**, with a [worker](/rails_error_dashboard/docs/production/#1-run-a-worker-for-reds-jobs). The
  capture then waits in RED's job for up to 5 s, not in your request. We measured the job's writes, not a
  real queue. With a queue kept in SQLite, adding the job is itself a write in your request, which RED doesn't
  try again.
- **`default_transaction_mode: immediate` with the busy handler below.** A capture then waits in the request
  for up to your `timeout`, and your own writes wait longer too: under the heavy load at `:info`, 99th percentile
  210 ms, against 60 ms without it.

Your own writes have the same problem on Rails 7.2, and RED doesn't change those. If you can't move to Rails 8,
give your connections both halves of what it does. `default_transaction_mode: immediate` **alone makes it
worse**: more transactions then wait inside SQLite.

```ruby
# config/database.yml, for each SQLite database:
#   timeout: 5000
#   default_transaction_mode: immediate

# config/initializers/sqlite_busy_handler.rb, on Rails 7.2 only
ActiveSupport.on_load(:active_record_sqlite3adapter) do
  prepend(Module.new do
    private

    def configure_connection
      super
      @raw_connection.busy_handler_timeout = @config[:timeout].to_i if @config[:timeout]
    end
  end)
end
```

---

## Performance Benchmarks

Test environment: PostgreSQL 14, 1M error records

### Dashboard Stats Query
```ruby
ErrorLog.where(resolved: false).where("occurred_at >= ?", 7.days.ago).count
```

| Index Strategy | Execution Time | Speedup |
|---------------|----------------|---------|
| No indexes    | 2500ms         | 1x      |
| Single index on `resolved` | 1200ms | 2x |
| Single index on `occurred_at` | 800ms | 3x |
| **Composite index (resolved, occurred_at)** | **15ms** | **166x** |

### Error List Query
```ruby
ErrorLog.where(error_type: "NoMethodError").order(occurred_at: :desc).limit(50)
```

| Index Strategy | Execution Time | Speedup |
|---------------|----------------|---------|
| No indexes    | 3000ms         | 1x      |
| Single index on `error_type` | 800ms | 3.7x |
| Single index on `occurred_at` | 1500ms | 2x |
| **Composite index (error_type, occurred_at)** | **8ms** | **375x** |

### Deduplication Lookup (Hot Path)
```ruby
# Simplified, as above
ErrorLog.where(error_hash: hash, resolved: false).where("occurred_at >= ?", 24.hours.ago).first
```

| Index Strategy | Execution Time | Speedup |
|---------------|----------------|---------|
| No indexes    | 5000ms         | 1x      |
| Single index on `error_hash` | 50ms | 100x |
| Composite index (error_hash, resolved) | 10ms | 500x |
| **Composite index (error_hash, resolved, occurred_at)** | **2ms** | **2500x** |

### Full-Text Search
```ruby
ErrorLog.where("message LIKE ?", "%payment%")  # vs GIN index
```

| Database | Strategy | Execution Time | Speedup |
|----------|----------|----------------|---------|
| PostgreSQL | LIKE query | 4000ms | 1x |
| PostgreSQL | **GIN index** | **8ms** | **500x** |
| SQLite | LIKE query | 6000ms | 1x |

MySQL also uses a `LIKE` query: RED creates no FULLTEXT index.

---

## Migration Guide

Nothing runs automatically. New indexes arrive as migrations with each release: run
[the upgrade](/rails_error_dashboard/docs/upgrading/#the-upgrade), which copies them into your app, then
`bin/rails db:migrate`. With a separate error database, don't use
`rails_error_dashboard:install:migrations`: it copies the migrations into `db/migrate/`, and
`db:migrate` then builds RED's tables in your main database.

### Checking Migration Status

```bash
# RED's migrations (the name shows as "... rails error dashboard")
bin/rails db:migrate:status | grep -i 'rails error dashboard'

# With a separate error database
bin/rails db:migrate:status:error_dashboard
```

The installer gives each migration a new version number when it copies it into your app, so use
the version this command shows for your app, not one from the gem's source.

### Large Tables

Every index the migrations need already exists after a normal install, so don't add RED's indexes
by hand. On a large table, a release that adds an index can lock the table while it builds. Read
the new migration files before you deploy, and run the migration when traffic is low.

---

## Running Prosopite or Bullet in Your App

RED runs in your app's process, so a tool that watches your app's queries watches RED's too. From
1.0.0-rc.3 this is what to expect.

### The Dashboard

Every dashboard page runs the same statements whatever the amount of data, except eight that read
the window's errors 500 at a time: Deprecations, N+1 Queries, Cache Health, Job Health, Database
Health, Action Cable, Active Storage and LLM Health. Each of those reads only the errors that hold
what it shows (Deprecations, the errors with a deprecation in their breadcrumbs) and runs one SELECT
more for each 500 of them, so its memory stays at one batch and its counts cover every such error.
From 1,000 of them in the window Prosopite reports that paging; allow the paths below and it
doesn't. RED's suite loads each page at two data sizes, compares the statements, and runs Prosopite
over each request, and loads the eight past their batch size with the paths allowed: a page that
grows otherwise, or that Prosopite reports, fails the build. Bullet, run over the same pages,
reports nothing. With the paths below allowed, you can open the dashboard with either tool in raise
mode, in development and in your system tests.

### Jobs, Flushes and Batch Actions

What these read does not grow with the entries they work through: the digest, the storm
flush, the flushes of missing translations, Rack::Attack events and swallowed exceptions, and batch
resolve, mute, unmute and delete. The baseline calculation works through 50 error types at a
time: seven SELECTs more for each 50, whatever the number of platforms and events, which Prosopite
reports from 100 types on and the paths below allow. Cascade detection reads its lookback an hour at a
time, one SELECT more for each hour whatever the number of occurrences, and stores what it counted of
each pair 25 at a time, two SELECTs more for each 25. Prosopite reports the first from two hours on and the
second from 75 pairs on, and the paths below allow both. Retention, the backfills, the
encoding scrub and the rake tasks that walk rows read 1,000 rows at a time: one SELECT more for each
1,000, which Prosopite reports past two batches and the paths below allow. Where each entry needs a
statement of its own, they write once for each: a count added by the database, a row with its own
values. Neither tool reports writes.

### What RED Repeats on Purpose

With default settings a capture runs at most 4 SELECTs for a new error (5 when it carries a user
id) and 3 for an error seen before. Each comes from a line of its own, so one capture gives
Prosopite nothing to report. Two captures in one request or job do: the same statement, from the
same line, once for each. That is a request or job that reports several errors while
`async_logging` is off, or a test that captures several errors in one example. With
`async_logging` on, each capture runs in a job of its own, unless your queue adapter runs jobs
inline.

These are the statements, and why each stays:

| Statement | Where | Why it stays |
|-----------|-------|--------------|
| The application, by its name | `Commands::FindOrCreateApplication#call` | An id kept from an earlier capture could be another application's by now, or no row's |
| The error's group: a "Won't fix" row, an open one, a resolved one | `Commands::FindOrIncrementError#find_wont_fix`, `#find_unresolved`, `#find_resolved` | Three states that exclude each other, each read under a row lock, in that order |
| The users an error type has reached, for a capture with a user id | `Services::PriorityScoreCalculator.unique_users_affected` | The error's severity depends on it |
| The stored contexts past the newest few, with a context feature on | `Commands::RecordOccurrenceContext#trim` | To delete them |
| A resolved group that a storm flush reopens, read twice | `Commands::FlushStormCounts#reconcile_entry_count` | The lock is taken on the row as it is reopened, and the row is read again once its count is added |
| An entry's own lookups of its group in a storm flush | `Commands::FlushStormCounts#wont_fix_target`, `#unresolved_target` | Only for an entry whose group an earlier entry of the batch wrote to, or whose group changed during the flush |
| The groups of a storm flush, read once for each chunk of 100, and again if one changes before the chunk has locked it | `Commands::FlushStormCounts#known_groups`, `#in_lock_order` | A capture of a group in the flush waits for one chunk's locks, not for the whole flush |
| The window's errors with a breadcrumb of the kind the page shows, 500 at a time | `Queries::DeprecationWarnings#aggregated_deprecations`, `Queries::NplusOneSummary#aggregated_patterns`, `Queries::CacheHealthSummary#aggregated_entries`, `Queries::ActionCableSummary#aggregated_channels`, `Queries::ActiveStorageSummary#aggregated_services`, `Queries::LlmHealthSummary#aggregated_models` | A page's memory stays at one batch, and its counts cover every error with such a breadcrumb |
| The window's errors with job queue counts, or connection pool counts, in their system health, 500 at a time | `Queries::JobHealthSummary#aggregated_entries`, `Queries::DatabaseHealthSummary#aggregated_entries` | The same |
| The rows retention deletes, 1,000 at a time | `RetentionCleanupJob.delete_with_dependents`, `.delete_old_occurrences`, and its other cleanups | The job's memory stays at one batch |
| The cascade patterns the error page doesn't show, deleted 1,000 at a time by detection and by retention | `Commands::DeleteCascadePatterns.call` | The same |
| The rows the backfills and the encoding scrub update, 1,000 at a time | `Commands::BackfillResolvedAt#call`, `Commands::BackfillEnvironments#call`, `Commands::ScrubInvalidEncoding#scrub_model` | The same |
| The stored baselines and the event counts of 50 error types at a time | `Services::BaselineCalculator#stored_baselines`, `#events_by_pair` | The job's memory stays at one slice of the types |
| The occurrences cascade detection looks through, an hour at a time | `Services::CascadeDetector#each_slice` | The job's memory stays at one hour of occurrences |
| The errors of the pairs cascade detection counted, and their stored patterns, 25 pairs at a time | `Commands::UpsertCascadePattern#call` | A capture of an error in a pair waits for one chunk's locks, not for the whole run |

The rake tasks that walk rows (`rails_error_dashboard:backfill_application` and `rails_error_dashboard:digest_session_ids`)
read 1,000 rows at a time too, from `lib/tasks/error_dashboard.rake`.

If Prosopite reports one of these in your app, allow the files they are in:

```ruby
# Where you configure Prosopite, for example config/initializers/prosopite.rb
Prosopite.allow_stack_paths = [
  "rails_error_dashboard/commands/find_or_create_application",
  "rails_error_dashboard/commands/find_or_increment_error",
  "rails_error_dashboard/commands/record_occurrence_context",
  "rails_error_dashboard/commands/flush_storm_counts",
  "rails_error_dashboard/services/priority_score_calculator",
  "rails_error_dashboard/services/baseline_calculator",
  "rails_error_dashboard/services/cascade_detector",
  "rails_error_dashboard/queries/deprecation_warnings",
  "rails_error_dashboard/queries/n_plus_one_summary",
  "rails_error_dashboard/queries/cache_health_summary",
  "rails_error_dashboard/queries/job_health_summary",
  "rails_error_dashboard/queries/database_health_summary",
  "rails_error_dashboard/queries/action_cable_summary",
  "rails_error_dashboard/queries/active_storage_summary",
  "rails_error_dashboard/queries/llm_health_summary",
  "jobs/rails_error_dashboard/retention_cleanup_job",
  "rails_error_dashboard/commands/upsert_cascade_pattern",
  "rails_error_dashboard/commands/delete_cascade_patterns",
  "rails_error_dashboard/commands/backfill_resolved_at",
  "rails_error_dashboard/commands/backfill_environments",
  "rails_error_dashboard/commands/scrub_invalid_encoding",
  "rails_error_dashboard[^/]*/lib/tasks/error_dashboard"
]
```

Don't allow `rails_error_dashboard` as a whole. Prosopite skips a report when any frame of its
call stack matches, and RED's middleware is a frame of every request your app serves: that one
entry would silence Prosopite for your whole app.

Bullet needs no setting. It reports an association loaded a row at a time and eager loading that
goes unused, and it reports neither on RED's pages, jobs, batch actions or captures. It doesn't
report reading rows in batches.

### Older `load_defaults`

RED's models run the same statements whatever `load_defaults` your app is on. In an app on
`load_defaults` below 7.1, Rails validates a required `belongs_to` on every save by loading the
parent. RED's models validate theirs only when the key changes, as current defaults do.

### Anything Else

A repeated query that Prosopite or Bullet reports from a `rails_error_dashboard` frame, and that
is not in the table above, is a bug. Please
[open an issue](https://github.com/AnjanJ/rails_error_dashboard/issues) with the report's call
stack.

---

## Troubleshooting

### Query Still Slow?

1. **Check index usage:**
   ```sql
   EXPLAIN ANALYZE
   SELECT * FROM rails_error_dashboard_error_logs
   WHERE error_type = 'NoMethodError'
   ORDER BY occurred_at DESC
   LIMIT 50;
   ```

2. **Look for "Seq Scan"** in output (bad - not using index)
3. **Look for "Index Scan"** in output (good - using index)

### Index Not Being Used?

Possible causes:
1. **Table too small** - Indexes only help with 10K+ records
2. **Statistics out of date** - Run `ANALYZE table_name`
3. **Wrong query pattern** - Check if your WHERE matches the index columns
4. **Incompatible types** - Ensure column types match in queries

### Out of Disk Space?

Indexes consume disk space (typically 30-50% of table size):

```sql
-- Check index sizes (PostgreSQL)
SELECT
  indexname,
  pg_size_pretty(pg_relation_size(indexname::regclass)) as size
FROM pg_indexes
WHERE tablename = 'rails_error_dashboard_error_logs';
```

**Solution:** Drop unused indexes or increase disk space

---

## Best Practices

1. **Always use composite indexes** for queries with WHERE + ORDER BY
2. **Put high-selectivity columns first** in composite indexes
3. **Use partial indexes** (PostgreSQL) for filtered queries
4. **Monitor index usage** and remove unused indexes
5. **Run ANALYZE** after bulk imports
6. **Use connection pooling** with proper size based on concurrency

---

## Additional Resources

- [PostgreSQL Indexing Best Practices](https://www.postgresql.org/docs/current/indexes.html)
- [MySQL Index Optimization](https://dev.mysql.com/doc/refman/8.0/en/optimization-indexes.html)
- [Rails Indexing Guide](https://guides.rubyonrails.org/active_record_migrations.html#creating-indexes)
