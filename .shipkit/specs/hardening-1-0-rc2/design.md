# Design: 1.0 hardening (1.0.0-rc.2)

## Approach
Ten small workstreams, each its own pull request, in the order of `tasks.md`. The two that change what 1.x
freezes (grouping v2, the grouping window) go first. Two spikes come before the code they decide: S1 (host
conditions) by 2026-12-04, and S2 (silent failures). Neither spike changes product code; each writes its
evidence to `.shipkit/research/` and amends this spec.

Constraints that hold for every decision (`.shipkit/product.md`, `.claude/skills/host-app-safety/`):
- Never raise into the host, never block a request, always re-raise the original exception.
- Budgets: capture < 5 ms before the response, storm check < 15 µs. Every capture-path pull request runs
  `bin/benchmark`, and its numbers go in the pull request body.
- Anything new on the request path can be switched off by config.
- Migrations are replay-safe and additive.

Facts this design rests on, all checked on 2026-11-20 at `4afd12db`:
- The fingerprint is computed in three places, each through `ErrorHashGenerator.opaque_identity`:
  - sync capture: `ErrorHashGenerator.call`, via `log_error.rb:545`
  - async capture: `LogError.capture_identity_parts`, `log_error.rb:318-337`
  - the storm gate: `storm_protection/gate.rb:235-240`
  `FlushStormCounts#canonical_hash` (`flush_storm_counts.rb:480-497`) recomputes from the buffered parts
  only when no digest was buffered.
- Open groups are matched on `occurred_at >= 24.hours.ago` in three places:
  - `find_or_increment_error.rb:87` (the lookup)
  - `find_or_increment_error.rb:361` (the duplicate-create retry)
  - `flush_storm_counts.rb:462` (the storm flush)
- One cooldown claim (`last_notified_at`, `notification_throttler.rb:56-68`, `:215-225`) is taken per
  notification. `ErrorNotificationDispatcher` then enqueues one job per channel
  (`error_notification_dispatcher.rb:48-73`). Every channel job catches every error itself, so the
  `retry_on StandardError, attempts: 3` in `application_job.rb:20` never runs for them.
- Rails' controller-level `content_security_policy` edits a per-request copy of the host's policy
  (actionpack 8.0.4: `metal/content_security_policy.rb:40-52`, `:82-84`; `http/content_security_policy.rb:187-189`).
- Trusted-publishing pushes are not held to `rubygems_mfa_required`. In rubygems.org (`master`), the check
  passes whenever the key isn't a user's (`app/models/pusher.rb:60`: `!api_key.user? || owner.mfa_enabled?`),
  and a trusted publisher's key isn't (`app/models/api_key.rb:79-85`, `:91-102`). The release runs on
  trusted publishing (`.github/workflows/release.yml:131-154`). A manual `gem push` with a user key will
  need MFA.

## Decision: The v2 fingerprint recipe   (→ REQ-1, REQ-2, REQ-3, REQ-4)

**Context.** v1 hashes the absolute path of the first frame without `/gems/` in it
(`error_hash_generator.rb:146-151`). Reproduced on 2026-11-20:
- one file under two release directories gave two hashes (`ebbad6e0…`, `85137a4c…`);
- `u.nme` and `u.emial` gave one hash, because the message normaliser turns both quoted names into `''`
  (`:135`);
- `Integer("abc")` was hashed on `<internal:kernel>`.

**Alternatives.**
1. The path relative to `Rails.root`, plus the line number.
2. The path relative to `Rails.root`, plus the frame's method name (`base_label`), plus `NameError#name`
   when the exception is a `NameError`.
3. Keep v1 and document `custom_fingerprint` as the fix.

**Case for 2.**
- A method name survives edits above it, which a line number doesn't, so a group doesn't split on every
  unrelated change to the file.
- `NameError#name` is exactly the part the normaliser threw away. Adding it back splits typos without
  touching the normaliser, which every path shares.
- The maintainer chose it on 2026-11-20.

**Case against 2.**
- Two bugs in one method that raise the same class with the same normalised message still merge.
  Line numbers would split them.
- Renaming a method starts a new group.
- `base_label` drops the block depth, so `block in foo` and `foo` share a group, on purpose.

**Decision.** Option 2. The digest input becomes:
`error_class | normalised_message | "<relative_path>#<base_label>" | name:<NameError#name> | controller | action`.

The `name:` part appears only for a `NameError`, and has its digits replaced with `N` like the message.

The frame is the first location that passes all of these:
- its path is not under `/gems/`;
- it doesn't start with `<internal:`;
- it isn't under `RbConfig::CONFIG["rubylibdir"]`.
- **Amended 2026-11-20, before T3:** the frame after it doesn't have the same path and line. A C method (`Hash#fetch`,
  and on Ruby 4.0 `Kernel#Integer`) is reported at its caller's file and line, and comes first. Without this
  rule, its name stands in for the app method. Checked on Ruby 3.3.14, 3.4.5 and 4.0.10:
  - `load_user` and `load_order`, each calling `fetch`, both gave `fetch`;
  - on 4.0, `parse_a` and `parse_b`, each calling `Integer`, both gave `Integer`.

  With this rule, all four gave their own method. When every remaining frame matches the next, the last one is
  used. Known false positive: a method that calls itself on one line is reported as its caller.

The path is made relative by removing whichever of `Rails.root.to_s` and `Rails.root.realpath.to_s` it
starts with, so a symlinked `current` and a real `releases/<ts>` both work. A path outside `Rails.root`
stays as it is.

When there are no `backtrace_locations` (a backtrace set from strings), the same rule parses
`path:line:in 'label'`.

**Falsifiability.** We would reverse this if, within 60 days of 1.0.0, two or more issues report distinct
bugs merging in one method that line numbers would have separated.
**Fired-if.** manual

## Decision: Rows grouped under v1 keep their occurrences   (→ REQ-5, REQ-6)

**Context.** Every open group a host has today carries a v1 hash. A recipe change that ignores them
starts a fresh group, and sends a fresh "new error" alert, for every live error on the first capture
after the upgrade. The raw data needed to recompute v2 for old rows (the full message, the backtrace
locations) isn't stored, so old rows can't be rehashed.

**Alternatives.**
1. Dual lookup. Each capture carries both identities. The lookups match `error_hash IN (v2, v1)`,
   preferring v2. A row found by its v1 hash gets the v2 hash in the same locked update.
2. A migration that rehashes every row from what is stored (the truncated backtrace, the redacted
   message).
3. A `fingerprint_version` column, and two parallel lookups keyed by version.

**Case for 1.**
- No migration and no new column.
- A live group moves to v2 on its next occurrence and is never split.
- Groups that never recur keep v1 and age out under retention.
- The fallback is one `IN` clause, removed in 2.0.

**Case against 1.**
- Every capture computes two digests. That costs microseconds, and the benchmark will show it.
- Two v1 groups that differed only by release directory stay two rows: only the current directory's one
  is matched again, and the other ages out.
- 1.x carries the fallback code until 2.0.

**Decision.** Option 1.
- Each capture carries `_identity` (v2), `_identity_v1` (v1) and `_identity_version: 2`.
- A job with no `_identity_version` was enqueued by rc.1 or earlier, so its `_identity` is v1 and it is
  completed as v1 (REQ-6).
- `custom_fingerprint` gets no v1 (REQ-7).
- If storing the v2 hash raises `RecordNotUnique`, the row keeps v1 and the capture is still counted.
- `docs/PUBLIC_API.md` names the recipe as stable for 1.x (REQ-8). `.shipkit/decisions/0010` records it
  project-wide.

**Falsifiability.** We would reverse this if `bin/benchmark`'s capture median rises by more than 0.2 ms
against rc.1 on the same runner.
**Fired-if.** manual

## Decision: One identity function, and the storm gate's hot path   (→ REQ-1 to REQ-6)

**Context.** The three call sites build the identity separately today. The storm gate runs per capture
during a storm, inside a 15 µs budget.

**Alternatives.**
1. One `ErrorHashGenerator.identities(exception, context)` returning
   `{ v2:, v1:, custom: }` for all three call sites. The storm gate computes v2 per capture, and v1 only
   when it creates a new buffer entry. The entry stores v1 beside v2.
2. Each call site computes both identities inline.

**Case for 1.**
- One place to get the recipe right, and one place for 2.0 to delete v1.
- The storm gate's per-capture cost stays one digest. A storm is many hits on few fingerprints, so v1
  is computed a handful of times.

**Case against 1.** A buffer entry gains a field, so `CountBuffer` and `FlushStormCounts` change. Buffers
written by rc.1 hold no v1. They flush through `opaque_identity` as v1, the same rule as REQ-6.

**Decision.** Option 1.
**Falsifiability.** We would reverse this if `bin/benchmark`'s storm-check median exceeds 15 µs with it.
**Fired-if.** manual

**Fired 2026-11-21, on PR #375's CI; amended with the maintainer's yes.** With v2 computed per event, the storm
check read 14.68 to 15.47 µs on CI's AMD EPYC 7763 runner (shedding and breaker open; two runs, the second
failing), against 10.59 to 10.85 µs for 1.0.0-rc.1 (`a1539361`) on the same runner type. Locally (M3 Max) the
rise was 1.5 µs, the same 35-40%. The cause is REQ-2's same-line rule: on the benchmark's 63-frame one-line
recursion, v2's frame walk visits every frame (2.36 µs, against 0.91 µs for v1's identity, which stops at the
first frame).

**Amendment.** The gate no longer computes v2 per event. It keys each event on
`error_class | normalised_message | "<absolute path>:<line>" of the first kept frame | name:<NameError#name> |
controller | action` (`ErrorHashGenerator.gate_source`), digested with the custom fingerprint or environment as
before. The first kept frame follows REQ-2's skips but not its same-line walk, so this costs what rc.1's
identity did. v2 and v1 are computed once, in the exemplar, when the buffer stores a new entry.
- The key is at least as fine as v2: its other parts are v2's, and two events whose first kept frame has the
  same path and line end the same-line walk on the method that owns that line, so they share a v2 identity.
  Counts never merge across v2 groups.
- One v2 group raising at several lines gets one buffer entry per line. Each flushes onto the same row, so
  counts stay exact, but the per-fingerprint full-capture allowance during a storm (`fingerprint_buckets`)
  becomes per line rather than per group.
- Rejected: a cheaper same-line walk (about 0.5 µs saved locally, leaving tenths of a µs on the 7763 runner),
  and a higher budget (a host-safety limit).

**Falsifiability (amended).** We would reverse the amendment if two v2 groups are found sharing a buffer entry, or
if `bin/benchmark`'s storm-check median on CI's slowest runner is still above 15 µs with it.

## Decision: Match an open group by its last occurrence   (→ REQ-9, REQ-10, REQ-11)

**Context.** An open error that keeps happening starts a new row once it is 24 hours past its first
occurrence (reproduced: two rows after 25 h). The new row takes the "new error" path: a first-occurrence
notification, `on_error_logged`, and triage reset to "new". `group_window` (a UTC day bucket) lets the
unique index tell a deliberate new group from a racing duplicate
(`20260915000001_add_group_identity_unique_index_to_error_logs.rb`).

**Alternatives.**
1. Match on `last_seen_at >= 24.hours.ago`, falling back to `occurred_at` for legacy rows with a NULL
   `last_seen_at`.
2. Keep `occurred_at`, and document the daily rollover as frozen behaviour.
3. No window: one open group per fingerprint until it is resolved.

**Case for 1.**
- A chronic error stays one row with one triage state for as long as it keeps happening.
- A new group starts only after 24 quiet hours, which is a real "it came back".
- The index still holds: a new group needs 24 quiet hours, so it is created at least a day after the
  old group's creation day, in a different `group_window`.

**Case against 1.**
- "New errors today" counts fewer rows than before.
- Per-occurrence context refresh (`REFRESHED_CONTEXT`) now covers a group's whole life, not just its
  first day.
- An error that recurs every 23 hours for a year is one row. That is the point, but it's a visible
  change.

**Decision.** Option 1, applied at all three lookups:
`last_seen_at > :cutoff OR (last_seen_at IS NULL AND occurred_at > :cutoff)`.
Amended 2026-11-21, during T7: the record said `>=`, but REQ-10 starts a new group when the last
occurrence is "24 hours old or more", so a group last seen exactly 24 hours ago must not match. One
definition, `FindOrIncrementError.within_group_window`, serves all three lookups.

`clamped_group_time` stays: it still keeps a backdated `occurred_at` inside the window for legacy rows.
Option 3 was rejected because it changes reopen semantics and the unique index.

**Falsifiability.** We would reverse this if `EXPLAIN` of the lookup on PostgreSQL stops using an index
that leads with `error_hash` (`index_rails_error_dashboard_error_logs_on_error_hash` or
`index_error_logs_on_hash_resolved_occurred`, `spec/dummy/db/schema.rb:232-234`) because of the OR.
**Fired-if.** manual

## Decision: Host conditions are decided by spike S1   (→ REQ-17 to REQ-22)

**Context.** Three failures were reproduced on SQLite, Rails 8.0.4:
- a capture inside a host transaction that rolled back was lost;
- a capture inside `while_preventing_writes` was lost;
- a starved pool (`checkout_timeout` 2 s) blocked the reporting thread for 4.01 s and stored nothing.

The two waits are `find_or_create_application` and its fallback (`log_error.rb:899-904`).

**Alternatives** (the spike tries each on SQLite, PostgreSQL 16 and MySQL 8, under Rails 7.2, 8.0 and
8.1, in sync mode and in async mode with Solid Queue on the same database):
1. RED writes through its own small connection pool: an abstract class with `connects_to` the host's
   database configuration, a pool of 1-2 and a short `checkout_timeout`.
2. Transaction-aware writes on the shared connection. Inside an open host transaction, the write waits
   for the transaction to end, through Rails 7.2's transaction callbacks, and is written after a rollback
   too. A prevented write runs under `connected_to(role: :writing)`.
3. Hand the write to a bounded background thread with its own connection checkout.

**Case for running the spike first.**
- Option 1 would fix all three findings with one mechanism, but it adds 1-2 database connections per
  process. That matters on PostgreSQL plans with tight connection limits.
- Whether `while_preventing_writes` reaches a separately connected class is unverified.
- Async mode adds a fourth case: a job enqueued inside a transaction that rolls back is dropped when
  the queue shares the database.

**Case against.** The spike costs about two days before any fix. If it overruns 2026-12-04, these fixes
miss rc.2 and ship in rc.3, as the intake decided.

**Decision.**
- Spike S1 first. It writes `.shipkit/research/host-conditions-spike.md`: a table of mechanism by
  database by Rails version by mode, the extra connections, the capture-time change, and the config
  switch.
- This spec is then amended with the chosen option as its own decision record.
- Until the amendment, the switch, the timeout and the held-pool setup are the provisional terms in
  `spec.md` (Host conditions): `isolate_capture_writes` (default true) and `capture_connection_timeout`
  (0.1 s). Both are config names frozen at 1.0, so the amendment confirms them or renames them before
  rc.2.
- REQ-21 doesn't wait for the spike. On `ActiveRecord::ConnectionTimeoutError` (or any
  `ActiveRecord::ConnectionNotEstablished`), `find_or_create_application` re-raises instead of trying
  `Application.first`, so the capture gives up after one wait.

**Falsifiability.** We would skip the spike if one option passes all four cases on all three databases in
the first day.
**Fired-if.** manual

**Outcome (2026-11-20).** The spike ran and finished on its first day, so the condition above is moot. Option 2
passed every case; the next record holds the decision. This record stays as the plan the spike followed.

## Decision: Captures wait for the host's transaction, on the shared connection (from spike S1)   (→ REQ-17 to REQ-20, REQ-22, REQ-51 to REQ-53), REQ-63

**Context.** Spike S1 (`.shipkit/research/host-conditions-spike.md`) ran each option on SQLite, PostgreSQL 16,
MySQL 8.4 and MySQL 26.10, under Rails 7.2.4, 8.0.5.2 and 8.1.4.1, in sync mode, async mode with Solid Queue on the
same database, and async mode inside a request. All of it was reproduced. What rc.1 does:
- **Lost, with no log line:** a capture in a rolled-back transaction or savepoint, in every cell, sync and async
  outside a request. On Rails 7.2 the async job is dropped after Rails has already marked it enqueued.
- **Lost, with a log line:** a capture under `while_preventing_writes` or a reading role, in every cell, on
  "Lock query".
- **Blocked on a held pool:** 4 s sync, 6 s async outside a request, 6 s after the response in a request, and
  10 s with a separate error database, at a `checkout_timeout` of 2 s.

