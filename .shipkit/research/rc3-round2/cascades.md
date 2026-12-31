# Cascades: probability, old rows, window end, reruns (T115 / REQ-124, T103(a) / REQ-114)

Code read at 5e1e4efa. Prototype: candidate.rb. Probes: semantics_spec, more_spec, cost_spec, noise_spec, other_spec
(logs beside them). PostgreSQL, MySQL (Trilogy) and SQLite gave the same semantics results; cost and noise were
measured on PostgreSQL only. No product code was changed. Timings ran while other suites ran.

## Recommendation: one design

Migration (columns only): `parent_occurrences` (bigint, default 0, not null) and `counted_until` (datetime, null)
on cascade_patterns.

1. F = parent occurrences the child followed, N = parent occurrences judged, p = F/N, all in one row write. One
   parent occurrence counts once; the delay is to the first child.
2. Each row says how far it is counted. A run judges parents in [E - lookback, E), E = now - 5 minutes. A known
   pattern counts only parents from its counted_until on; a new pair counts the whole lookback. A known pattern
   whose parent occurred alone gets N only. last_detected_at moves only when F grows (T103(a) relies on it).
3. Under the chunk's lock, a row whose counted_until is not the one the run read is skipped: another run has
   counted it, and the next run picks up the rest.
4. NULL counted_until = written by rc.2 (or by an rc.2 process during the deploy). The page hides it, detection
   starts it again, T103(a)'s delete removes it after 30 days. No data is deleted by the migration.
