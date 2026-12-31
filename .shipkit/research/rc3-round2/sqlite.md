# SQLite area: items 7 and 8 (T120, T126), one design for both
Base 5e1e4efa. sqlite3 2.12.0, Ruby 3.4.5, Rails 7.2.4 and 8.1.4.1, macOS. Other agents were using the machine.
Probes: variant.rb (prototypes), load_spec.rb, others_spec.rb, hold_spec.rb, freeze_spec.rb; sum.py totals the raw output in out*.txt.

## Result
The held fix (fc98ae5d) is right to re-run the transaction, but it is not the best long-term form:
1. It covers 2 sites; 4 more fail 5 of 5 when another write is forced in.
2. It leaves a second defect of the same cause: RED's `INSERT INTO ..._error_occurrences` begins with a write, so it waits
   inside SQLite, holding Ruby's lock. If a host thread holds the write lock and yields (I/O inside a transaction), the
   whole process stops for the host's timeout, about 5.2 s. Also there before the fix.
Recommended ("final"): one opt-in method, ErrorLogsRecord.write_transaction. Before Rails 8 on SQLite, RED never waits
inside SQLite: timeout 0 for that transaction, sleep in Ruby, start again, then put the host's timeout back.

## Source facts
- AR 7.2.4 begin_db_transaction calls `conn.transaction` with no mode; the gem's default is deferred. `timeout:` becomes
  `busy_timeout` (waits in C, keeps the GVL). new_client passes database.yml's keys to the gem, so
  `default_transaction_mode: immediate` works on 7.2 from database.yml. `transaction(isolation:)` takes only
  read_uncommitted there: no route to IMMEDIATE.