**Alternatives.**
1. RED's own pool through `ErrorLogsRecord.connects_to` (pool 2, timeout 0.1 s), with or without wrapping each
   capture in `ErrorLogsRecord.connected_to(role: :writing, prevent_writes: false)`.
2. The shared connection, in three parts:
   - Inside an open host transaction, the capture waits for that transaction's `after_commit` or
     `after_rollback` (public API in Rails 7.2+). It checks again after each one, so a savepoint waits for its
     parent.
   - The sync write runs under `ActiveRecord::Base.connected_to(role: :writing, prevent_writes: false)`, and
     leases RED's pool and the host's with a wait of at most `capture_connection_timeout`.
   - The async enqueue gets the same, leasing only the host's pool.
3. A bounded in-process worker thread that writes or enqueues the async payload.

**Case for 2.**
- **It is the only option that kept every case.** That's 7 transaction and write-prevention cases in all 36 runs
  (12 cells × 3 modes), with a separate error database too.
- **The held-pool wait becomes one bounded wait:** 0.10 to 0.11 s sync, and after the response in a request.
- **It adds no database connection**, against +2 per process for option 1 (5 → 7, counted by the server), and
  about 2 µs per capture.
- **Async capture is fixed too.** The enqueue waits for the transaction, which neither option 1 nor rc.1 does.
- **It keeps sync capture synchronous.** The write still happens before the request returns.

**Case against 2.**
- **The write moves to the transaction's end.** A capture inside a long transaction is stored late, and lost if
  the process dies first. rc.1 would lose that one too: its INSERT was inside the same uncommitted transaction.
- **It holds a closure per capture until the transaction ends.** A storm inside one transaction would grow that
  list without the cap in REQ-52.
- **The bounded lease relies on a private pool method** (`connection_lease`; Rails has no public
  "lease with a timeout").
- **In a reading role the write goes to the writing database.** In a multi-region setup with a far writer, that
  is a round trip on the request (sync capture). Not measured: there was no remote database. rc.1 drops the
  capture instead.

**Why not 1 or 3.**
- **Option 1 on SQLite** loses every capture inside a host write transaction, including one that commits, and
  on Rails 8.0 and 8.1 the caller waits 5 s first. It doesn't help async capture at all.
- **Option 3:**
  - On SQLite under Rails 7.2 it lost captures, and in async mode stalled the host's own transaction for 5.44 s.
  - With pool size equal to thread count, Rails' default, it dropped 2 of 5 captures.
  - A first version looped through `executor.wrap` and `Rails.error`.
  - Its queue is lost on exit.

**Decision.** Option 2, accepted by the maintainer on 2026-11-20 with both names, the reading-role write and the
private-lease fallback.
- **The deferral sits after the ignore filter and the storm gate,** at the branch between sync and async in
  `LogError.call`, so count-only storm events never wait.
- **At most 100 captures wait per transaction** (REQ-52). Further ones are dropped.
- **A deferred capture is stamped with the time it was reported** (REQ-51), through the same `_captured_at` the
  async path uses (`log_error.rb:170`).
- **The guard lives in a new service,** `Services::CaptureWriteGuard`: `defer(&blk)`, `allow_writes(pools, &blk)`
  and `lease(pool, timeout, &blk)`. `LogError` calls it at the entry, around `#call`, and around `enqueue_async`.
- **The lease falls back when the private method is missing.** It uses `ConnectionPool#checkout(timeout)` and
  sets the private `connection_lease` only if `respond_to?(:connection_lease, true)`. Otherwise it falls back to
  the pool's own wait (rc.1's behaviour) and logs once at debug. `host_conditions_spec.rb` pins it on 7.2, 8.0
  and 8.1.
- **Names, both kept:**
  - `isolate_capture_writes` (default `true`): with `false`, there's no deferral, no write-allowance and no
    lease, so rc.1's behaviour (REQ-22);
  - `capture_connection_timeout` (default `0.1`): the lease's wait.
- **REQ-21 (T13) still lands separately.** With the lease, the application lookup can't reach a second wait,
  but with `isolate_capture_writes = false` it still can.

**Falsifiability.** We would revisit this if T30's `bin/benchmark` capture median is more than 0.2 ms above rc.1's,
or if, after 1.0.0, two or more issues report a capture stored late or lost because it waited for a long host
transaction.
**Fired-if.** manual

