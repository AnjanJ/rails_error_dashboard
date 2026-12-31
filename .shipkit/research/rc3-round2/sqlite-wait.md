# SQLite before Rails 8: how long a capture waits for the write lock (T158, REQ-165)
Base cc3c8eae, measured 2026-12-31. Rails 7.2.4 and 8.1.4.1, Ruby 3.4.5, macOS, 14 CPUs. Other agents were using the
machine (load 3 to 6). No product code changed. Follows `sqlite.md` (T126).

## Result
Leave `capture_connection_timeout` at 0.1 s, and make the guide say when that loses captures and what to do: the
immediate-mode recipe it already has, or `async_logging`. Both lost 0 of 3,200. No default tried did: the longest, 1 s,
lost 51 of 3,200, and makes a failing request wait 1 s whenever something keeps the lock.

## What ran
T126's load.rb, extended to keep every duration; 5 rounds each, the settings taking turns within a round. 320 captures a
round: 2 processes, 2 capturing threads each, no pause between captures, and a host writer that holds its transaction
open for 4 ms and pauses 20 ms between two.
- **Heavy**: T126's s4. Each process also has a thread that uses the CPU nearly all the time.
- **Lighter**: the same without that thread.
- **Held**: another process keeps the write lock for 3 s; one process makes 3 captures in a row.
"Recipe" is the guide's pair (`default_transaction_mode: immediate` and the busy handler, `timeout: 5000`), with the
setting at 0.1 s: RED leaves a host's busy handler alone, so the 0.1 s doesn't apply. A sync capture runs on the
request's thread, so its time is what the request waits. Times include captures that were lost.

## Measured, Rails 7.2.4 (times in ms)
| Load | Limit | Lost of 1,600 | Capture p50 | p99 | Longest | Host write p50 | p99 | Longest |
|---|---|---|---|---|---|---|---|---|
| Heavy, info log | 0.1 s | 117 (7.3%) | 60 | 445 | 1,575 | 20 | 60 | 74 |
| | 0.25 s | 21 (1.3%) | 60 | 489 | 1,562 | 20 | 58 | 74 |
| | 0.5 s | 4 (0.3%) | 60 | 517 | 1,546 | 20 | 61 | 81 |
| | 1 s | 3 (0.2%) | 60 | 534 | 1,523 | 20 | 60 | 117 |
| | recipe | 0 | 58 | 809 | 1,207 | 19 | 210 | 739 |
| Heavy, debug log | 0.1 s | 837 (52%) | 161 | 958 | 2,495 | 86 | 315 | 536 |
| | 0.25 s | 509 (32%) | 278 | 942 | 2,463 | 80 | 382 | 557 |
| | 0.5 s | 192 (12%) | 271 | 1,213 | 2,887 | 78 | 307 | 919 |
| | 1 s | 48 (3.0%) | 262 | 1,611 | 3,233 | 65 | 377 | 935 |
| | recipe | 0 | 39 | 2,049 | 3,110 | 149 | 1,370 | 1,796 |
| Lighter, info log | 0.1 s | 13 (0.8%) | 3 | 270 | 577 | 7 | 99 | 106 |
| | 0.25 s | 3 (0.2%) | 3 | 313 | 599 | 7 | 95 | 116 |
| | 0.5 s | 0 | 3 | 317 | 566 | 7 | 94 | 117 |
| | 1 s | 0 | 3 | 312 | 629 | 7 | 98 | 145 |
| | recipe | 0 | 5 | 304 | 452 | 9 | 89 | 339 |
| Lighter, debug log | 0.1 s | 8 (0.5%) | 4 | 379 | 663 | 9 | 130 | 135 |
| | 0.25 s | 6 (0.4%) | 4 | 409 | 710 | 10 | 140 | 213 |
| | 0.5 s | 1 (0.1%) | 4 | 418 | 616 | 10 | 120 | 177 |
| | 1 s | 0 | 5 | 449 | 723 | 9 | 118 | 148 |
| | recipe | 0 | 4 | 424 | 678 | 16 | 361 | 404 |