5. A new pair is stored only when seen 3 times AND clearly more often than chance:
   F > e + 5*sqrt(e*(1-q)), q = 1 - exp(-(B's occurrences in the lookback) * 60 / lookback seconds), e = N*q.
6. The documented schedule becomes hourly with lookback_hours: 24. Overlap no longer double-counts.
7. Tally on integer microseconds; write a chunk with upsert_all.
8. Missing columns (gem updated, not migrated): detection is skipped with one log line, the card stays hidden.

## A. Semantics measured (hourly runs)
| Case | truth | today | approved (N = F/p) | recommended |
|---|---|---|---|---|
| every parent followed at 59 s, 60/h, 24 runs | 1440/1440 | F83 .058 | F1416 .984 | 1440/1440 |
| 12 of 20 split over two runs | .6 | .4 | .6 | 12/20 |
| 1 of 10 parents, 20 children | .1 | 2.0 | not stored | not stored |
| 3 of 10, 24 h lookback, 8 runs | 3/10 | F10 1.0 | F24 .3 | 3/10 |
| 2 an hour, always followed, lookback 1 | 48/48 | not stored | not stored | not stored |
| same, lookback 24 | 48/48 | F26 .542 | F598 1.0 | 48/48 |
| 9 h alone, then 20 of 20, lookback 1 | 20/200 | .1 | 1.0 | 1.0 |
| same, lookback 24 | 20/200 | - | - | 20/200 |
| killed after a chunk, rerun | 3/3 | - | F6 | 3/3 |
| run finishing inside another | 120/120 | - | - | 89/89, then 120/120 |
| occurrences deleted between runs | 60/120 | - | - | 60/120 |
| rc.2 row F34 p2.0, then 3 of 3 | 3/3 | - | - | 3/3 |

The approved design breaks REQ-124's "same in one run or split" in the two lookback-1 rows. A longer lookback fixes
that, but inflates F under the approved design. counted_until is what makes a longer lookback safe.

MySQL FLOAT, worst |F/p - N|: 0 up to N = 1,000,000; 27 at 10,000,000; 164 at 50,000,000. PostgreSQL, SQLite: 0.
So FLOAT alone does not rule out the approved design.

### Chance (new finding)
Independent random errors, one planted cascade, the correct share, hourly runs:
| Errors | admission | stored | shown >= 50% |
|---|---|---|---|
| 20 groups, 1,000/h, 24 runs | none / 3 sigma / 5 sigma | 461 / 13 / 1 | 421 / 11 / 1 |
| 50 groups, 1,000/h, 24 runs | none / 3 / 5 | 2,651 / 214 / 1 | 1 / 8 / 1 |
| 255 groups, 20,000/h, 8 runs | 3 / 5 | 1,751 / 1 | 1,716 / 1 |
| 255 groups, 20,000/h, 1 run | none | 65,791 | 65,182 (42,986 red) |
A frequent B follows everything. T103(a) deletes below 0.5, so it would keep 65,182 of the 65,791. This is the
known weakness of rule confidence; lift compares with chance.
Cost of the rule: a real cascade onto a frequent B needs more sightings: about 33 if B occurs 50/h, 5 at 10/h, 3 at
5/h. Synthetic, uniform data; errors that burst together would still be admitted.

### Cost, 20,000/h, 255 groups, PostgreSQL (two repetitions)
| | first hour | second hour |
|---|---|---|
| today | 78, 75 s | 64, 73 s |
| new columns, row by row | 101, 98 s | 47, 49 s |
| new columns, bulk write | 16, 19 s | 14, 26 s |
| bulk + chance rule (3 sigma) | 1.6, 2.0 s | 1.7, 2.4 s |
24 h lookback: 34 s (3 sigma), against 382 s for today's tally alone.

### Alternatives
1. N = F/p: right share, no migration; cannot tell rc.2 rows, reruns or overlap apart.
2. N column: recommended, with counted_until.
3. Latest run only: idempotent, but jumpy, and T103(a) could then delete a good pattern.
4. Recount a fixed window each run: simplest and idempotent; 34 s an hour at 20,000/h for 24 h even with the fast
   tally, 30 days is about 30 times that; occurrence retention shortens it.
5. Decaying share: needs N anyway; add later if wanted. An open group with 24 h of quiet gets a new group, which
   already limits stale history (not for won't-fix or continuous groups).
6. Tally per hour or day: exact and fading, but pairs x buckets (65,791 pairs in one heavy hour).
7. Compute when the page opens, no table or job: PostgreSQL 79-121 ms + 141-152 ms; SQLite 49 ms + 1.4 s; MySQL 8.1-8.9 s + 16-17 s with
   the same SQL. Rejected for that and for the size of the change before 1.0.
8. Lift/chance: adopted as the admission rule, not as the number shown.

## B. rc.2's rows
Alternatives: data-only migration (proposed), rake task, columns + delete, self-healing on NULL (recommended), leave.
- Proposed delete works: 67,340 rows in 0.10-0.16 s (PostgreSQL), 0.4-0.5 s (MySQL), 0.08 s (SQLite). But an rc.2
  worker still running during the deploy writes old-style rows after it, and nothing marks them.
- Rake task: the host must know to run it. Leave: wrong numbers for days, over 100% possible.
- "rc.3 adds no migration": stated in spec.md, tasks.md and handoff-rc3-3.md. The only reasons I found recorded
  are for the rejected tsvector column (largest table, PostgreSQL only, a week before 1.0). I found none that
  covers a small table. rc.2 itself added three.
- Upgrade path: same steps as rc.2 (installer, db:migrate; separate database handled by the installer). To touch:
  round_trip_spec registry, schema.rb (bin/check-schema-parity), CHANGELOG, UPGRADING.md. No index.

## C. Window end
Alternatives: 60 s cut (proposed), 60 s + settle time (recommended: 5 min), global watermark (needs a row or table and
cannot say which chunks were stored), overlap + per-row counted_until (recommended).
- Children stored 2 minutes late: judged at 60 s .9833, at 5 min 1.0. Prometheus has rule offsets for this reason.
- Late run with lookback = interval: the gap is never judged; it loses data but does not bias p. Lookback 24 closes it.
- Early or overlapping runs: today counts twice; counted_until does not.

## D. Reruns
RED jobs retry 3 times on StandardError, so any passing failure mid-run triggers this.
Alternatives: run ledger like StormFlushBatch (needs identical chunks on rerun; the window and rows move), one
transaction for the run (holds every group's lock for seconds), per-row counted_until (recommended: same UPDATE as
the counts, no extra table).

## Decision record
Context: above. Case for: every measured case is exact, one mechanism covers B, C and D, and a run is faster.
Case against: a migration in rc.3; two columns and a NULL rule to keep; the chance rule is a new idea to explain and
delays real cascades onto frequent errors; history never fades; a lookback of 24 costs 34 s an hour at 20,000/h.
Reverse if: a stored share differs from a direct count over the same windows by more than 0.01; detection at
20,000/h with lookback 1 is slower than today; or a host reports a real cascade the chance rule kept out.

## T103(a) (f5968e99)
Land after this. Its delete also takes `counted_until IS NULL`. Without the chance rule it will not bound the table.

## Not tested
MariaDB, mysql2, Rails 7.2/8.0; the product code itself; real error data; the 5-sigma cost at 20,000/h (3-sigma was
timed); the 24 h lookback on MySQL and SQLite; REQ-130.