**Amendment (2026-11-25, T30, with the maintainer's yes).** Building T30 changed how the wait is bounded, and settled
four details the record left open.
- **Only what a step uses is bounded.** The record leased the host's pool around the async enqueue, and both RED's pool
  and the host's around the sync write. The spike ran Solid Queue on the host's database only. A probe in a scratch
  folder (Rails 8.1, SQLite, the host's pool held by other threads with a `checkout_timeout` of 1 s, the reported error
  that pool's own `ConnectionTimeoutError`) showed that lease losing two captures rc.1 keeps:

  | Case | rc.1's path | Lease the host's pool (the record) | Bound what the step uses (now) |
  |---|---|---|---|
  | async, a queue that needs no database (the test adapter, as Sidekiq) | enqueued, 10.5 ms | lost after 102.9 ms | enqueued, 8.4 ms, no checkout |
  | async, a queue in the host's database | lost after 2,015 ms | lost after 107.5 ms, 1 checkout | lost after 105.0 ms, 1 checkout |
  | sync, a separate error database | stored, 109 ms | lost after 105.9 ms | stored, 104.8 ms, 1 checkout of RED's pool |
  | sync, a shared database | lost after 1,009 ms | lost after 105.9 ms, 1 checkout | lost after 105.9 ms, 1 checkout |

  Read, not run: Solid Queue's installer writes `config.solid_queue.connects_to = { database: { writing: :queue } }`
  (solid_queue 1.7.2, `install_generator.rb:20`), so in Rails 8's production setup the queue writes through a pool of
  its own, which leasing the host's pool never bounded.

  So `lease(owner)` now sets a bound for the thread that `CaptureWriteGuard::CheckoutBudget`, a `prepend` on
  `ConnectionPool#checkout`, applies to every checkout made while the step runs. With an owner it also holds one
  connection of that pool through the public `with_connection`. The prepend is installed the first time a lease runs,
  so with `isolate_capture_writes = false` it never is; outside a lease it reads one value. No private method is used,
  so the `connection_lease` fallback is gone, and the case against's "relies on a private pool method" becomes "RED's
  code sits in every connection checkout of the host process". A checkout that runs out of time during the enqueue no
  longer falls back to a sync write, which would be a second wait (REQ-20). spec.md's "pools a capture writes
  through" term follows.
- **RED's own capture job isn't guarded** (maintainer, 2026-11-24). The worker (`worker: true`) re-raises a connection
  timeout for `retry_on`. Under the guard it would give up after the capture's timeout and finish without storing
  anything. It keeps rc.1's wait and retry.
- **A capture that waits is snapshotted when it is reported** (maintainer, 2026-11-24): `_captured_at`, and
  `_serialized_breadcrumbs` and `_serialized_system_health` when those features are on. Harvesting breadcrumbs empties
  the thread's buffer, so a capture written at the commit would get the transaction's later queries, and a second one
  in the same transaction an empty trail. A capture that doesn't wait does no extra work.
- **The limit counts waiting captures in a per-thread weak map** (`ObjectSpace::WeakMap`, Ruby 3.3+). When a host
  `after_commit` callback raises before RED's, Rails never runs the rest. A counter would then stay full and drop every
  later capture on that thread; a weak map lets the lost ones be collected.
  Amended 2026-12-07 (T43, REQ-76, with the maintainer's yes): collection waited on the garbage collector, so
  `CaptureWriteGuard::TransactionEnd` is prepended to Rails' `TransactionManager` the first time a capture waits.
  After each commit or rollback, if no transaction RED can wait on is open on the thread, the thread's waiting
  captures are forgotten: each has run or is lost. "Forget those whose own transaction closed" was the first plan
  and is wrong: a savepoint that commits hands its callbacks to the transaction around it, so it closes while
  they still wait (probed). Rails 7.2 and 8.0 keep no link from a savepoint to its parent, and the
  `transaction.active_record` event never fires for a transaction that ran no SQL. The weak keys stay, for a
  Rails without the two methods. Fired-if: a host issue traced to the hook.
- **Three kinds of test pass on rc.1, by design.** REQ-53's request-thread check passes on rc.1, which never took a
  connection on the request thread; it fails when the bound is put around `call_async`. The no-database queue, the
  separate database with only the host's pool dry, and RED's own job pass on rc.1 too; they fail against the lease
  this amendment replaced, and against a guard on the worker.

**Amendment (2026-11-26, T30, with the maintainer's yes).** A queue adapter that runs the capture job on the
reporting thread broke REQ-19 and REQ-20, on rc.1 too. Under `:inline` the job runs inside `perform_later`. When its
write fails on a store error (the pool run dry, the table missing) it raises for `retry_on`, and `retry_on` schedules
a retry through the adapter's `enqueue_at`, which `:inline` (like Resque without a scheduler, Sneakers and
queue_classic) answers with `NotImplementedError`. That is a `ScriptError`, so it passed every `rescue => e` on the
way out, and Rails' own `ErrorReporter` rescues only `StandardError` from a subscriber (activesupport 7.2.4, 8.0.5.2
and 8.1.4.1). A probe (Rails 8.1, SQLite, async, `:inline`, pool held with a `checkout_timeout` of 1 s) had it reach
the caller of `LogError.call`, and of `Rails.error.report(e, handled: true)`, on rc.1 and on this branch:

| Store | rc.1 | T30 before this amendment | T30 now |
|---|---|---|---|
| the pool run dry | raised after 4.15 s | raised after 0.32 s | dropped, one bounded wait (0.11 to 0.12 s once warm) |
| the table missing | raised after 0.12 s | raised after 0.13 s | dropped |

- `AsyncErrorLoggingJob#retry_job` rescues `NotImplementedError`: a retry that can't be scheduled makes the attempt
  the last one, and the capture is dropped with one log line, as `Concerns::TransientDelivery` does for the
  notification jobs (PR 5). With a scheduler-less adapter in a worker process the job now finishes instead of
  failing there.
- The two outer layers, `LogError.call` and `ErrorReporter#report`, rescue `StandardError, ScriptError`, as
  `CaptureWriteGuard.resume` already did.
- Not changed: seven other jobs enqueued from capture code (the issue-tracker jobs, `NotificationBurstSummaryJob`,
  `BaselineAlertJob`, `StormFlushJob`, `StormNotificationJob`, `SwallowedExceptionFlushJob`,
  `RackAttackFlushJob`) share `ApplicationJob`'s `retry_on` without the guard. Not probed; left to PR 11 (T33).

**Amendment (2026-11-27, T36, with the maintainer's yes): every RED job, not only the capture job.**
- **Context.** Read on `8ccdc73b`, before T36's tests reproduce it. Ten other jobs are enqueued from capture code.
  Six of them can raise into `ApplicationJob`'s `retry_on`, which then schedules a retry through `enqueue_at`:
  - the four issue-tracker jobs, which re-raise any failure; `CreateIssueJob` also raises on a failed result;
  - `StormFlushJob`, on a store error or a flush that wrote nothing;
  - `BaselineAlertJob`, only when `ErrorLog.find_by` raises.

  The other four can't: `NotificationBurstSummaryJob` and `StormNotificationJob` rescue every failure in
  `perform`, and so do the commands behind `SwallowedExceptionFlushJob` and `RackAttackFlushJob`. Under
  `:inline` a retry that can't be scheduled raises `NotImplementedError` out of `perform_later`. T30's outer
  layers stop it on most paths, but by then the rest of that capture is skipped, and the line names
  `NotImplementedError`. One path had no such layer: `LogError.enqueue_after_response` rescued only
  `StandardError`, and under `:inline` the capture job runs inside the server's `rack.response_finished`
  callback.
- **Alternatives.**
  1. A `retry_job` override on each of the six jobs, as `AsyncErrorLoggingJob` and `TransientDelivery` have.
  2. One `retry_job` on `ApplicationJob` that rescues `NotImplementedError` and calls a hook,
     `retry_unschedulable(error)`, that ends the attempt with one line. `TransientDelivery` overrides the hook
     instead of `retry_job`.
  3. Leave it to rc.3.
- **Case for 2.**
  - One place covers every RED job, including one added after 1.0.
  - The two existing overrides go: `TransientDelivery`'s becomes a hook override, and `AsyncErrorLoggingJob`'s
    isn't needed, because the default line says what it said. No job can forget the guard.
  - Rescuing on `ApplicationJob` while `TransientDelivery` kept its own `retry_job` would break PR 5: its
    override calls `super` and relies on `NotImplementedError` reaching it to release the notification claim. With
    the hook, the release runs from `TransientDelivery#retry_unschedulable`.
- **Case against 2.**
  - It moves PR 5's and T30's tested paths onto a new hook, so their tests must still pass unchanged in what they
    assert.
  - A job that needs another answer must know the hook exists. A subclass `retry_job` that rescues
    `NotImplementedError` after `super` would never see it.
- **Why not 1 or 3.** Option 1 is six copies of the same rescue, and the seventh job forgets it. Option 3 leaves
  hosts on `:inline` with a raise RED can stop, and host safety outranks the deadline.
- **Decision.** Option 2. `LogError.enqueue_after_response` also rescues `StandardError, ScriptError`, as T30's
  other last layers do.
- **Reproduced (2026-11-27, T36's test on the code before the fix,** with the adapter's `enqueue_at` stubbed to raise
  `NotImplementedError` and each job run through `perform_enqueued_jobs`): each of the six jobs raised it out of
  `perform_later`. So did `retry_job` on 14 of the 21 job classes in `app/jobs`; the 7 that didn't were
  `AsyncErrorLoggingJob` and the six `TransientDelivery` jobs. A sync capture whose `CreateIssueJob` failed that
  way returned `nil` from `LogError.call` and skipped its instrumentation events, and
  `enqueue_after_response` let the error out. After the fix: none of these, and the notification jobs still
  hand back their claim.
- **I would reverse this if** a host reports, after rc.2, an exception from a RED job's retry reaching its code:
  that would mean one hook doesn't cover every path, and the per-job overrides of option 1 are needed after all.

## Decision: Notifications retry transient failures and release the claim   (→ REQ-29 to REQ-33)

**Context.**
- Every channel job catches every error itself, so a timeout loses the alert.
- The claim is taken once per notification, before the jobs are enqueued, and nothing undoes it.
- The webhook job posts every URL in one job (`webhook_error_notification_job.rb:22-24`).
- Webhook posts carry `X-Error-Dashboard-ID`, the error's id, but no per-delivery id
  (`webhook_delivery.rb:63-68`).

**Alternatives.**
1. Each channel raises a `TransientDeliveryError` on a timeout, a refused or reset connection, a DNS
   failure, HTTP 429, HTTP 5xx, or an SMTP 4xx. Each job declares
   `retry_on TransientDeliveryError, wait: :polynomially_longer, attempts: 3`, and the block that runs
   when retries are used up releases the claim. The webhook dispatch enqueues one job per URL. The
   delivery id is a digest of the job's `job_id` and the URL.
2. The same, but the webhook job keeps all its URLs, so a retry re-posts every URL.
3. A delivery table recording each send's state.

**Case for 1.**
- Rails keeps `job_id` across `retry_on` retries, so the delivery id is stable with no new job argument.
  `retry_job` enqueues `dup` (activejob `exceptions.rb:151-156`), and `@job_id` is set only in
  `initialize` (`core.rb:95`).
- One job per URL means a retry only re-posts the URL that failed.
- The subclass's `retry_on` is registered after the base class's, so Rails checks it first (lesson
  2026-09-15: rescue handlers resolve in reverse order).
- Option 3 adds a table and a write per send.

**Case against 1.**
- Releasing the claim lets the next occurrence notify every channel again, including the ones that
  succeeded, so receivers see duplicates. That is at-least-once by definition.
- A job enqueued before the upgrade has no claim time, so its failure releases nothing.
- One job per URL multiplies jobs by the number of URLs.

**Decision.** Option 1.
- The claim is released only if `last_notified_at` still equals the claim time the job was given (a new
  optional job argument), so a newer claim is never undone.
- The in-process claim (no column, `notification_throttler.rb:227-238`) is not released. It lives in
  another process.
- `X-Error-Dashboard-Delivery` is added to the contract's headers. Decision 0005 allows new headers in
  1.x.
- `docs/WEBHOOKS.md` says delivery is at-least-once.
- **Amended 2026-11-23, in T15, with the maintainer's yes:** the webhook job is given
  `WebhookDelivery.url_digest(url)`, not the URL, and finds the URL in `webhook_urls` when it runs. A URL
  can carry a token, and Active Job logs a job's arguments on enqueue and keeps them in the queue store. A
  URL removed from `webhook_urls` before the job runs is not posted.
- **Amended 2026-11-23, in T14:** when the queue adapter can't schedule a retry (`:inline`, and Resque
  without a scheduler, Sneakers, queue_classic raise `NotImplementedError` from `enqueue_at`), the attempt
  counts as the last: log, release the claim, finish. `NotImplementedError` isn't a `StandardError`, so it
  passed every rescue on the capture path and reached the host. The pre-commit chaos run caught it.

**Falsifiability.** We would reverse the claim release if, after 1.0.0, two or more issues report
duplicate alerts on channels that had succeeded.
**Fired-if.** manual

## Decision: CreateIssueJob decides on retries from a result code   (→ REQ-34, REQ-35)

**Context.**
- A failed result is counted at `create_issue_job.rb:35`, raised, and counted again by the `rescue` at
  `:43`.
- The no-retry check at `:38` matches English text against a translated message, so in German it retries
  "already linked".

**Alternatives.**
1. `CreateIssue` returns `code: :already_linked | :not_configured | :failed`, and the job branches on
   `code`. A raised error is counted only in the `rescue`.
2. Compare against the translated strings.

**Case for 1.** It works in any locale, and the code can't drift from the copy.

**Case against 1.** `CreateIssue`'s return value gains a key, and any caller reading only `:error` still
works.

**Decision.** Option 1.
- **Amended 2026-11-23, in T16, with the maintainer's yes:** two more codes. `:created` on success, and
  `:not_found` when the error was deleted. `CreateIssue` rescues `RecordNotFound` itself, so the job's
  `discard_on RecordNotFound` never saw it, and a deleted error was retried three times. `:not_found` is not
  retried, like `:already_linked` and `:not_configured`. Every failed result still counts one failure.
- **Found in T16:** the command's messages follow `dashboard_locale` (`Translation#red_t` reads
  `Current.locale_or_default`), not `I18n.locale`. Under `I18n.with_locale(:de)` alone they stay English and
  the old text check passes, so the test also sets `dashboard_locale = "de"` and checks the message is German.
**Falsifiability.** No clear reversal condition identified: option 2 is wrong in any non-English locale.
**Fired-if.** manual

## Decision: The audit actor setting and how "unverified" is stored   (→ REQ-36 to REQ-39)

**Context.**
- `resolved_by_name`, `assigned_to` and `muted_by` come from free-text form fields
  (`_modals.html.erb:15`, `:54`, `:167`).
- There is no history table. Workflow comments credit the assignee, not the actor
  (`snooze_error.rb:36`, `update_error_status.rb:38`).
- Basic auth knows one shared username. `authenticate_with` returns true or false, not a user.
- The setting's name is frozen at 1.0 (decision 0008).

**Alternatives for the setting.**
1. `config.dashboard_actor`, a lambda run with `instance_exec` in the dashboard controller, like
   `authenticate_with`: `-> { current_user&.email }`.
2. `config.dashboard_actor`, given the request: `->(request) { … }`.
3. Make `authenticate_with` return the user.

**Alternatives for storage.**
1. Three nullable boolean columns: `resolved_by_verified`, `assigned_to_verified`, `muted_by_verified`.
2. A new `error_events` audit table: action, actor, verified, time.

**Case for setting 1 with storage 1.**
- `instance_exec` matches `authenticate_with`, which hosts already write, and reaches `current_user`
  directly.
- Changing what `authenticate_with` returns would break every host using it.
- Three nullable columns are a cheap additive migration on every database.
- NULL is honest for old rows: they were typed, so they show as unverified.
- A full audit table is a feature, which decision 0002 keeps after 1.0.

**Case against.**
- Three columns where one table would scale to more actions.
- A later audit table will duplicate them.

**Decision.** Setting 1, storage 1.
- `dashboard_actor` returns a string or nil.
- If it raises, the typed name is kept as unverified, and the action still completes (REQ-38).
- The issue-tracker webhook's `"Webhook"` actor counts as verified, because the request is signed.
- On the error page (`_sidebar_metadata.html.erb:167-174`, `:242-243`, `:263-266`), a name whose
  `*_verified` is not true is followed by `<span class="red-actor-unverified">` holding the locale key
  `red.workflow.unverified` ("unverified" in English). The key is added to every locale file, as the
  i18n check requires.

**Falsifiability.** We would replace the columns with an audit table if a 1.x feature needs to record a
fourth action's actor.
**Fired-if.** manual

**Amendment (2026-11-28, before T20, with the maintainer's yes): resolving and muting only.** (→ REQ-36 to
REQ-39, REQ-67 to REQ-69)
- **Context.** Read on `4af038d2`.
  - `assigned_to` names the assignee. The form says "Assign To" and "Who should investigate this error?"
    (`_modals.html.erb:53-55`, `en.yml` `red.errors.modals.assign`), the sidebar says "Assigned To", and
    snooze and status comments are written in the assignee's name. Recording the signed-in user in it would
    let users assign errors only to themselves.
  - The resolve form's name is required (`_modals.html.erb:15`) and the mute form's optional (`:167`). With
    the setting on, the typed name is ignored. The batch toolbar has Resolve and Delete, with no name field
    (`index.html.erb:267-279`); batch mute has no button.
  - The name goes further than the row: `MuteError` and `BatchMuteErrors` write a comment in its name, and
    `ResolveError` and `BatchResolveErrors` pass it to `Services::ResolutionCallbacks`. `CloseLinkedIssueJob`
    and `AuditLogPlugin` read `resolved_by_name` from the row. `UnmuteError` and `BatchUnmuteErrors` clear
    `muted_by`.
- **Alternatives for assigning.**
  1. Leave it out: the assignee stays as typed and carries no mark.
  2. Keep the assignee as typed and add `assigned_by` and `assigned_by_verified` for who assigned.
- **Case for 1.** The user story names resolving and muting. A record of who assigned is a new feature,
  which decision 0002 keeps until after 1.0.
- **Case against 1.** Who assigned an error stays unrecorded.
- **Decision.** Option 1.
  - Two columns: `resolved_by_verified` and `muted_by_verified`. The sidebar marks `:242-243` and
    `:263-266`, not the assignee at `:167-174`.
  - The controller runs the setting once per action, in a private method, with `instance_exec`, as
    `authenticate_with` runs. A blank answer counts as nil. A raise writes one line, as `authenticate_with`'s
    does, and the typed name is kept, unverified. The name is cut to 255 characters, MySQL's limit for the
    column.
  - With the setting on, the resolve and mute modals show "Recorded as the signed-in user" instead of the
    name field (REQ-67). The view checks only that the setting is set; it never runs the host's lambda.
  - The mute comment's author and the callbacks' `resolved_by` are the recorded name (REQ-68). Unmuting
    clears `muted_by_verified` with `muted_by` (REQ-69).
- **Falsifiability (amended).** We would replace the columns with an audit table if a 1.x feature needs to
  record a third action's actor.
  **Fired-if.** manual

## Decision: The dashboard's own content security policy   (→ REQ-42, REQ-43)

**Context.**
- The layout's script tags carry the nonce; its one `<style>` block doesn't, and its views carry 513
  inline `style` attributes.
- A host whose `style-src` uses a nonce blocks both: with a nonce present, browsers ignore
  `'unsafe-inline'`.
- No dashboard controller sets a policy today.

**Alternatives.**
1. Put the nonce on `<style>`. Add a controller-level `content_security_policy` to the dashboard's base
   controller that, only when the host has a policy, adds `style-src-attr 'unsafe-inline'` to that
   request's copy.
2. Docs only.
3. Move the 513 attributes into classes.

**Case for 1.**
- Rails clones the host policy per request, so pages outside the dashboard are untouched.
- `style-src-attr` loosens only attributes, not `<style>` elements or scripts.

**Case against 1.** Browsers without `style-src-attr` (older Safari) fall back to `style-src` and still
block the attributes. Option 3 fixes that but is out of scope (intake).

**Decision.** Option 1. With no host policy, nothing is added, so no new header appears. The request spec
checks both the header and the `<style>` nonce.
**Falsifiability.** We would do option 3 if an issue reports the dashboard unstyled under a host policy in
a browser that supports `style-src-attr`.
**Fired-if.** manual

**Amendment (2026-11-29, before T23, with the maintainer's yes).** A probe in headless Chrome
(`tasks/scratch/pr8/csp_probe_spec.rb`, log `csp_probe_before.log`) loaded the error page with its source
viewer under a host policy whose `script-src` and `style-src` carry a nonce, the pair Rails' generated
initializer suggests. It logged 79 violations: 2 refused `<style>` elements and 77 refused style
attributes, and the body font fell back to Times. Three things the decision above didn't cover:
- `errors/overview.html.erb:293` has a `<style>` of its own. REQ-42 now names every `<style>` on a dashboard
  page, and a scan of the views checks that each carries the nonce, as the `<script>` scan does.
- The highlightjs-line-numbers plugin adds a `<style>` from script, which no nonce reaches, and its rule
  draws the numbers (`.hljs-ln-n::before { content: attr(data-line-number) }`): the probe found
  `content: none` on every number cell. Alternatives: copy the rule into RED's `<style>` (the numbers come
  back, but the refused element logs a violation on every page and reaches the host's `report-uri`); allow it
  by hash in the dashboard's policy (a hash switches off the host's `'unsafe-inline'`, so RED would have to
  work out per request whether that is in force, through `default-src` and `style-src-elem`); or number the
  lines in RED's own inline script and drop the plugin. Decision: drop it. Its job is a short function: split
  highlight.js's output at line breaks, closing and reopening the spans a break falls inside, one row per
  line. One CDN dependency fewer.
- Rails' `content_security_policy` block falls back to `ActionDispatch::ContentSecurityPolicy.new` when the
  request has no policy (actionpack 7.2.4, 8.0.5.2 and 8.1.4.1, `metal/content_security_policy.rb:82-84`),
  which would add a header. The dashboard's block runs only `if:` the request has a policy.
The request spec stays. A system spec loads the error list, the overview and the error page under that
policy and expects no violation, with the source viewer showing the file's own line numbers.
**Falsifiability.** We would bring a line-numbering library back if RED's split mis-numbers a line, or loses
a token's color across a line break that highlight.js colors correctly, shown by a fixture.
**Fired-if.** manual

## Decision: Ruby's and gems' frames are known by where they are   (→ REQ-82)

> Decided 2026-11-29, with the maintainer's yes, under the No Known Gaps rule. Probe:
> `tasks/scratch/pr8/ruby_path_probe.log`.

**Context.** Three readers call a frame Ruby's own when its path contains `/ruby/`:
`BacktraceParser#ruby_code?` (the error page's categories, View Source and the markdown copy's app frames),
`IssueBodyFormatter#backtrace_section` (the issue body's lines) and `ErrorNormalizer#ruby_stdlib_code?`
(`ErrorHashGenerator.from_attributes`' three significant frames, for crash capture and the model callback).
An app under `~/code/ruby/shop` gets no app frame from any of them. REQ-46 (T26) fixes the same rule in
local-variable capture, which runs in this process and can use `Rails.root`. These three read frames
captured on other machines, Rubies and release directories, so neither `Rails.root` nor this Ruby's
`rubylibdir` is enough.

**Alternatives.**
1. One predicate on `BacktraceParser`, used by all three: a frame is Ruby's when it starts with `<internal:`
   or this Ruby's `rubylibdir`, or has a Ruby library segment from any install (`/ruby/<x.y.z>/`,
   `/ruby/site_ruby/`, `/ruby/vendor_ruby/`, `/ruby/stdlib/`); gems' stay as today (`/gems/`, `vendor/bundle`).
2. Keep the substring and exempt frames under `Rails.root`.
3. Fix the two display readers and leave `from_attributes` as it is.

**Case for 1.** It reads only the path, so it holds for frames from any machine, Ruby or release, and it is
one rule in one place.

**Case against 1.** A frame from a Ruby library layout the segments don't name would count as the app's. And
`from_attributes` hashes change for an app whose frames contain `/ruby/`: those errors start new groups, once.

**Decision.** Option 1. Option 2 misses frames from another release directory or machine; option 3 leaves a
known gap in grouping. A spec runs typical installs' paths (rbenv, rvm, asdf, mise, Homebrew, Docker's
`/usr/local`, Debian's `/usr/lib/ruby` and `vendor_ruby`) through rc.1's `ErrorNormalizer` and the new one and
requires the same significant frames.
**Falsifiability.** We would add a segment if an issue shows a Ruby or gem frame counted as the app's.
**Fired-if.** manual

> **Amended 2026-11-30, in T50, with the maintainer's yes (twice).** Probes in `tasks/scratch/pr8/`:
> `t26/gems_probe.log`, and `probe_readers_head.log`, `probe_lines.log`, `internal_frames.log` and
> `bench_foreign.log` in `t50/`.

**Context.** Option 1 kept the gem check as it was, `/gems/` or `gems/` anywhere, so an app under
`/home/me/gems/shop` got no app frame from any reader. Two readers on the capture path use the same check.
`BacktraceProcessor.shorten_gem_path` decides what is stored (since #115): that app's frames were stored as
`gems/shop/app/...`. `ErrorHashGenerator.foreign_frame?` picks the v2 identity's app frame and the storm gate's
key: it found none. Most frames reach the display readers as stored (`gems/rack-3.1.8/...`, `ruby/3.4.0/...`,
root-relative app frames); full paths come from crash captures and rows stored before #115.

**Alternatives.**
1. In the display readers, gems by a gem directory's shape: `gems/<name>-<version>/` with the version starting
   with a digit, Bundler's git checkout `gems/<name>-<12 hex>/`, a gem home's `gems/<ruby version>/`, plus
   `vendor/bundle/`. On the capture path, `/gems/` and `/lib/ruby/` looked for only
   below `Rails.root` when a frame is under it, and HEAD's rule otherwise.
2. The shape rule on the capture path too.
3. On the capture path, gems by `Gem.path`, as REQ-46 does.
4. Keep the gem check.

**Case for 1.** The display readers read frames from any machine, so only the path's shape can tell. The capture
path reads this process's own frames, so the root tells exactly, and with no regex: an app whose root path has
no `/gems/` or `/lib/ruby/` keeps byte-identical v2 hashes and stored frames.

**Case against 1.** Two rules for one question. An app in a folder shaped like a gem (`~/gems/shop-2`) still
reads as a gem on the display side. The error page's short path for a gem frame changes: it names the gem
(`rails-html-sanitizer/lib/...`), where since #115 a stored gem frame showed `lib/...`.

**Decision.** Option 1. Option 2 costs 107 ns more per gem frame than the substring (203 against 96 ns) in the
storm gate, which walks the gem frames above the first app frame against a 15 µs budget. Option 3 changes v2
hashes for a path gem or a `$LOAD_PATH` entry under a `gems/` folder, which HEAD calls gems. Option 4 leaves
the gap. `ErrorHashGenerator.call` (v1) keeps `/gems/` anywhere: it must reproduce rc.1's hash for the lookup
fallback. Also decided, with the same yes:
- Ruby's library is `<internal:`, Fedora's `/usr/share/ruby/`, a `ruby/` segment followed by a version with
  any suffix (`3.4.0`, a development build's `3.5.0+1`), `site_ruby`, `vendor_ruby`, `stdlib` or `bin`
  (Homebrew's `opt/ruby/bin/bundle`), or a source tree's `ruby-3.4.5/lib/` (rc.1's own extra rule).
  Amended 2026-11-30, in T50: this Ruby's `rubylibprefix`, `/bundler/gems/` and `.gem/ruby` were dropped,
  because a broader rule already matches every frame they would, so no deliberate break of them failed a
  test. A Ruby run from its source tree is Ruby's only in full: stored, it is `lib/set.rb`, the app's.
- `from_attributes` skips `<internal:` frames. The alternative, keeping rc.1's slot for them as a special case,
  keeps a frame that adds nothing to the hash.
- Rails' frames are known by their gem directory's name (railties, actionpack, ..., rails), before the gem
  check, so `rails-html-sanitizer` stays a gem.

**Falsifiability.** We would add a segment or a gem directory shape if an issue shows a Ruby or gem frame
counted as the app's, or an app's frame counted as a gem's.
**Fired-if.** manual

## Decision: `from_attributes`' frames carry the method on every Ruby   (→ REQ-84)

> Decided 2026-11-30, in T50, with the maintainer's yes, under the No Known Gaps rule. Probe:
> `tasks/scratch/pr8/t50/probe_readers_head.log`.

**Context.** `ErrorNormalizer.extract_file_and_method` matches ``in `method'``, Ruby 3.3's quoting. Ruby 3.4
writes `in 'Order#total'`, so on 3.4 and later its frames lose the method and `from_attributes` groups crashes
by file.

**Alternatives.**
1. Read either quote, and drop 3.4's owner (`Order#`, `Order.`), so a 3.4 line gives 3.3's text: `block in total`.
2. Read either quote and keep 3.4's label as it is.
3. Use the base label (`total`), as v2 does.

**Case for 1.** Ruby 3.3's hashes don't change, and a host that upgrades from 3.3 keeps them.

**Case against 1.** An owner is information: `Order#total` and `Invoice#total` in one file give one frame. And
3.4's hashes change, once.

**Decision.** Option 1. Option 2 changes the hash again at every host's upgrade from 3.3; option 3 changes 3.3's
hashes too.
**Falsifiability.** We would keep the owner if an issue shows two classes' crashes in one file merged by it.
**Fired-if.** manual

> **Amended 2026-11-30, in PR 8, with the maintainer's yes.** Probe: `tasks/scratch/pr8/t50/probe_non_rb.log`.

**Context.** A frame whose file doesn't end in `.rb` (a template, `bin/rails`, `-e`) took one of the three
places and added nothing, so a view error lost its template.

**Alternatives.** 1. Count a frame by its file whatever the extension, with a compiled template's method left
out (REQ-85). 2. Drop such lines before picking three. 3. Keep rc.1's behaviour.

**Decision.** Option 1: the template is the frame that tells view errors apart, which option 2 loses, and option
3 keeps the gap. Against it: the hash changes once on Ruby 3.3 too, for a trace whose first frames include one;
T52 changes these hashes once in rc.2 anyway. A line that isn't a frame (`... (7 more lines truncated)`) still
takes its place, as in rc.1.
**Falsifiability.** We would drop such frames instead if an issue shows a non-`.rb` frame splitting one error's
group.
**Fired-if.** manual

> **Amended 2026-11-30, in T52, with the maintainer's yes.** Probe: `tasks/scratch/pr8/t52/probe_binstubs.log`.

Option 1 narrowed: a compiled template's frame only (T53's check), by its file. Counted by its file, a
binstub's frame (rbenv's `~/.rbenv/versions/3.4.5/bin/bundle`, Docker's `/usr/local/bin/bundle`) put a
machine's path in the hash, so one boot crash hashed differently per machine. Other non-`.rb` lines keep
rc.1's handling: they take a place and add nothing. They sit at a trace's bottom, so the place they take
almost never costs a frame; dropping them first would change more hashes for that. The falsifiability
above stands.

## Decision: A crash's backtrace is stored relative to the crashing app's root   (→ REQ-86)

> Decided 2026-11-30, in PR 8's T52, with the maintainer's yes, under the No Known Gaps rule; done in PR 13
> (T54). Probe: `tasks/scratch/pr8/t52/probe_release_dirs.log`.

**Context.** `CrashCapture` writes `exception.backtrace` to a file at exit, and the next boot imports it as
written (`crash_capture.rb:224`), full paths and all, where every other capture stores frames shortened by
`BacktraceProcessor` since #115. `from_attributes` strips a frame's path up to `app/` only, so a boot crash's
`config/` and `lib/` frames keep `/srv/shop/releases/<timestamp>/`, and each Capistrano deploy opens a new
group for one crash.

**Alternatives.**
1. The crash file records the crashing process's `Rails.root`; the import shortens the backtrace with it
   (`BacktraceProcessor.shorten_gem_path(line, root)`) before storing and hashing it. A file without a root
   (written before) is imported as before.
2. The import strips the importing process's `Rails.root`.
3. Strip Capistrano's `releases/<timestamp>/`.

**Case for 1.** The root is the crashing app's, so it holds across deploys and machines, and crash rows are
stored like every other row.

**Case against 1.** The at-exit hook does one more thing (reading `Rails.root`, guarded). Crash rows'
stored backtraces change shape, and their `from_attributes` hashes change once, in rc.2, with T52's.

**Decision.** Option 1. Option 2 misses a crash imported after a deploy, when the root has changed; option 3
serves one deploy tool.
**Falsifiability.** We would revisit if a crash file's recorded root differs from the frames' (an app that
changes directory before it crashes) in an issue.
**Fired-if.** manual

## Decision: A compiled template's frame is its file   (→ REQ-85)

> Decided 2026-11-30, in PR 8, with the maintainer's yes, under the No Known Gaps rule. Probes:
> `tasks/scratch/pr8/t52/template_probe.log`, `template_probe2.log`.

**Context.** REQ-3 puts the first app frame's method in the v2 identity. For an error raised in a template, that
is the method ActionView compiles it into, `_<template path>__<String#hash>_<object id>` (`template.rb`,
`method_name`, in actionview 7.1 to 8.1). `String#hash` is random per process and the id changes when the
template is compiled again, so one view error got a new v2 in every process. The storm gate's key (path and
line) and the similarity signature (`.rb` frames only) don't read the label.

**Alternatives.**
1. When the frame's file doesn't end in `.rb` and its label has ActionView's ending (`_<digits>_<digits>`),
   the frame is its file alone: `app/views/orders/show.html.erb`.
2. Strip the two numbers and keep the rest of the label.
3. Keep the label.

**Case for 1.** The file names the template, so nothing is lost, and it doesn't depend on how ActionView
spells the rest of the name.

**Case against 1.** It relies on ActionView's naming: a version that names templates otherwise needs the
pattern changed. Two errors in one template's different blocks share a frame.

**Decision.** Option 1. Option 2 keeps a label that only repeats the template's path; option 3 keeps the gap.
It is checked only for the frame chosen, once per identity. `from_attributes` leaves the method out the same
way (REQ-84, amended).
**Falsifiability.** We would change the pattern if a supported ActionView's `Template#method_name` stops
ending in `_<hash>_<id>`.
**Fired-if.** manual

## Decision: Occurrence retention and the overdue banner   (→ REQ-23 to REQ-26)

**Context.**
- The retention job expires whole groups by `last_seen_at` (`retention_cleanup_job.rb:30`), so a live
  group's occurrences are never deleted.
- The gem doesn't schedule the job.
- `ErrorOccurrenceContext` holds a foreign key to the occurrence (`error_occurrence_context.rb:11`).
- The non-goal "no quotas on the user's own data" means it is opt-in.

**Alternatives.**
1. `occurrence_retention_days` (nil by default) handled in `RetentionCleanupJob#perform`. It deletes
   occurrence contexts, then occurrences, with `occurred_at < cutoff`, 1,000 at a time, using the
   existing `(occurred_at, error_log_id)` index.
2. A separate job the host schedules.

**Case for 1.** One job to schedule, already documented. The rake task's preview can count both.

**Case against 1.** Two concerns in one job, and a slow occurrence delete delays group expiry. Batching
bounds each statement, though.

**Decision.** Option 1.
- The banner shows while `retention_days` is set and `expired_scope(now - retention_days - 2.days)`
  has a row. The two days of grace cover a job that runs daily.
- The check is cached for an hour under the analytics cache generation. Expired rows still existing
  *is* the evidence that the job isn't running, so nothing else is stored.

**Falsifiability.** We would split out a separate job if one run deletes occurrences for longer than 10
minutes in the chaos fixture.
**Fired-if.** manual

**Amendment (2026-11-28, before T17, with the maintainer's yes): deleted occurrences keep their place in
the counts.** (→ REQ-64 to REQ-66)
- **Context.** Read on `d21e3748`, and probed (`tasks/scratch/t17/window_probe_spec.rb`, git-ignored).
  - An occurrence row is the timestamp `Queries::EventVolume` counts an ordinary event by. A group's events
    with no row and no `EventCount` bucket count only as its "untracked remainder", at the group's
    `occurred_at` (`event_volume.rb:157-197`).
  - The probe deleted occurrences older than 7 days. A group first seen 60 days ago went from 3 events to 1
    in the 30-day window. A group first seen 20 days ago kept its 3, but the event from 10 days ago moved
    onto the first-seen day.
  - The Overview counts 30 days and Analytics up to 365 (`errors_controller.rb:886`).
  - `EventCount` is read only by `EventVolume`. `EventCount.accumulate` adds to a group's 15-minute bucket,
    handling the insert race, and the storm flush already uses it.
  - `BaselineCalculator` counts occurrence rows over 4 weeks (hourly) and 12 weeks (daily)
    (`baseline_calculator.rb:21-22, 96-101`). It reads no buckets, so it already skips storm-shed events.
- **Alternatives.**
  1. Delete only, as decided, and document the undercount.
  2. Delete, and record an `EventTimingGap` up to the cutoff, so the existing "incomplete" warning shows on
     every window that reaches past it.
  3. Before each batch is deleted, add its events to their groups' `EventCount` buckets, in the same
     transaction.
- **Case for 3.**
  - Every window count and day chart stays exact, whatever the setting.
  - Only per-event detail goes (user, request, release, context). Analytics already says so: its "affected
    users incomplete" flag compares events with recorded occurrences.
  - It reuses the storm flush's bucket write, so the race and a missing table are handled the same way.
- **Case against 3.**
  - Per 1,000-row batch it adds one two-column pluck, and one UPDATE (or INSERT) for each group and
    15 minutes.
  - `EventCount` stops meaning "storm-shed events" only; its comments and `EventVolume`'s change with it.
  - Baselines still count only occurrence rows. That's REQ-66's warning, not a fix.
- **Decision.** Option 3.
  - The occurrence pass runs after group expiry, so it touches only live groups. It runs whether or not
    `retention_days` is set, with its own rescue, so a failure in either pass doesn't stop the other.
  - A batch whose buckets can't be written (`accumulate` answers `:unavailable`) is not deleted: deleting it
    would lose the events from every window. A transient store error aborts the run, as it does for groups.
  - The rake task previews the occurrences it will delete, and runs when only `occurrence_retention_days` is
    set.
  - `occurrence_retention_days` must be nil or a whole number of 1 or more (REQ-65). Under 84 with
    `enable_baseline_alerts` on, boot warns (REQ-66). Superseded 2026-11-30, in T40: baselines count the
    buckets too (REQ-73), so the warning went (REQ-66, amended).
- **Falsifiability.** We would drop the buckets for option 1 if, on a local PostgreSQL, one batch of 1,000
  occurrences, each in a group and 15 minutes of its own, takes longer than 2 seconds. That is the worst
  case: one bucket write per row. T17 measures it.
  **Fired-if.** manual
  Measured 2026-11-28, during T17, on PostgreSQL 16 on an idle M3 Max, inside a test transaction
  (`tasks/scratch/t17/cost_probe_spec.rb`, git-ignored): 1,040 occurrences in 1,040 groups and buckets, two
  batches, took 0.990, 0.989 and 0.990 s in three runs. A delete-only pass of 960 such rows took 0.005 s.
  Not fired. The precision this costs is in REQ-64's note: a window that starts between two 15-minute
  boundaries can gain or lose the events of the 15 minutes at its start.

## Decision: MTTR in SQL   (→ REQ-44)

**Context.** `mttr_stats.rb:42-102` loads every resolved row and subtracts times in Ruby, once per week
of the trend.

**Alternatives.**
1. `AVG` of a per-adapter duration expression:
   - PostgreSQL: `EXTRACT(EPOCH FROM resolved_at - occurred_at)`
   - MySQL: `TIMESTAMPDIFF(SECOND, occurred_at, resolved_at)`
   - SQLite: `(julianday(resolved_at) - julianday(occurred_at)) * 86400`
   It is grouped by platform, by severity and by week.
2. Pluck `(occurred_at, resolved_at)` pairs and average in Ruby.

**Case for 1.** No rows leave the database, and one query per breakdown instead of one per week.

**Case against 1.** Three SQL dialects, so the adapter matrix in CI has to cover it.

**Decision.** Option 1. Severity is derived from `error_type` in Ruby today (`e.severity`), so the
by-severity figure groups by `error_type` in SQL and folds the groups by severity in Ruby.
**Falsifiability.** We would fall back to option 2 if the three dialects disagree by more than 1 second
on the same fixture.
**Fired-if.** manual

## Decision: `user_id` out of range, and bigint for fresh installs   (→ REQ-15, REQ-16)

**Context.** `user_id` is `primary_key_type || :integer` (complete-schema migration `:282-285`), so it's
32-bit on PostgreSQL and MySQL. `storable_user_id` (`error_log.rb:223-227`) has no range check.

**Alternatives.**
1. Range-check against the column's byte size: an id out of range is stored as nil. Fresh installs
   default to `:bigint`. Existing columns stay as they are.
2. A migration that widens existing columns.

**Case for 1.** Widening rewrites the table on PostgreSQL and MySQL under a lock, during the host's
deploy, which is what the migration-lock finding warns about.

**Case against 1.** Upgraded installs keep 32-bit columns, so a host with large user ids stores nil until
it widens the column itself. The upgrading guide says how.

**Decision.** Option 1. The same range check covers `ErrorOccurrence.user_id`, which is written at
`log_error.rb:736`.
**Falsifiability.** We would ship the widening migration if an issue reports a host losing user ids to
the range check.
**Fired-if.** manual

## Decision: The chaos tests on every database and Rails version   (→ REQ-50)

**Context.**
- Every chaos app runs on SQLite except `full_upgrade`, which picks its database from `UPGRADE_DATABASE`
  through `use_database_server` (`bin/pre-release-test:1161-1181`, `:1215-1238`).
- A Phase G already exists (`test/pre_release/chaos/phase_g_quick_wins.rb`).
- CI's PostgreSQL and MySQL adapter jobs run Rails 8.1 only (`test.yml:104`). The SQLite matrix covers
  7.2, 8.0 and 8.1 (`test.yml:28`).
- Transaction and connection-handling behaviour is exactly what changes between Rails versions.
  Revised 2026-11-20, when the maintainer asked how this lands for users on every Rails version: the
  first version of this record checked PostgreSQL and MySQL under 8.1 only.

**Alternatives.**
1. A new target `full_host_conditions` that takes `HOST_DATABASE` (`sqlite`, `postgresql` or `mysql`)
   and `RAILS_VERSION` (`7.2`, `8.0` or `8.1`), reusing `use_database_server`, and runs a new
   `phase_q_host_conditions.rb`. CI runs it as a 9-row matrix job (database by Rails), with the same
   `services:` as `test.yml`'s adapter job.
2. The same target, but with CI on three rows (each database under Rails 8.1), leaving 7.2 and 8.0 on
   PostgreSQL and MySQL to local runs.
3. Add the scenarios to an existing SQLite app only.

**Case for 1.**
- A host on Rails 7.2 with PostgreSQL gets a CI check of the fix it runs, not just an 8.1 proxy for it.
- The rows run in parallel, so the job takes about as long as one row.

**Case against 1.**
- 9 rows of about 2 minutes each: around 18 runner-minutes per push that touches the paths.
- Three times the exposure to a flaky service container.

**Decision.** Option 1. Locally, PostgreSQL 16 and MySQL run as Homebrew services.
**Falsifiability.** We would drop to option 2 if the PostgreSQL or MySQL rows fail on a flaky service
container on more than 2 of 20 runs.
**Fired-if.** manual

## Decision: Repair an invalid group-identity index with a new migration   (→ REQ-48, REQ-49)

**Context.** `20260915000001` returns early if the index name exists (`:70`). On PostgreSQL, a failed
`CREATE INDEX CONCURRENTLY` leaves an invalid index with that name, so a re-run skips it and the race
the index prevents comes back.

**Alternatives.**
1. A new PostgreSQL-only migration. If `pg_index.indisvalid` is false, drop the index concurrently, merge
   duplicates, and build it again concurrently. Otherwise do nothing.
2. Edit the shipped migration.

**Case for 1.** Hosts that already ran the shipped migration never run it again. Only a new migration
reaches them.

**Case against 1.** A migration file that does nothing for almost every host.

**Decision.** Option 1. The duplicate-merge code is copied into the new migration, because a migration
can't rely on another migration's class.
- **Amended 2026-11-29, in T28, with the maintainer's yes:** the copied merge is extended, and it runs
  before the drop. A probe on PostgreSQL 16 ran `20260915000001`'s merge on today's schema. A losing
  duplicate with a comment or a cascade pattern fails it on a foreign key, after the survivor's count is
  already summed, so each retry sums it again. Event-count buckets and occurrence contexts are left on the
  deleted ids. An invalid index stops nothing, so on a host where it sat for months the duplicates have
  such rows. The repair moves occurrences, comments and occurrence contexts to the survivor, adds the
  losers' event-count buckets into the survivor's, and deletes their cascade patterns, which the detection
  job builds again from occurrences. Each group merges in its own transaction with its rows locked, so a
  capture's increment during a deploy is kept. The order is merge, drop, build: after any failure the
  index is still there and still invalid, and the next `db:migrate` repairs it. `down` does nothing,
  because the index is `20260915000001`'s, so `db:rollback` still stops at `20260915000001`. Not changed:
  `20260915000001` has the same merge bug for a host that hasn't run it yet.
- **Amended again 2026-11-29, in T28, with the maintainer's yes:** the repair also builds a missing index.
  A probe on PostgreSQL 16: a concurrent build that fails on a lock timeout leaves no index, while one that
  fails on a duplicate leaves an invalid one. The repair's own build can fail that way after its drop, and
  a re-run that acted only on an invalid index wrote nothing and would have been recorded as done. It now
  acts unless the index exists and is valid, and drops one only if there is one. After a failure at any
  step the index is invalid or missing, and the next `db:migrate` repairs it. A PostgreSQL host that
  dropped the index on purpose gets it back, with its duplicate groups merged.
- **Amended 2026-11-29, under the maintainer's No Known Gaps rule (CLAUDE.md):** `20260915000001`'s merge
  is fixed too (REQ-70, T37). This reverses the first amendment's "Not changed" and the maintainer's
  earlier yes to leave it alone. Its merge becomes the repair's, but one event-count bucket at a time, the
  same on SQLite and PostgreSQL, where the repair uses PostgreSQL's `ON CONFLICT`. Hosts keep their own
  copies of RED's migrations and the installer copies only a missing one, so the fix reaches a host that
  copies it after rc.2: one upgrading from 0.11.x or earlier. A host already stuck on the old copy's
  foreign-key failure replaces its copy; TROUBLESHOOTING says how, and that each failed run of the old
  copy had added the duplicates' counts to the survivor once more.

REQ-49 is a spec. For migrations with a timestamp after the last one in rc.1, it scans `db/migrate/` and
requires `algorithm: :concurrently` and `disable_ddl_transaction!` when a migration calls `add_index` on
a table it doesn't create.
- **Amended 2026-11-29, in T29, with the maintainer's yes:** the scan also reads raw SQL, and it accepts
  an `algorithm:` whose value has `:concurrently` in it. Raw `CREATE INDEX` builds indexes in 6 migration
  files, 5 of them without `CONCURRENTLY`. `algorithm: :concurrently` raises `ArgumentError` on SQLite and
  MySQL (Rails 8.1.4.1, `schema_statements.rb:1537-1541`), so a migration for all three databases writes
  `algorithm: (:concurrently if postgresql?)`. A plain `add_index` in the other branch of an `if`, the
  shape of `20260915000001`, fails the scan on purpose. `add_reference` isn't read: no migration adds one
  to an existing table. Run over every migration, the scan flags 17 from before rc.1.

**Falsifiability.** No clear reversal condition identified: option 2 cannot reach the hosts that need it.
**Fired-if.** manual

## Decision: Group identity on MySQL with a generated column   (→ REQ-71)

> Decided 2026-11-29, with the maintainer's yes, together with its `down` (below), REQ-79 and REQ-49's
> amendment. Probes: `tasks/scratch/t38/` (git-ignored), run on MySQL 8.4.13 and MariaDB 11.4.14, Rails
> 7.2.4, 8.0.5.2 and 8.1.4.1. The probes ran MariaDB with raw SQL only, so T38's tests also run RED through
> Rails on MariaDB 11.4.

**Context.** `20260915000001` skips the group-identity index on MySQL, which has no partial indexes, so two
captures racing on a new error can open two groups there, and `FindOrIncrementError`'s `RecordNotUnique`
retries never fire. MySQL hosts have never had the index, so they may hold duplicates already.

**Alternatives.**
1. A VIRTUAL generated column, `group_identity`, holding the identity of an open group with a hash and NULL
   otherwise, with a unique index. Length-prefixed so no field can run into the next:
   `CASE WHEN resolved = 0 AND error_hash IS NOT NULL THEN CONCAT_WS(':', application_id,
   CHAR_LENGTH(error_hash), error_hash, CHAR_LENGTH(COALESCE(environment, '')), COALESCE(environment, ''),
   COALESCE(group_window, '')) END`.
2. A functional unique index over the same expression (MySQL 8.0.13+).
3. A named lock (`GET_LOCK`) per identity around the capture's find-or-create on MySQL.

**Case for 1.** On both MySQL 8.4 and MariaDB 11.4, the column and its index are added with
`ALGORITHM=INPLACE, LOCK=NONE`, so writes go on during the build. A second open row for one identity is refused
(1062), resolved rows and NULL-hash rows are not (NULL is never a duplicate), and a NULL environment or window
equals an empty one, as in PostgreSQL's index. `('h1', 'a:b')` and `('h1:a', 'b')` stay distinct. On all three
Rails versions the column reads as virtual and Rails never writes it: captures create, update and resolve as
before, and a duplicate raises `RecordNotUnique`, which the existing retries handle.

**Case against 1.** A column that exists only on MySQL, so `ErrorLog.column_names` differs by database
(schema.rb is SQLite's and doesn't change). The identity follows the table's collation, which is
case-insensitive on both servers: "Production" and "production" are one identity on MySQL and two on
PostgreSQL. That matches how RED's own lookups already compare on MySQL. Every write to the table updates one
more index.

**Case against 2 and 3.** MySQL 8.4 refuses `ALGORITHM=INPLACE` for a functional index ("INPLACE ADD or DROP
of virtual columns cannot be combined with other ALTER TABLE actions"), so it would copy the table and block
writes; MariaDB 11.4 has no functional indexes at all (a syntax error), and RED's docs cover MariaDB
(`DATABASE_OPTIONS.md:300`). A named lock adds a round trip to every capture on MySQL, against the 5 ms
capture budget, and protects nothing that writes without it.

**Decision.** Option 1, in a MySQL-only migration that does nothing on SQLite and PostgreSQL:
- it merges the duplicates first, with `20260915000001`'s merge (one transaction per group, rows locked,
  buckets one at a time);
- it adds the column, then the index, each with `ALGORITHM=INPLACE, LOCK=NONE` in raw SQL, so MySQL refuses
  rather than copies the table if it can't do it online;
- its `down` drops the index and the column; merged groups stay merged, as after `20260915000001`. It is not
  an `IrreversibleMigration`, so `db:rollback` still stops at `20260915000001` and the rollback docs don't
  change.

**Falsifiability.** I would reverse this if a supported MySQL or MariaDB version refuses the online
`ALTER TABLE` for the column or its index, or if a capture on MySQL fails because Rails writes the column.
**Fired-if.** manual

**Amendment (2026-11-29, before T38's code, with the maintainer's yes): merge by the generated column.** The
column is added first, the duplicates are found with `GROUP BY group_identity` and merged, and then the index
is added. Merging by the columns, as `20260915000001` does, compares each column in its own collation, while
the generated column takes the table's default one; where they differ, the merge found nothing and the index
build then failed on 1062, on every run (`tasks/scratch/t38/probe3.log`: case-sensitive columns under a
case-insensitive table default, on MySQL 8.4 and MariaDB 11.4). Merging by the column compares the way the index
will. The same probe showed that identity columns in different collations don't stop the column being added.

**Amendment (2026-11-29, before T38's code, with the maintainer's yes): the index keeps the name
`index_error_logs_on_group_identity`.** The `down` guards in `20251224081522`, `20260106094233` and
`20260826000001` look it up by name, so on MySQL they refuse too, before they change anything. Without them,
dropping a column the generated column reads fails with the database's own error (MySQL 3108, MariaDB 1054;
`probe4.log`), and MySQL keeps whatever that `down` did before it. So the troubleshooting page's rollback
section and its spec change after all: refusing is now every database's behaviour, not PostgreSQL's and
SQLite's.

## Decision: Reopening a resolved group whose identity an open group holds   (→ REQ-79)

> Decided 2026-11-29, with the maintainer's yes. Reproduced on PostgreSQL: `tasks/scratch/t38/reopen_probe_pg.log`.

**Context.** A host can hold a resolved group and an open group with one identity: duplicates from before 0.12,
one of them resolved before `20260915000001` merged the open ones. Assigning the resolved one
(`Commands::AssignError` reopens it as in progress) or moving it to "new" (`Commands::UpdateErrorStatus`, the
only move out of resolved) would give that identity two open groups, which the unique index refuses: both raise
`ActiveRecord::RecordNotUnique`, and the dashboard's catch-all
(`app/controllers/rails_error_dashboard/application_controller.rb:51`) answers HTTP 500, "Something went
wrong", with the database's message. The row stays resolved. After T38, MySQL behaves the same. A capture
doesn't hit this: `FindOrIncrementError#reopen_existing` already counts the occurrence on the open group.

**Alternatives.**
1. Refuse: change neither group, and say which open group holds the identity, with a link to it.
2. Merge the resolved group into the open one (occurrences, comments, buckets), then apply the action to the
   survivor.
3. Resolve the open group, then reopen the one the user picked.

**Case for 1.** It changes nothing, so a wrong click costs nothing, and the user lands on the group that is
collecting the new occurrences. It is the same on SQLite, PostgreSQL and MySQL. It reacts to the index's own
refusal, so a group opened by a concurrent capture is caught too, which a check before the write would miss.

**Case against 1.** The resolved duplicate stays, its history apart from the open group's, and the user acts
twice: open the linked group, then assign it.

**Case against 2 and 3.** Option 2 makes one click an irreversible merge, run inside a dashboard request with
rows locked. Option 3 silently resolves a group someone may be working on.

**Decision.** Option 1. The two commands return `success: false` with their own reason and the open group,
and change nothing; the error page shows the message and the link.

**Falsifiability.** I would reverse this if a host reports that the refusal blocks real work, resolved
duplicates they need back rather than a rare leftover; then a separate, confirmed merge action (option 2)
is added beside it.
**Fired-if.** manual

**Amendment (2026-11-29, before T46, with the maintainer's yes): the issue-tracker webhook too.**
`WebhooksController#reopen_error` reopens a resolved error when its issue is reopened on the forge, and hits
the same index. `receive` already rescues everything and answers 200, so the row stays resolved and the host is
safe, but the log line carries the database's message. It refuses the same way: the error stays resolved, one
plain line names the open error, and the answer is still 200.

## Smaller changes (one obvious way each, so no decision record)
- **REQ-72** (amended 2026-11-29, with the maintainer's yes): `ErrorsController#update_status` passes
  `recorded_actor(nil)`'s name and mark to `UpdateErrorStatus`. A change to "resolved" writes them as
  `ResolveError` does (no name, unverified, without `dashboard_actor`, so an earlier resolver's name goes),
  and the resolution callbacks get that name. The status comment, and `SnoozeError`'s, take
  `dashboard_actor`'s name when it gives one, else "System".
- **REQ-73** (added 2026-11-29, with the maintainer's yes): `BaselineCalculator#bucket_counts` adds the
  event-count buckets' `count` per period to the occurrence rows'. A bucket is 15 minutes wide and starts on
  a local midnight in every offset in use (`event_count.rb`), so none straddles an hour, a day or a week. The
  anomaly check's current counts (`BaselineStats#current_counts` and `.current_counts_by_pair`) add them
  too, or a baseline would be compared with a count in other units. `current_counts` becomes one
  conditional-sum query per table, two in all where it was three; it runs on the capture path when baseline
  alerts are on. `current_counts_by_pair` takes both sources in one UNION ALL, so its 500-pair bound ranks a
  pair on its whole count (amended 2026-11-30, in T40: two lists limited apart could miss a busy pair).
  REQ-66's boot warning goes.
- **REQ-87** (added 2026-12-07 under the No Known Gaps rule): on MariaDB, which the adapter's `mariadb?`
  tells apart, the count runs as `SET STATEMENT max_statement_time=<seconds> FOR SELECT COUNT(*) ...`: the
  limit holds for that one statement, and a count past it raises, which `query_user_count` already turns into
  nil. MySQL keeps its `MAX_EXECUTION_TIME` hint.
- **REQ-83** (added 2026-11-29, with the maintainer's yes): the maintainer picks the versions in T51, the
  docs name them, and `spec/migrations` and `spec/db/migrations` run on the oldest MySQL and MariaDB in
  Docker. A MariaDB job in CI needs its own yes.
- **REQ-80** (added 2026-11-29, with the maintainer's yes): when `FindOrIncrementError` gives a group the
  capture's environment and an open group already holds that identity, the occurrence is counted on the open
  group (`claim_conflicting_row`), in a savepoint, as `reopen_existing` already does. Counting it on the
  NULL-environment group without the environment would leave the capture's own group short.
- **REQ-81** (added 2026-11-29, with the maintainer's yes): `BackfillEnvironments` leaves an error whose
  environment an open error with its identity already holds as it is, in a savepoint per row, and reports how
  many it left. A rake task doesn't merge groups.
- **REQ-62** (added 2026-11-21): `FindOrIncrementError` puts the capture's v1 hash on a row it creates, as a
  non-persisted `ErrorLog#error_hash_v1`, the way `just_reopened` already reaches the subscribers.
  `IssueTrackerSubscriber#should_auto_create?` (`issue_tracker_subscriber.rb:71-76`) matches
  `error_hash IN (error_hash, error_hash_v1)`. Storm-created rows are not affected: `FlushStormCounts`
  dispatches no callbacks. Not changed: the in-process notification throttle (`notification_throttler.rb:228`)
  is keyed by the hash, so a group moved to v2 can send one extra notification; the database cooldown still
  applies.
- **REQ-21:** described in the host-conditions decision above.
- **REQ-27, REQ-28:** `BatchDeleteErrors` calls `RetentionCleanupJob.delete_with_dependents(ErrorLog.where(id: ids))`,
  then `AnalyticsCacheManager.clear`, then dispatches `on_errors_batch_deleted` with the ids it plucked.
- **REQ-40, REQ-41** (amended 2026-11-29, before T22, with the maintainer's yes): one check in the layout,
  `window.redShortcutIgnored(e)`, used by its two shortcut handlers, the main one and the sidebar's `S`. It
  ignores a key typed into an input, a textarea, a `<select>` or editable content; a key pressed with Cmd; a
  letter pressed with Ctrl or Alt; and a symbol pressed with Ctrl but not Alt, because some layouts type a
  symbol with AltGr (Ctrl+Alt on Windows) or Option (Alt on macOS), as ABNT2 types `/` and `?`. It was one
  handler returning early on any of Ctrl, Cmd and Alt. The error page's `[` and `]` handler, which this entry
  first named as a third, had been dead since v0.6.0 (`9f0e9a94` removed the section bar it served): T22
  deletes it, with the bar's CSS and its 13 `red.ui_js.sections` labels in every locale.
- **REQ-45:** `FilterOptions` follows `dashboard_stats.rb:27`:
  - `Rails.cache.fetch(["filter_options", app_id || "all", AnalyticsCacheManager.generation].join("/"), expires_in: 5.minutes)`;
  - the dashboard's write commands already bump the generation;
  - capture does not (`error_log.rb:106-108`), so a new error type appears in the filter within 5 minutes;
  - a cache error falls back to the query;
  - `UnassignError` clears it too (amended 2026-11-29, in T25): it didn't, so the assignee filter would have
    kept an unassigned name for up to 5 minutes.
- **REQ-46:** `skip_path?` (`local_variable_capturer.rb:151-158`):
  - skips a `tp.path` that doesn't start with `Rails.root` or its real path (computed once per root);
  - skips one under `Rails.root/vendor/` or a gem directory (`Gem.path`);
  - skips one under RED's own `app/`, `lib/` and `config/`;
  - `<` and `(` paths aren't under the root, so they are skipped with the rest.
  Amended 2026-11-30, in T26: RED's own code by its three directories, not all of `Engine.root`, because
  RED's repository holds the dummy app the specs run; gem directories and the root's real path (a symlinked
  `current`) added; the `<` and `(` check dropped as redundant.
  It runs inside a `:raise` TracePoint, so it stays prefix checks only. The same `/ruby/` heuristic in
  `error_normalizer.rb:120`, `issue_body_formatter.rb:55` and `backtrace_parser.rb:111,147` was left out of
  scope as display only; since 2026-11-29 it is REQ-82, decided below.
- **REQ-47:** the three `description`s start with "Example:". `docs/PLUGIN_SYSTEM.md:312-347` stops showing the
  Jira plugin registered in production.
- **REQ-13:** wording in `README.md:128`, `:646`, `:668`, plus sync's figures from
  `.shipkit/research/deploy-shape-benchmark.md:224,242`.
- **REQ-14:** `spec.metadata["rubygems_mfa_required"] = "true"`. `docs/` release notes say a manual
  `gem push` will need MFA.

## Spike S2: silent failures (no decision until the maintainer reads it)
The spike measures these things on the capture path:
1. Every `RailsErrorDashboard::Logger.error` call site, and what each prints. The capture-failure line
   prints the capture's context and a backtrace (seen 2026-11-20: `user_id`, `request_url`, …), so it
   may carry personal data into the host's logs.
2. How often each can fire under a storm with a broken schema.
3. The cost of one `Rails.logger.error` call on the capture path, with a synchronous file logger and with
   STDOUT.

The options it compares:
- `log_level :error` as it is;
- `:error` with the context removed and one line per class per minute;
- a per-process failure count on the health page, with no log I/O;
- no change.

It writes `.shipkit/research/silent-failures-spike.md`. The maintainer then picks, and this spec gains
the requirement.

**Outcome (2026-11-20).** The spike ran on SQLite, PostgreSQL 16 and MySQL 8.4, under Rails 7.2, 8.0 and 8.1,
sync and async with a real Solid Queue worker. The maintainer chose option 2, with the four conditions and the
two fixes in the next record. This section stays as the plan the spike followed.

## Decision: A failed capture says so in one trimmed line per call site and failure class a minute (from spike S2)   (→ REQ-54 to REQ-61)

**Context.** Spike S2 (`.shipkit/research/silent-failures-spike.md`) found that rc.1 handles a failed capture in
three different ways, all reproduced:
- **Sync:** nothing reaches the host's log at the default `log_level :silent`.
- **Async, when the database refuses the write:** 8 RED lines (about 15 KB) and 11 Active Job lines (about 61 KB)
  per lost capture, which no RED setting stops. They carry the user id, IP and user agent. In a 60 s storm with
  storm protection off, that came to about 150 MB a minute.
- **Async, on a payload error** (a column a migration didn't add): lost, and the job reports success.

At `log_level :error`, the sync Context line (`log_error.rb:785`) prints the raw request params, password and card
number included, on every Rails version. On PostgreSQL, a refused row's message quotes the row.
`enable_internal_logging` doesn't gate `Logger.error` (`logger.rb:77-80`). Every new Rails app logs Active Job's
arguments at `info`, so each async capture writes about 12 KB of payload, healthy or not.

**Alternatives.**
1. Default `log_level :error`, the lines as they are.
2. Default `:error`, every capture-path failure line trimmed to classes and RED's call site, and rate-limited to
   one per call site and failure class per minute per process.
3. A per-process failure count on `/health`, with no log I/O.
4. No change.

**Case for 2.**
- **Visible everywhere.** It is the only option that shows a failure on every path, the worker's payload errors
  included.
- **Bounded volume:** a handful of lines per process per minute, whatever the storm. Option 1 measured 48,008
  writes (25.1 MB) a minute with storm protection off.
- **No personal data**, because it carries no messages.
- **No new setting:** `log_level :silent` is the switch.
- **Cheap:** the prototype limiter costs 0.19 µs per suppressed failure (0.23 µs on 3 threads), and one 2-5 µs
  line per key a minute.

**Case against 2.**
- **Hosts already at `:error` lose detail.** They see classes, not messages, unless they turn on
  `enable_internal_logging` with `:debug`.
- **A new install's log gains RED lines** when its error store breaks. That is the point, but it is also a change.
- **Rate-limited means later failures are summarised.** A different failure inside the same minute under the
  same key is a count, not a line.
- **Existing installs keep `:silent`** from their initializer (`templates/initializer.rb:492`), so most hosts
  won't see this until they change it.
- **The worker's retryable-store lines become switchable.** At `:silent`, a host would see nothing, where rc.1
  always logged them.

**Why not 1, 3 or 4.**
- **Option 1** prints passwords and grows with the storm.
- **Option 3** can't see a job worker, where async captures fail. It needs a new public name to switch it off,
  and resets on deploy.
- **Option 4** keeps the silent losses, the password trap at `:error`, and the unswitchable worker flood.

**Decision.** Option 2, accepted by the maintainer on 2026-11-20, with all six follow-ups said yes:
- **The four conditions:**
  - no messages;
  - every capture-path site, the flush job's and the worker's direct lines (decision 4);
  - keyed by call site and failure class;
  - the detail reachable at `debug`, with `enable_internal_logging`.
- **Fix 1 (REQ-59):** the Context lines (`log_error.rb:785`, `error_reporter.rb:73`) stop printing raw params
  and the raw URL. They go to the detail, which prints the context as stored.
- **Fix 2 (REQ-60):**
  - `self.log_arguments = false` on `AsyncErrorLoggingJob` and `StormFlushJob`. It exists on Rails 7.2, 8.0
    and 8.1 (`activejob logging.rb:26`).
  - `ApplicationJob`'s `retry_on` block logs the job's class and id, not `job.arguments.inspect`.
- **Not in rc.2:**
  - a failure count on `/health` (option 3);
  - any change to the 16 dashboard-only sites, which keep printing at `:error`, now the default, when a dashboard
    action fails.
- **The limiter is a new internal service,** `Services::CaptureFailureLog`, with `report(site, failure,
  reported = nil)`:
  - a Mutex-guarded Hash of `[site, failure class]` to the last line's monotonic time and a suppressed count;
  - at most 100 keys, oldest dropped, like `storm_max_tracked_fingerprints`;
  - never raises.

  It writes the summary line with `RailsErrorDashboard::Logger.error`, and the detail with
  `RailsErrorDashboard::Logger.debug`.

**Falsifiability.** We would revisit this:
- if `bin/benchmark` shows the failure path adding more than 5 µs to a failed capture's median (the prototype
  measured 0.19 µs);
- or if, after 1.0.0, a host reports more than 10 RED lines a minute per process from a single broken store.
**Fired-if.** manual

**Amendment (2026-11-27, T33): how it is built.** Three choices the decision left open, none with a real
alternative worth a record:
- **The call:** `report(site, failure, reported = nil, job_id: nil) { detail }`. The detail is a block, so at
  `:error` RED builds and filters nothing for it. `failure` can be a string naming a condition that has no
  exception, which is how `CaptureWriteGuard.hold` reports its 100 waiting captures. `job_id` is there for
  REQ-60: the exhaustion line of `ApplicationJob`'s `retry_on` names the job by class and id. `Logger.enabled?`
  is new, public and internal: it answers whether a level would be written, with the same gates as the writers.
- **The detail's context, as RED stores it:** `LogError#capture`'s detail builds the fields `ErrorContext` keeps
  and filters them as the async payload is filtered (`LogError.loggable_context`). It never prints the hash as
  given, because a direct `LogError.call` can pass the request itself, and its `inspect` carries the URL. With
  `filter_sensitive_data` off the row keeps the raw params and URL, but the detail withholds them: REQ-59 says
  "at any `log_level`". The reported exception's message is filtered as it is stored. `ErrorReporter`'s detail
  has no Context line, because its failure comes before RED has built the context it stores.
- **Sites:** each rescue is one site, named by class and method, with a qualifier where one method has two
  rescues (`Commands::LogError.enqueue_job (no connection in time)`). A plugin's site includes its name and
  hook, and a job's exhaustion site includes its class, so their keys stay distinct.

## Decision: The checkout-bound specs check the bound handed to Rails   (→ REQ-89)

**Context.** Ten examples in `host_conditions_spec.rb` and `capture_write_guard_spec.rb` proved REQ-20 by
timing a wait on a drained pool: no less than the bound less 5 ms, and no more than the bound plus 50 ms.
Main's run on `2503faf0` (Rails 7.2) took 0.2296 s where 0.15 s was the most allowed; locally, in CI's order,
it took 0.108 s; on the efficiency cores all ten took 0.165 to 0.30 s, with no GC inside the timed block. The
bound is handed to Rails as an argument: `CheckoutBudget#checkout` calls `super` with it, and Rails passes it
to `acquire_connection(checkout_timeout)`, private but the same in 7.2.4, 8.0.5.2 and 8.1.4.1.

**Alternatives.**
1. Widen the window (bound plus 200 ms, say).
2. Check the argument `acquire_connection` received, keep the lower limit, and set the upper limit halfway
   between the bound and the longer wait each example rules out (the pool's `checkout_timeout`, 0.5 or 1 s).
3. Stub the wait away and check only the argument.

**Case for 2.** The argument is exact on any machine. The lower limit still proves the wait happened, and
the halfway limit still fails a capture that waits the pool's own timeout, the defect REQ-20 is about.

**Case against 2.** It spies on a private Rails method, which a Rails release could rename; the spies would
then fail loudly, not pass. The halfway limit could still fail on a machine more than 0.35 s late to wake a
thread.

**Why not 1 or 3.** A wider window only moves the flake, and still can't tell a bound of 0.1 s from one of
0.2 s. Without a real wait, nothing proves the pool honours the bound.

**Decision.** Option 2, in both files, through one helper each.

**Falsifiability.** I would reverse this if `acquire_connection` changes its name or arguments in a supported
Rails, or any of the ten examples fails CI again on time alone.
**Fired-if.** manual

## Decision: Committed RED rows fail the transactional example that sees them   (→ REQ-90)

**Context.** `8ccdc73b`'s mysql row failed three `flush_missing_translations_spec` examples because an example
in another file had renamed a table inside the cleaner's transaction. MySQL committed the rename and the rows
before it, and the rows outlived the example; only an unrelated spec, later and in some orders, noticed.

**Alternatives.**
1. Check before and after every example run in the cleaner's transaction, and fail it, naming the tables,
   when any RED table holds a committed row; delete the rows so the next example starts clean.
2. Truncate every table after every example.
3. Leave it to review: DDL in a spec makes its file `:non_transactional`.

**Case for 1.** It fails the example that leaked, or the one right after a late write, instead of a stranger
much later. One query each time, an `EXISTS` per table joined by `UNION ALL`.

**Case against 1.** Two queries per transactional example on every database; a write that lands late from an
earlier example fails the next one, which the message says.

**Why not 2 or 3.** Truncating hides leaks and costs one statement per table per example. Review missed the
rename in #381.

**Decision.** Option 1, in `spec/support/committed_rows_guard.rb`, called by `database_cleaner.rb`.

**Falsifiability.** I would reverse this if the guard adds more than 30 s to a CI row's suite, or fails an
example whose rows were committed on purpose and can't be made `:non_transactional`.
**Fired-if.** manual

## Decision: The publish job's bundle stays out of Ruby's gem directory   (→ REQ-91, REQ-92)

**Context.** rc.2's publish job pushed the gem, then failed: release-gem v1.4.1 waits with `rubygems-await`,
which crashed under Bundler 4.1.1. v1.4.2 dropped it; v1.5.0 (dependabot's #380, with setup-ruby) waits with a
script of its own. Both candidates also went out without an attestation. release-gem v1.5.0 still signs with
`gem exec sigstore-cli:0.2.3`, run with `Bundler.unbundled_env`: the signer is meant to stay out of the
bundle, but `bundle install` had put the bundle's json 3.2.0 into Ruby's own gem directory, which `gem exec`
reads, and sigstore 0.2.3 (through protobug 0.1.0) can't parse its trusted root on json 3. Upstream has no
fix yet: protobug #333 and #334 are open, and sigstore-ruby #309 was closed as their duplicate.

**Alternatives.**
1. Install the publish job's bundle into `vendor/bundle` (`BUNDLE_PATH`), so the signer sees only Ruby's
   default json (2.9.1 on 3.4.12).
2. Wait for protobug, then sigstore, then release-gem's pin to move. No date; 1.0.0 is due by 2026-12-31.
3. Pin `json < 3` for the publish job only, through the Gemfile.
4. Uninstall json 3 before release-gem runs.
5. Turn attestations off.
6. Reverse ci-least-privilege's bundle decision to its option 3, whose reversal condition (no attestation)
   this fired: no Bundler in the publish job; `gem build`, a `sigstore-cli` signature and a hand-written tag
   push.

**Case for 1.** One line, and it restores the separation release-gem means to have. The bundle resolves to
the same gems as before; only where they are installed changes. Reproduced on Ruby 3.4.12 with rc.2's
runtime bundle, through the same call the patch makes: in Ruby's gem directory the signer loads json 3.2.0
and fails as rc.2 did; in `vendor/bundle` it loads 2.9.1 and gets past the trusted root (to the dummy
token's error). Every Ruby the workflow could move to ships json 2.x as its default (3.3: 2.7.2, 4.0: 2.18.3).

**Case against 1.** Only the next real release proves the attestation: the local probe stops before Fulcio
and Rekor. It leans on release-gem keeping the signer unbundled, and on a default json staying at 2.x.
`vendor/bundle` is inside the checkout: it stays out of git (`.gitignore`) and out of the gem (the gemspec
packages only `app`, `config`, `db`, `lib` and three files; 0 of 399 files with the folder present).

**Why not 2 to 6.** 2 has no date and would ship 1.0.0 unsigned. 3 makes the published bundle differ from the
one the test job ran, and adds a Gemfile branch only CI takes. 4 breaks `bundle exec rake release`, which
loads json 3.2.0 from that same directory. 5 gives up REQ-92. 6 rewrites release-gem's tag push and signing
by hand, and its first proof would also be a real release; the cause it removes is the one option 1 removes.

**Decision.** Option 1, with release-gem at v1.5.0 (the line #380 also changes).

**Falsifiability.** I would reverse this if the next release's publish log says "Failed to push with
attestation" again, or if `rake release` can't find the bundle in `vendor/bundle`.
**Fired-if.** manual

## Decision: Query loops become grouped queries, and specs that scan every page keep them out   (→ REQ-95 to REQ-103)

**Proposed 2026-12-24 and confirmed by the maintainer the same day.**

**Context.** Discussion #402: a user running rc.2 got `Prosopite::NPlusOneQueriesError` on the Analytics
and Correlation pages, had seen Bullet alerts on RED pages before, ran Prosopite over RED's suite and
posted an agent's report. Checked on 2026-12-24 at `5b596790`, in a scratch worktree, nothing committed
(probes and results: `tasks/scratch/query-loops/`):

- The report's totals hold. Whole-suite scan, report only: 978 notifications in 227 examples (reported:
  980 in 227), suite green at 7,682 examples.
- Per page, one request each, at 2 and then 5 of every dimension: five pages grow (REQ-95's figures), and
  the grouped call sites are the ones the report lists: `PlatformComparison` (five methods, each a loop
  over platforms around `EventVolume`), `ErrorCorrelation#errors_by_version` and `#errors_by_git_sha` (4
  queries per version or SHA), `#platform_specific_errors`, `AnalyticsStats#pattern_insights` (3 per type),
  `RecurringIssues#cyclical_patterns`, `UserImpactSummary#build_entries`.
- The audit found what the report did not:
  - `ErrorCorrelation#multi_error_users` and `AnalyticsStats#top_affected_users` look up one host user per
    row (`find_user_email`), the first with no limit, when `config.user_model` is set;
  - `ErrorsList` doesn't preload `application`, read per row by `_error_row`;
  - `problematic_releases` runs `errors_by_version` a second time, `resolution_time_by_platform` runs two
    or three times a page, and a new `EventVolume` asks the catalog whether `event_counts` exists every
    time (`EventCount.table_exists?` goes to the connection, on purpose, so a transient failure raises);
  - `_discussion` counts the comments once per comment, and the error page preloads two associations
    nothing reads;
  - in the background: `RetentionCleanupJob`'s per-bucket `accumulate`, `FlushSwallowedExceptions`, the
    per-thread application lookup in the trackers' `flush_all_threads!`, three rake tasks.
- Why they exist: `EventVolume` answers one grouping at a time, so a caller that needs two (platform and
  error type, platform and day) filters by the first in a loop; the flush commands were written as "find
  the row, then write it"; and nothing in the suite fails when a query moves inside a loop. The capture
  path has such a guard (`spec/integration/capture_query_budget_spec.rb`); pages and jobs have none.

**Alternatives for the fix.**
1. Cache the pages' results for longer. Hides the cost, and a host's detector still raises on a cold cache.
2. Tell hosts to allow-list RED's call stacks. Leaves the loops.
3. Set-based queries: `EventVolume` gains grouping by more than one column of the group row and by day
   with a column; the query objects ask once and fold in Ruby; lookups by id are batched; the flushes
   UPDATE first and INSERT on a miss, as `EventCount.accumulate` does.

**Alternatives for keeping them out.**
1. Prosopite on every example, raising (the report's proposal). 227 examples fail or need
   `prosopite: false`; most repeat an operation on purpose (several `LogError.call`, several `get`, paging).
   The signal is real in about 60 call sites and noise in the rest.
2. Count statements at two data sizes and require equal counts. Tests the property itself, on any
   adapter, and sees writes and catalog queries, which Prosopite doesn't (it records SELECTs only). It
   misses a statement repeated a fixed number of times from one call site, which still raises in a host.
3. Both, in three spec files, scanning one operation at a time: every GET route (one request), every job
   and flush (one run), one capture. Prosopite's own assertion (`Prosopite.n_plus_one_queries`) scans only
   the block, so nothing else in the suite changes.
4. Bullet as well. It reports what Prosopite can't see (an association loaded lazily whose repeats the
   query cache absorbs, a preload nobody reads), but it patches ActiveRecord by version, so every new Rails
   row in CI would wait for a Bullet release.

**Decision.** Fix 3. Guard 3, with `prosopite` in the Gemfile's development and test group only (the
publish job installs without it). Bullet is not a dependency: the page spec lists two applications, which
turns its one N+1 into a growth failure, the unread preload is pinned by a statement count on that table,
and Bullet is run by hand from `tasks/scratch/query-loops/` before the pull request opens.

What stays one statement per entry, with its reason beside it: the atomic UPDATE per storm entry and per
flushed key; the locked re-read of a resolved group in the storm flush; the savepoint around each INSERT
that may lose a race; `FindOrIncrementError` per crash file; one transaction per row in batch resolve, mute
and unmute, for the per-row result; `in_batches` paging; one job per webhook URL. On the capture path the
cached-id check and the three locked lookups stay (REQ-99).

Results don't change: each rewritten method keeps its return shape, and its existing examples pass
unedited. Where a grouped query changes a figure by rounding (`resolution_time_by_platform` rounds each
row before averaging today), the task says so and the maintainer decides before the code.

**Falsifiability.** We would go back to guard 2 alone if Prosopite's assertion disagrees between SQLite,
PostgreSQL and MySQL on the same page (its fingerprint differs by adapter), or fails on a CI row for a
reason that isn't a query loop.
**Fired-if.** manual

## Decision: Examples run outside the Rails executor   (→ REQ-108)

**Confirmed by the maintainer 2026-12-29 ("yes to all").**

**Context.** rspec-rails 8.1.1 (2026-12-23, rspec/rspec-rails#2935) wraps every example in
`Rails.application.executor.perform` when `config.active_support.executor_around_test_case` is true, and the
dummy app's `load_defaults` makes it true. Under the wrap the query cache stays on for the whole example, and
a request's own executor does nothing because one is already running: two requests in one example share a
query cache, which no two requests in a host ever do. #372 (rspec-rails 7 to 8.1) failed six examples on
every Tests row and eight on PostgreSQL: the query-count examples saw their statements as cache hits, and
two migration examples no longer saw a capture on another thread wait for the migration's lock. Its earlier
green run had resolved 8.1.0, before the change.

**Alternatives.**
1. Set `executor_around_test_case = false` in the dummy app.
2. Keep the wrap and change the eight examples: turn the query cache off in `QueryGrowth.measure`, and rework
   the two lock-wait examples.

**Case for 1.** One line, in the test app only (no host loads it). Each request in a request spec keeps an
executor and a query cache of its own, as in production, and the suite keeps the conditions it was written
under: with it, the 64 examples of the four files pass on PostgreSQL under rspec-rails 8.1.2.

**Case against 1.** RED's suite runs unlike a new app's default, so a bug that shows only under the
example-wide executor would not show here. CurrentAttributes and ExecutionContext are still reset after each
example: rspec-rails includes their test helpers when the wrap is off.

**Why not 2.** It leaves every request spec running with one query cache across its requests, which a host
never does, and each query-count or thread example written later would have to work around it.

**Decision.** Option 1.

**Falsifiability.** I would reverse this if rspec-rails or Rails removes `executor_around_test_case` or makes
the example-wide executor unconditional, or if a bug reaches a user that only the example-wide executor
would have shown.
**Fired-if.** manual

## Decision: A storm flush commits in chunks, each with its own ledger row   (→ REQ-116, REQ-110)

**Agreed by the maintainer 2026-12-29 ("yes to all"); the ledger detail below is new and waits for their yes.**

**Context.** `FlushStormCounts#call` applies a whole batch in one transaction, so every group it touches stays
locked until the last one is written: 0.7 to 2.1 s for 1,000 groups. A sync capture of one of them waits that
long (`capture_connection_timeout` bounds only the pool checkout). Exactly-once rests on one
`StormFlushBatch` row per batch (`batch:<batch_id>`, or a content digest), inserted in the same transaction as
the counts. Committing in chunks with that one row breaks it: a retry after chunk 2 fails replays chunk 1.

**Alternatives.**
1. Chunks of about 100 groups, each its own transaction with its own ledger row,
   `batch:<batch_id>:<chunk digest>` (content digest of the chunk's entries for a batch with no id).
   Chunks are cut from the payload alone, sorted by the entry's own hash and environment, so a retry cuts the
   same chunks whatever the database holds; within a chunk the groups are still taken in `#in_lock_order`.
   (Superseded 2026-12-29 for the order within a chunk: groups are now locked by id, see "A storm flush
   locks its groups by id" below.)
   The batch's old one-row digest is checked too, so a batch rc.2 applied and a queue redelivers after the
   upgrade is still skipped.
2. One transaction, and a short lock timeout on the sync capture's write (it gives up, as on a starved pool).
3. Both.

**Case for 1.** The lock is held for one chunk, so the wait is bounded at the source for every writer, sync
capture, dashboard action and another flush alike, and no capture is given up. Exactly-once holds per chunk
by the same rule as today (claim and counts in one transaction), and lock order holds: each transaction takes
its own groups in the global order, so no cycle can form across chunks. Entries with the same hash are in
the same chunk, so the rule that keeps them together (T101) still holds.

**Case against 1.** A flush that fails halfway leaves some chunks applied: the counts are in, and a retry
applies only the rest, which is correct but visible as a partly-counted storm for the time between. The
ledger gains one row per 100 groups instead of one per batch (retention already deletes it by age). The
storm episode and the timing gap are recorded once per flush, after the last chunk.

**Why not 2.** A capture that times out is a lost error, the thing RED exists to keep; and it leaves every
other writer waiting the full flush. Kept as the fallback the maintainer accepted in principle if 1 measures
over budget.

**Decision.** Option 1, at 100 groups a chunk.

**Falsifiability.** I would reverse this if a sync capture behind a 100-group chunk waits more than 250 ms
on PostgreSQL in the test, or if any retry, replay or upgrade case applies a count twice.
**Fired-if.** manual

## Decision: A storm flush locks its groups by id, then writes them   (→ REQ-110, REQ-116)

**Confirmed by the maintainer 2026-12-29 ("yes to all").** Replaces T101's order (the hash a group is stored
under, then the environment), which was task text, not a record.

**Context.** T108 reproduced deadlocks on PostgreSQL that T101's order lets through: a group moving from its
v1 to its v2 hash between one flush's read and another's lock, two v1 groups moving to one v2 hash, and other
writers that take several groups (batch delete, retention, the backfills, cascade detection). No hash can
order groups for every flush: the stored hash changes with the move, one v1 hash covers several v2 groups,
and one v2 group has several v1 hashes.

**Alternatives.**
1. Per chunk, read the groups, lock them all in one `SELECT ... ORDER BY id FOR NO KEY UPDATE` (`FOR UPDATE` on
   MySQL), check them against the read, and start the chunk over if one changed or an INSERT is refused by a
   group the chunk doesn't hold, at most `CHUNK_ATTEMPTS` (5) times; then insert and move groups in v2-hash
   order, and write event buckets by (group id, time). The other writers lock by id too.
2. Keep T101's order and fix each case on its own.

**Case for 1.** Ids never change, so every writer that locks by id takes shared groups in one order, and new
writers have one rule to follow. `FOR NO KEY UPDATE` doesn't block the foreign keys' KEY SHARE lock, which
`FOR UPDATE` did (cascade detection deadlocked on it).

**Case against 1.** A chunk that keeps finding its groups changed does its read again, up to 5 times; the 5th
attempt takes what it finds, so a deadlock is still possible there, rolled back and retried by the job. One
more statement per chunk (the lock).

**Why not 2.** Each case needs its own order, and the next writer would bring another.

**Decision.** Option 1.

**Falsifiability.** I would reverse this if a storm flush deadlocks with another flush or a writer that locks
by id, on PostgreSQL, in any test or report.
**Fired-if.** manual

## Decision: Cascade patterns kept bounded by retention, and detection read in slices   (→ REQ-114, REQ-115)

**Agreed by the maintainer 2026-12-29 ("yes to all"); the running sum in (b) is new and waits for their yes.**

**Context.** 64,535 patterns came from one heavy hour, and none is ever deleted. Probability is only known
once a pattern is stored (`CalculateCascadeProbability`), and the error page shows cascades from 0.5
(`Queries::ErrorCascades`). Detection took +290 MB at 20,000 occurrences an hour: it plucks the whole window,
and `patterns_found` keeps an array holding every delay of every pair. At about 5.5 occurrences a second a
parent has around 330 children within 60 s, so the arrays, not the plucked rows, are most of it. Slicing the
read alone leaves them, since `patterns_found` lives across slices.

**Alternatives.**
1. (a) Retention deletes patterns below 0.5, or with no probability, not detected for 30 days; (b) detection
   reads its window an hour at a time, with the 60 s window's overlap so a pair across a slice boundary is
   counted once, and keeps per pair a count and a delay total.
2. Filter at 0.7 when a pattern is detected.
3. Cap the patterns kept per error.

**Case for 1.** Nothing the dashboard shows is deleted, and a pattern shown again comes back the next time
it is detected. Memory is bounded by one slice of rows plus the distinct pairs; the average is the same
number (total / count).

**Case against 1.** Between deletions the table still grows with 30 days of distinct pairs. The 0.5 is the
page's default, so it becomes a named constant both read.

**Why not 2 or 3.** 2 hides the 0.5 to 0.7 cascades the page shows; 3 drops real ones by an arbitrary rank.

**Decision.** Option 1. Amended 2026-12-29 ("yes to all"): the delete runs at the end of each cascade
detection and in retention whatever `retention_days` is, so every host that creates patterns bounds them
(retention isn't scheduled by the gem, and `nil` keeps errors, not hidden patterns). The probability itself
is T115's.

**Falsifiability.** I would reverse this if, after retention, a host's pattern table still grows past
100,000 rows in 30 days in a measured run, or if detection at 20,000 occurrences an hour still peaks over
+50 MB.
**Fired-if.** manual

## Decision: The search count stops at 1,001, and paging goes on without a count   (→ REQ-117)

**Agreed by the maintainer 2026-12-29 ("yes to all"); paging past 1,000 is new and waits for their yes.**

**Context.** On PostgreSQL a word in every row makes the pagination COUNT recompute `to_tsvector` per row (1.1
to 2.4 s at 50,000 groups). A COUNT over `LIMIT 1001` stops at the 1,001st match. With a capped count alone,
Pagy shows 40 pages and a result past the 1,000th can't be reached.

**Alternatives.**
1. Count at most 1,001; at 1,000 or fewer paginate as now; above, show "1,000+" and paginate with Pagy's
   `:countless` (it reads one row past the page to know there is a next).
2. Capped count only.
3. A stored tsvector column (rejected by the maintainer: a migration on the largest table, PostgreSQL only).

**Case for 1.** Every result stays reachable, the count is bounded on every adapter (LIKE on SQLite and MySQL
also scans), and a selective search is unchanged.

**Case against 1.** Above 1,000 there are no page numbers past the current one, only next and previous.

**Decision.** Option 1.

**Falsifiability.** I would reverse this if the capped count of an all-matching word on PostgreSQL at 50,000
groups still takes more than 100 ms.
**Fired-if.** manual

## Decision: The breadcrumb and system-health pages narrow their rows in SQL   (→ REQ-118)

**Agreed by the maintainer 2026-12-29 ("yes to all").**

**Context.** Each of the eight pages reads every row with breadcrumbs or a health snapshot in the window, 500 at
a time, and parses its JSON in Ruby. Both columns are `text`, written by `to_json`, compact, with the
category under `"c"` (`BreadcrumbCollector`) and the snapshot's keys at the top level.

**Alternatives.**
1. Add a LIKE on the category or key (`breadcrumbs LIKE '%"c":"deprecation"%'`, `system_health LIKE
   '%"job_queue":{%'`), keep the 500-row paging and the guide's allow-list.
2. Aggregate the JSON in SQL, per adapter.

**Case for 1.** Portable, the same parsing code, and rare categories (deprecation, action_cable,
active_storage, llm) skip almost every row.

**Case against 1.** Read before coding: N+1 and cache health need `sql` and `cache` crumbs, which nearly every
trail has, and every snapshot has `connection_pool`, so those pages narrow little. N+1 (1.75 s) is the page
over 1 s, and its detector normalises SQL in Ruby, which SQL JSON functions can't do.

**Decision.** Option 1 for all eight, then measure at 50,000 groups. Measured 2026-12-29: N+1 5.3 s, Database Health 1.8 s, Cache Health 1.3 s,
Job Health 1.0 s, the rest 0.25 to 0.6 s. Most of the rest is not parsing: the `after_find` scrub walks every
column, loaded or not, and `NplusOneDetector.normalize_sql` runs three `gsub!` per crumb. Amended 2026-12-29
("yes to all"): the scrub checks only loaded columns, `normalize_sql` is remembered per statement for one
page load (bounded), LLM Health reads its two categories in one pattern; then measure again, and a page
still over 1 s goes back to the maintainer (N+1's options: a cap on the errors read, or a cached result). A page still over 1 s goes back to the
maintainer with options before more code (as agreed).

**Falsifiability.** I would reverse this if a row RED writes holds the category in a form the LIKE misses
(the test writes rows through the real capture path, sync and async, to prove it can't).
**Fired-if.** manual

## Decision: Cascade probability is a running share of the parent's occurrences   (→ REQ-124, REQ-114)

**Chosen by the maintainer 2026-12-30 ("yes to all", option 1). Superseded in part the same evening: N gets its own column and runs record `counted_until` (see "Decisions of 2026-12-30 (evening)").**

**Context.** Probability = (times the child followed the parent) / (all the parent's stored occurrences).
The top counts pairs, the bottom parents; the top grows by 1 a run for a known pattern while a new one gets
the full count; the bottom is every stored occurrence, which occurrence retention shrinks. Measured (SQLite):

| Case | True share | Stored |
|------|-----------|--------|
| every parent followed, 30 an hour, five hourly runs | 100% | 1.0, 0.517, 0.356, 0.275, 0.227 |
| 1 of 10 parents followed by 20 children | 10% | 2.0 |
| 12 of 20 parents followed, one 2 h run | 60% | 0.6 |
| the same data in two 1 h runs | 60% | 1.0 |
| 3 of 10, a 24 h lookback run hourly 8 times | 30% | 1.0 |

The page shows probability as a percentage (red from 70%, yellow from 50%, hidden below), frequency as
"Nx" and the average delay, sorted by probability. The spec that expects 2.0 came with `d167e1ea` (#406)
and pins the old behaviour.

**Alternatives.** Common to all: a parent occurrence counts once however many children follow it, and the
delay is to the first child.
1. A running share. F = the parent's occurrences the child followed, N = the parent's occurrences in the
   windows scanned, p = F/N. No column for N: N = F/p, with p stored unrounded. Each run stores F+f and
   (F+f)/(N+n); a known pattern whose parent occurred without the child gets f = 0 and n added.
2. The latest run only, overwritten each run.
3. Recount 30 days of stored occurrences each run.

**Case for 1.** The share is right after one run and stays right over many; splitting the same data over
runs gives the same number; retention can't move it; no migration.

**Case against 1.** N inside p needs a comment, and a column at the next allowed migration. A lookback
longer than the interval scans occurrences twice: p stays right, F is inflated (the guides already say to
use a lookback equal to the interval). A pair seen under 3 times in its first window is still not stored.
Every known pattern of every parent active in the window is written each run (to be measured). History
never fades. Old rows can't be converted.

**Why not 2 or 3.** 2 is jumpy: one bad hour hides, and T103's delete can then remove, a good cascade. 3
re-reads 30 days every run, and occurrence retention under 30 days shortens it.

**Decision.** Option 1. Tests: the five cases above give 1.0 hourly, not stored, 0.6, 0.6 and 0.3; one run
equals the same data split; occurrence retention doesn't move p; MySQL's single-precision FLOAT keeps N
within 1 at 1,000,000; the 2.0 and "+1 a run" specs are rewritten.

Open, for the maintainer (2026-12-30):
- (i) How rc.2's rows go. They can't be converted, and neither a column nor a table tells an rc.2 row from
  a new one, and rc.3 adds no migration. Left alone, N = F/p is wrong for them: a pattern stored at 0.227
  (F 34, N 150) needs about 4 hourly runs to reach 50% and about 37 to reach 90%, and one stored at 2.0
  shows over 100% until diluted.
- (ii) The end of a run's window. A run judges every parent up to now, and the next run starts after them,
  so a parent in a run's last 60 s never sees its child: an every-time cascade run hourly stores about
  0.983 (59/60). Judging only parents whose window has passed, and starting the next run there, removes it.

**Falsifiability.** I would reverse this if a stored share differs from a direct count over the same
windows by more than 0.01, or if detection at 20,000 occurrences an hour gets more than twice as slow.
**Fired-if.** manual

## Decisions of 2026-12-30 (evening): the second research round   (→ REQ-112, REQ-121, REQ-124, REQ-129, REQ-130, REQ-131, REQ-133 to REQ-142)

**Chosen by the maintainer 2026-12-30, every recommendation, after research into the alternatives. The full
records, with every alternative, measurement and reversal condition, are in `.shipkit/research/rc3-round2/` (one file per area); each
summary below gives the choice, the main case against and when to reverse it.**

- **Cascades (`cascades.md`).** Two columns (`parent_occurrences`, `counted_until`) in one migration; F, N, p and
  `counted_until` written together; runs judge parents up to now − 5 min, a known pattern from its own
  `counted_until`; NULL `counted_until` marks rc.2's rows (hidden, restarted, deleted after 30 days by T103 (a));
  the chance rule of REQ-131; `upsert_all` per chunk; documented schedule hourly with `lookback_hours: 24`; the
  card shows "F of N". Rejected: N = F/p, latest run only, a fixed recount, a decaying share (later, on N), an
  hourly tally table, computing on page load (24–26 s on MySQL). Against: a migration in rc.3; the chance rule
  delays cascades onto frequent children (~33 sightings at 50/h). Reverse if a stored share differs from a direct
  count by over 0.01, detection at 20,000/h with lookback 1 is slower than before, or a host reports a real cascade
  the rule kept out.
- **Deletes (`deletes.md`).** Claim the groups (`error_hash = 'deleting:<id>'`, committed), delete dependents
  unlocked, then lock and delete stragglers and groups; retention finishes claims left by a crash. Rejected: all
  under the lock, an unlocked first pass, a status column (keeps the identity slot), ON DELETE CASCADE (migration,
  wait still linear), deferred constraints (PostgreSQL only). Against: a won't-fix group recurring mid-delete comes
  back open; a crash leaves a visible part-deleted group. Reverse if a capture waits over 100 ms on a claim of
  1,000 groups on PostgreSQL, or a claimed group is ever found by a capture or a flush. Occurrence retention locks
  the occurrences it deletes (reverse if it deadlocks); occurrence and context in one transaction (reverse if a
  PostgreSQL capture gets over 0.5 ms slower at the median); a failed batch delete returns the real count and
  dispatches once for what went (reverse if a plugin needs all-or-nothing); BatchMuteErrors one transaction per row
  in id order; long text per REQ-141 (reverse when a migration window makes `muted_reason` text).
- **SQLite (`sqlite.md`).** An opt-in `ErrorLogsRecord.write_transaction` used by every RED write; on SQLite before
  Rails 8, timeout 0 inside, sleep in Ruby, retry from the start, restore the host's `busy_timeout`; one deadline
  per capture. Rejected: per-site retry (`fc98ae5d`, 2 of 6 sites, the stall stays), BEGIN IMMEDIATE from RED (the
  host's writes failed), a re-run inside `ErrorLogsRecord.transaction` (re-runs host blocks), documenting Rails 8
  only. Against: a new writer must use it (a spec lists RED's transactions); 9 of 1,600 captures still timed out at
  debug level. Reverse if RED drops Rails 7.2 (delete it) or a 7.2 run shows a failed host write or a stall over 1 s
  starting in it. On Rails 8 the capture's wait for SQLite's lock stays the host's; `capture_connection_timeout` is
  documented as bounding the wait for a connection. RED supports Rails 7.2 through 1.x unless the maintainer says
  otherwise.
- **Applications (`applications.md`).** One lookup by name with T110's create, no `Rails.cache`, for every caller;
  LogError's fallback goes. The crash import keeps a file on a retryable store error up to 7 days, stops at the first
  connection error, holds a lock per file. A cache helper treats a cache error as a miss on the pages (REQ-138).
  Against: a sync first-ever capture meeting a transient database error is lost (the worker still retries).
  Reverse if the lookup is over 10% of a capture's time on a real host, or captures are reported lost to it.
- **Breadcrumbs (`breadcrumbs.md`).** `BreadcrumbCollector.without_trail { }` around RED's entry points and
  `with_trail { }` around host code RED calls; replaces T113's key pattern and T117's transaction flag and
  overrides (the table filter stays); materialize a host's unused BEGIN first; REQ-139's harvest fix. Against: a new
  entry point that forgets the scope leaks. Reverse if host activity goes missing because of the scope.
- **Chaos ports (`misc.md`).** `rails server -p 0`, port read from Puma's log, servers stopped by their own pids,
  per-run files under `mktemp -d`, in both scripts. Reverse (add a lock) if a timed check fails only in overlap.
- **Separators (`misc.md`).** `red.number.delimiter` in the 11 locales, `red_number`, and RED's backend formatting
  an Integer `%{count}`; always grouped from 1,000. Reverse if RED takes on rails-i18n.
- **Wording (`misc.md`).** "Often follows" for cascades; a docs spec rejects the old phrases.
- **Grouping through symlinks (REQ-143), chosen 2026-12-30: amends "The v2 fingerprint recipe".** A text
  frame's path is resolved with `File.realpath` (cached in a bounded cache, raw path on any error, never for a
  client-reported `SyntheticException`), and the boot-time `ENV["PWD"]` is an alias for `Rails.root` when its real
  path is `Rails.root`. Live hashes don't change. Rejected: live frames by `path` (orphans live groups), PWD alone
  (symlinked folders stay split), a third lookup slot for the old text hash (option F: no regroup, one more lookup
  on every capture path), `pwd -P` in the chaos script (hides the defect). Against: a group stored only from text
  backtraces in a symlinked location starts a new group once after the upgrade. Reverse if a host's live hash
  changes on upgrade, or the realpath cache shows in a capture's profile.

Superseded by these: the running share's N = F/p and its two open points (the record above), the "only
application" rule and the create-after-failure (REQ-112 below), and the held REQ-130 fix `fc98ae5d`.

### Smaller changes for rc.3 (one obvious way each)
- **Superseded 2026-12-30 (evening) by one lookup without the cache.** **REQ-112 (T112), chosen 2026-12-29.** When the application lookup fails with anything but a connection
  timeout, `LogError` reads the application by name, falls back to `Application.first` only when it is the
  only application, and otherwise gives the capture up with its failure line.
- **REQ-121 (T113).** The breadcrumb subscriber leaves out RED's own cache keys (`error_dashboard/`), as it
  leaves out RED's own SQL.
- **REQ-122 (T114).** A flush that reopens a resolved group whose identity an open group holds claims the
  conflicting row, as `FindOrIncrementError#claim_conflicting_row` does (REQ-79).
- **REQ-123 (T94), chosen 2026-12-29.** CI keeps resolving gems fresh, as a host does, and a scheduled run on
  main each day resolves them again, so a gem release shows red within a day.
- **REQ-112.** `FindOrCreateApplication#create_new` creates in a savepoint (`transaction(requires_new: true)`)
  and on `RecordNotUnique` reads the row the other process made. On MySQL the re-read uses a locking read, so a
  caller's REPEATABLE READ snapshot can't hide the row.
- **REQ-113.** `untracked_sql` becomes a derived table filtered on `occurrence_count > tracked`.
- **REQ-119.** One `upsert_all` per batch on `index_red_event_counts_on_group_and_bucket`, adding to the
  stored count (`count + excluded.count` on PostgreSQL and SQLite, `count + VALUES(count)` on MySQL and
  MariaDB). The batch's rollback on a failed write stays.

- **REQ-125 (T116), chosen 2026-12-30.** A flush that gives an environment-less group the entry's
  environment, when an open group holds the identity that makes, does it in a savepoint and on
  `RecordNotUnique` counts on the group holding it, as T114 does for a reopen (REQ-122).
- **Superseded 2026-12-30 (evening).** **REQ-112 follow-up (T112), chosen 2026-12-30.** When the lookup fails and no application is stored at
  all, the capture creates its application once under its real name, through
  `FindOrCreateApplication`'s race-safe create (T110); it gives up only if that create fails.
- **REQ-126 (T122), chosen 2026-12-30.** `BatchDeleteErrors` retries once on `Deadlocked`, the way a capture
  does (T108 (a)), and returns `success: false` only when the retry fails.
- **Superseded 2026-12-30 (evening) by the claim (REQ-133).** **REQ-127 (T119).** `delete_with_dependents` locks its groups by id before it deletes their dependents.
- **REQ-128 (T118).** `MuteError` writes the comment and the group in one transaction (`requires_new: true`).
- **Superseded 2026-12-30 (evening) by the trail scope.** **REQ-121 amendment (T117).** The breadcrumb subscriber leaves out the transaction statements of RED's own
  writes.
- **REQ-129, REQ-114 amendment, REQ-130 (T120).** The card's wording follows the guides (eleven locales);
  `ADVANCED_ERROR_GROUPING.md` says detection reads an hour at a time; the rake task deletes hidden patterns
  through the job's delete; REQ-130's fix is chosen once it is reproduced.
- **REQ-117 amendment (T121).** The pager's from, to and total and the unresolved count go through the
  helper that writes the list's totals (`8dfb0eb0`).
- **REQ-118, accepted 2026-12-30.** N+1 Queries stays at 1.56 s with 50,000 groups; the memo stays at
  50,000 entries.

## Data / interface changes
- **Config, new and frozen at 1.0:**
  - `occurrence_retention_days` (nil) → REQ-23, REQ-24
  - `dashboard_actor` (nil) → REQ-36 to REQ-38
  Decision 0002 gets a dated scope note allowing these two.
- **Config, kept by S1 (2026-11-20):** `isolate_capture_writes` (true) and `capture_connection_timeout` (0.1)
  → REQ-17 to REQ-20, REQ-22, REQ-51 to REQ-53. These are fixes to the capture path rather than features, but
  they are still public names, so decision 0002's note covers them too.
- **New service:** `Services::CaptureWriteGuard` (internal; not in `docs/PUBLIC_API.md`), with a `prepend` on
  `ActiveRecord::ConnectionAdapters::ConnectionPool#checkout` (`CaptureWriteGuard::CheckoutBudget`), installed the
  first time a capture's write is guarded (T30's amendment, 2026-11-25).
- **Config default, changed by S2 (2026-11-20):** `log_level` goes from `:silent` to `:error`, in the library and the
  installer's template → REQ-58. The name already exists, so no new name is frozen. Intake decision 8 made this
  default subject to the spike; the maintainer accepted it after reading the evidence.
- **New service:** `Services::CaptureFailureLog` (internal; not in `docs/PUBLIC_API.md`) → REQ-54 to REQ-57.
- **Jobs:** `ApplicationJob#retry_job` rescues `NotImplementedError` and calls `retry_unschedulable(error)`, which
  `TransientDelivery` overrides (internal) → REQ-63.
- **Jobs:** `log_arguments = false` on `AsyncErrorLoggingJob` and `StormFlushJob` → REQ-60.
- **Migration:** two nullable booleans on `rails_error_dashboard_error_logs`: `resolved_by_verified` and
  `muted_by_verified` → REQ-37 (three until 2026-11-28; the audit actor amendment took out
  `assigned_to_verified`).
- **Migration:** the PostgreSQL-only repair of `index_error_logs_on_group_identity` → REQ-48.
- **Complete-schema migration:** `user_id` defaults to `:bigint` for fresh installs → REQ-16.
  `spec/dummy/db/schema.rb` follows, checked by `bin/check-schema-parity`.
- **Async job context:** `_identity_v1` and `_identity_version: 2` → REQ-5, REQ-6.
- **Storm buffer entries:** `opaque_identity_v1` → REQ-5.
- **Event count buckets:** `rails_error_dashboard_event_counts` also holds the events of occurrences deleted
  by age (no schema change) → REQ-64.
- **Notification jobs:** an optional `claimed_at` argument → REQ-31. Webhook dispatch: one job per URL
  → REQ-32.
- **Webhook header:** `X-Error-Dashboard-Delivery` → REQ-32.
- **`CreateIssue` result:** gains `code:` → REQ-35.
- **Gemspec metadata:** `rubygems_mfa_required` → REQ-14.
- **Dashboard responses:** under a host policy, the dashboard's copy gains `style-src-attr 'unsafe-inline'`
  → REQ-43.
- **CDN:** the highlightjs-line-numbers plugin is no longer loaded; RED numbers the source viewer's lines
  itself → REQ-42.

## Decision: Frames under a per-deploy release directory (→ REQ-147, REQ-154), chosen 2026-12-31

**Context.** With `Rails.root` below the release directory (`releases/<ts>/apps/web`), 5 of 6 errors opened a new
group on every deploy; stored frames kept the deploy path or lost an engine's name (`deploy-paths.md`).

**Alternatives.** 0 document `custom_fingerprint` only; 1 relative to `releases/<name>/`; 2 option 1 plus directories
named by a timestamp or commit; 3 timestamp segments as `*`; 4 a path gem's name; 5 `Bundler.root`; 6 relative to any
shared ancestor; 7 a setting listing the roots.

**Case for 2.** The only option measured at 0 new groups on all three layouts, 0 regrouped on a fixed path and 0 false
merges; ~0.7 us per identity, ~5 us per stored 50-line backtrace.

**Case against 2.** A naming rule: `build-412`, blue/green and Nix names, and an all-digit 7-character commit (~3.7% of
deploys), are missed. Readers need work for `../../` frames.

**Decision.** Option 2, for identity and stored frames, with the reader work; engine `lib/` crashes also look up their
old form; the root travels with async jobs (REQ-154). The opt-in setting for other names waits for a report.
I would reverse this if an issue shows a release directory named in a way the rule misses (the setting on the first
report, option 6 in 2.0 on the third), or if any fixed-path install's live hash changes on the upgrade that ships it.

## Decisions of 2026-12-31 (the second round), chosen by the maintainer
- **Accepted for rc.3, documented (REQ-173):** two concurrent deletes of the same errors can both announce them;
  a recurrence of a deleted error can open a new issue; retention's own count includes claims it finished for a
  live delete (a live claim and a dead process's claim are the same row; claim ownership, likely a migration, is
  for 1.x); old-version storm entries keep their full path once; a batch delete can fail on a MySQL deadlock
  under heavy capture load (it reports it); the retry limit bounds when a retry starts (81 ms worst seen).
  Reverse if a user reports any of them as a problem in practice.
- **Live updates (T162/T163):** the 60 s pause after a failed or slow publish is built; publishing from a
  background thread (option A) is not built now. Reverse if a host reports capture latency from a slow but not
  failing cable adapter.
- **SQLite before Rails 8 (T158):** `capture_connection_timeout` stays 0.1 s; the guide states the expected loss
  (heavy host writes: 117 of 1,600 at 0.1 s), warns about debug logging, and puts async_logging beside the
  immediate-mode recipe (0 lost). Reverse if the lighter load at 0.1 s loses over 2%, or a 7.2 SQLite host
  reports over 1% of a day's captures lost as "database is locked" at info level.
- **Built (REQ-171, REQ-172):** an engine's app/ crash frames keep its name; one retry limit per capture.