No host write failed in any run, and no process stood still for 1 s (longest gap 0.90 s: heavy, debug log, 1 s limit).
At 0.1 s, heavy load, 17 (info) and 175 (debug) more captures were counted without their occurrence row.

The lock held for 3 s, 15 captures a setting:
| Limit | Lost | Each capture waits (p50) | Longest |
|---|---|---|---|
| 0.1 s | 15 | 112 | 160 |
| 0.25 s | 15 | 259 | 307 |
| 0.5 s | 15 | 509 | 562 |
| 1 s | 10 | 1,010 | 1,063 |
| recipe | 0 | the first waits for the lock, the next two don't | 3,141 |

For comparison, 5 rounds each:
| What | Heavy, info: lost, p99, longest | Heavy, debug | Held: lost, longest |
|---|---|---|---|
| 7.2, RED's job's own 5 s limit (`worker: true`) | 0, 552, 1,536 | 0, 2,284, 3,583 | 0, 3,133 |
| 8.1, as shipped | 0, 828, 1,142 | 0, 1,935, 3,609 | 0, 3,133 |

## What it says
- The limit runs from the first refusal and bounds only the wait for the lock. Under the heavy load most of a slow
  capture is waiting for its turn to run, so the longest is about 1.5 s at every limit (info log).
- What the limit does decide is the wait when the lock is held for long: a backup, a long migration, a stuck job. There
  each failing request waits the whole limit and the capture is lost anyway.
- The recipe trades the loss for waiting: up to the host's `timeout` (5 s) in the request, and longer waits for the
  host's own writes (p99 210 ms against 60, heavy load, info log). That is what Rails 8 does.
- Loss depends on the machine's load: this run lost 117 at 0.1 s where T126 lost 152, and 837 against 828 at debug.

## Options
1. **Leave 0.1 s, extend the guide** (recommended). Cost to a host: none. The guide's "Several writers at once" gains the
   loss to expect (0.8% lighter, 7.3% heavy), says a debug log makes it far worse, and names `async_logging` beside the
   recipe. The recipe also settles the host's own refused writes, which no setting of RED's can.
2. **0.25 s by default, on SQLite before Rails 8 only.** Loses 82% fewer under the heavy load at info. Costs 150 ms more for
   each failing request while the lock is held. The setting also bounds the wait for a connection, so this needs a
   second value, or a default that knows whether the host set it, and a documented exception, for one Rails version.
3. **0.5 s or 1 s by default there.** Little left to lose at info, but 0.5 to 1 s of a request's time when the lock is held,
   against the rule that a capture never blocks a request.
4. **Change nothing, not even the guide.** A host then learns of the loss only from the log line.

## Decision record (proposed; the maintainer chooses)
Context: above. Rails 8 loses nothing here, and Rails 7.2 is past its security support (`sqlite.md`).
Decision: option 1.
Case for: the remedies lose nothing, and only a host can choose to wait longer in its own requests.
Case against: a host that never reads the guide keeps losing up to 7% under heavy load, and option 2 would save most of
that. If the maintainer prefers fewer losses to 150 ms, option 2 is the one to build.
I would reverse this, for option 2, if: the lighter load at info, run again as here (5 rounds, 0.1 s), loses more than
2% (32 of 1,600; now 13), or one Rails 7.2 host on SQLite reports more than 1% of a day's captures lost with "database
is locked" at info level.

## Not tested
- A real queue. The 5 s limit was measured by running the job's write path in the same processes. With a queue kept in
  SQLite, the enqueue is itself a write on the request's thread, which RED doesn't try again.
- Linux, a slower disk, journal modes other than WAL, more than two processes.

## To run it again
The harness is /tmp/t158/load.rb, run.sh and agg.py (raw results: main.jsonl, r81.jsonl, worker.jsonl), and will go with
/tmp. It is T126's load.rb with SOFT=1 GAP=0.02; CW sets the limit, IMM=1 HANDLER=1 the recipe.