- AR 8.0/8.1: IMMEDIATE by default (rails#50371) and `busy_handler_timeout=` (rails#51958), which sleeps in Ruby.
  I found no backport to 7.2.
- SQLite: a read-to-write upgrade fails with SQLITE_BUSY when another connection has written or is writing.
- enhancedsqlite3 and litestack: IMMEDIATE plus a handler that sleeps 1 ms, set on the whole connection. solid_queue #309:
  separate database, `retries:` for `timeout:`, or an initializer.
- Rails 7.2's security support ended 2026-08-09. RED still supports it.

## Measured (Rails 7.2; captures lost / host writes failed / rounds with a stall over 1 s)
S1: 4 capture processes, 1,200 captures a round. S3b: one process, host writer that sleeps 4 ms inside its transaction,
2 capture threads. S4: 2 processes, each a host writer, 2 capture threads, 1 CPU thread.
| variant | S1 lost | S3b, info log | S4, info log | S3b, debug log | S4, debug log |
| none (5e1e4efa), 10 rounds | 1,704 of 2,400 (2 rounds) | 968 of 1,600 / 0 / 7 | 1,329 of 3,200 / 0 / 0 | 860 of 1,600 / 0 / 2 | 1,673 of 3,200 / 0 / 0 |
| opt-in method, re-run only (held fix's mechanism), 10 rounds | 0 of 2,400 (2 rounds) | 0 / 0 / 6 | 0 / 0 / 0 | 2 / 0 / 5 | 16 of 3,200 / 0 / 0 |
| same + busy_handler_timeout during a capture, 10 rounds | 0 of 2,400 (2 rounds) | 0 / 0 / 0 | 0 / 0 / 0 | 0 / 0 / 0 | 69 / 49 of 1,499 / 9 |
| final, 5 rounds | 0 of 6,000 | 0 of 800 / 0 / 0 | 0 of 1,600 / 0 / 0 | 0 of 800 / 0 / 0 | 9 of 1,600 / 0 / 0 |
- The held commit itself ("retry" runs): 0 of 2,400 lost in S1; S3b stalled in 1 of 2 and 1 of 5 info rounds.
- Every stall the WHO runs attributed in "none" and "re-run only" had the occurrence INSERT waiting.
- BEGIN IMMEDIATE with a Ruby wait (begin): 0 lost and no stall in 7 info rounds of S3b, but at debug level host writes
  FAILED: 25 of 80 in one S3c round, 6 of 38 in one S3b round, stalls in every round of the 4-round run. RED holds the
  write lock through its reads and gives up the GVL to log; the host's own wait in C then blocks RED's thread.
- final: counted events and occurrence rows equal captures in every scenario. "Re-run only" lost one occurrence row of 320
  in a round that stalled.
- final, 4 other writers, write forced in: 5 of 5 pass each (before: 0 of 5). On 8.1: 0 lost, 0 stalls, 3 rounds.
- The 4 writers were only tested one forced write at a time, not under load.
- Host fixes on 7.2, no RED change, debug log, 1 round: `default_transaction_mode: immediate` alone is harmful (S3b: 1 of 3
  host writes failed, 6 stalls in 30 s); with a busy_handler_timeout initializer 0 lost, 0 failed, 0 stalls, like 8.1;
  `retries: 1000` for `timeout:` still lost 885 of 1,200.
- A 2 s lock held by another process: 7.2 gives up after 102-107 ms (all re-run variants). 8.1 blocks the sync capture for
  1,985-2,001 ms, so capture_connection_timeout does not bound it there.
Not explained: why busy_handler_timeout made host writes fail in S4 at debug level when re-running did not.

## Decision record
Context: above.
Alternatives
 a. Held per-site retry. Correct where applied; 2 of 6 sites; the 5.2 s stall stays.
 b. BEGIN IMMEDIATE from RED on 7.2. Covers every site without re-running code, but can make the host's writes fail.
 c. busy_handler_timeout on RED's use of the connection. Removes the S3b stall; host writes failed in S4 at debug level.
    Set for good on the host's connection it changes the host's behaviour, and a handler of the host's can't be read back.
 d. Nothing, document Rails 8. Loses 71% of captures in S1; the README says 7.2 is supported.
 e. Host configuration, documented. Works only as the pair (IMMEDIATE + handler). Good advice, not a fix RED can rely on.
 f. Write first. Waits in C: 2,110 ms of 2,000 measured earlier; needs an adapter branch in each writer.
 g. Re-run inside ErrorLogsRecord.transaction. Covers all at once, but re-runs any block, a host's or plugin's too
    (`ErrorLog.transaction { charge_card }`), and Rails' own saves with their callbacks. Rejected on host safety.
 h. final: opt-in write_transaction with timeout 0 inside.
Case for h: one mechanism, 0 host failures and 0 stalls in what I ran; only blocks RED wrote are re-run; PostgreSQL, MySQL
 and Rails 8 take the plain path.
Case against h: a new writer must remember to use it (a spec can list RED's `.transaction` calls); it touches the raw
 connection; it serves a Rails version past its end of life; 9 of 1,600 captures still ran out of time at debug level.
Decision: h. Details:
 - Only outermost, never once the block has finished, never inside a caller's transaction (as fc98ae5d).
 - Read the host's timeout with PRAGMA busy_timeout. 0 means none or a handler of the host's: leave it. Restore in ensure.
 - Limit: capture_connection_timeout in the host's request (through CaptureWriteGuard's checked value, as the setting isn't
   validated with isolate_capture_writes off); 5 s in jobs, RED's capture job included, which the held fix gives 0.1 s.
   Use one deadline for the whole capture; the prototype gives each transaction its own.
 - Call sites: FindOrIncrementError, UpsertCascadePattern, the 3 in RetentionCleanupJob (BatchDeleteErrors uses them),
   BackfillResolvedAt, BackfillEnvironments, ErrorOccurrence.create, ErrorOccurrenceContext.create!, Application.create!.
   FlushStormCounts and single-statement deletes and updates begin with a write and still wait in C: move them too.
 - Keep counters such as `deleted +=` outside the block.
 - Docs: Rails 8 for SQLite with several processes; on 7.2 the pair in (e), never IMMEDIATE alone.
I would reverse this if: RED drops Rails 7.2 (delete it), or a 7.2 run shows any host write failing or a stall over 1 s that
 begins in write_transaction.

## Questions for the maintainer
1. Rails 8: should a sync capture's wait for SQLite's write lock be bounded by capture_connection_timeout too? Today it is the
   host's `timeout`. Bounding it means replacing the host's busy handler for the capture, and a custom one can't be put back.
2. May the setting's documented meaning widen from "waits for a connection" to "waits for the database"?
3. How long does RED keep supporting Rails 7.2?

## Sources
https://github.com/rails/rails/pull/50371 , https://github.com/rails/rails/pull/51958 ,
https://www.sqlite.org/lang_transaction.html , https://github.com/rails/solid_queue/issues/309 ,
https://github.com/fractaledmind/activerecord-enhancedsqlite3-adapter , https://github.com/oldmoe/litestack ,
https://rubyonrails.org/2025/10/29/new-rails-releases-and-end-of-support-announcement (from a search summary, page not opened)
