# Deletes: research report (items 1-5: T123, T124, T125, T129, mute reason length)
Base 5e1e4efa. PostgreSQL 19.0, MySQL 26.10 (Trilogy), Ruby 3.4.5, Rails 8.1. Not run on Rails 7.2, MariaDB or MySQL 8.x.
Probes in this folder: wait_spec, race_spec, limits_spec, cost_spec, trim_spec (support.rb holds the prototypes). Local machine, other suites running: spreads are given.

## 1. Deleting groups with many dependents (T123)
### Context
The unlocked first pass strips a group that then survives. Reproduced on PG and MySQL: an expired group, its dependents deleted, a capture before the lock. Resolved and wont_fix groups: the capture lands on the old group, deleted=0, and its earlier occurrence and comment are gone.
An expired UNRESOLVED group normally isn't affected: a capture only counts on one seen in the last 24 h, so it opens a new group (measured: old deleted, new made). Exception: same group_window, a fixture case.

Capture wait while one group is deleted, PG, 5 runs each (delete ms / longest capture ms, min-median-max):
| occurrences | all under lock | unlocked first pass (held commit) | claim first | ON DELETE CASCADE |
|---|---|---|---|---|
| 10,000 | 64-93-143 / 67-102-158 | 60-90-134 / 12-26-38 | 64-108-124 / 16-32-44 | 4-5-5 / 5-7-10 |
| 100,000 | 598-882-1040 / 601-886-1041 | 725-795-816 / 47-50-58 | 718-746-784 / 22-23-29 | 77-104-121 / 81-111-125 |
| 200,000 | 1288-1417-1750 / 1290-1430-1759 | 1198-1448-1757 / 77-91-97 | 1106-1531-1854 / 18-24-68 | 151-168-239 / 150-172-242 |
1,000 groups x 200 occurrences, 3 runs: under lock 2.7-3.3 s, capture waits all of it (2.7-3.2 s); first pass 5.9-13.8 s / 343-399 ms; claim 3.8-3.9 s / 59-73 ms.

### Alternatives
1. All under the lock (agreed design). Correct, but the wait grows with the group and with the batch.
2. Unlocked first pass (held). Short wait, strips survivors.
3. First pass limited to rows older than the cutoff, recheck under lock. No help: every row of an expired group is older than the cutoff.
4. CLAIM: in one short transaction lock up to 1,000 groups by id (the scope is re-evaluated under the lock) and set error_hash = 'deleting:<id>'. Commit. No capture or flush can find them, so a recurrence opens a new group. Then delete dependents with no group lock, then lock, delete stragglers, delete the groups.
5. A status or a deleting_at column instead of the hash. The row still holds its slot in the unique group-identity index, so the recurrence's INSERT is refused; every lookup, the flush and the index must learn it. A column also needs a migration.
6. ON DELETE CASCADE. PG runs one DELETE per parent row and child table, under the parent's lock. About 8x faster than batches here, but still linear in the wait, needs FKs replaced on existing big tables, gives RED no lock order on buckets and patterns, and MySQL cascades fire inside InnoDB. Could be added later on top of 4.
7. DEFERRABLE constraints. PG only; the dependents must still go before COMMIT, with the group locked.
8. Group row first, dependents after. The FKs point child to parent, so it means dropping them: orphans on any crash, and a sweeper.
9. Partitioning by group or time. PG-specific, table rebuild on the host, no fit for "delete these groups".
10. Small locked chunks with an expiry recheck. Short waits, but a group that recurs half way is still stripped.
What others do: Sentry sets PENDING_DELETION, then DELETION_IN_PROGRESS, deletes the GroupHash rows (what routes events to the group) before events, the group last, and has a daily task that picks up stuck deletions (src/sentry/deletions/defaults/group.py, tasks/delete_pending_groups.py, tasks/groups.py: "With no hashes left, nothing can route events to the group"). That is option 4. solid_queue and good_job delete finished jobs in batches of 500 and 1,000; nothing recurs on a finished job, so they don't have this problem.

### Case for 4
The decision to delete is made once, under the lock, and can't be undone by a recurrence, so nothing that survives is stripped. Shortest wait at 100k+. No migration, all adapters, no change in the capture or the flush: measured, a flush whose group was claimed after its read started over and put its 7 events on a new group, with no bucket on the old one. A capture that waited on the claim opened a new group. Same lock order (ids), so REQ-110 holds.
### Case against 4
error_hash carries a second meaning for the time of the delete. A crash after the claim leaves a visible, part-deleted group that never recurs again: retention finishes it when it expires (last_seen_at isn't touched), or the user deletes it again (measured: works). With retention_days nil only the user can. An error recurring during its delete becomes a new group, without its wont_fix or mute: the same as recurring a second later. One more UPDATE of up to 1,000 rows on a table with many indexes.
### Decision
Option 4. It replaces the held commit's first pass; its second pass under the lock and T122's retry stay (a claim also takes several groups by id). RetentionCleanupJob should also finish leftovers (error_hash LIKE 'deleting:%').
The held spec "lets a capture through while it deletes the occurrences" expects the capture on the OLD group (count 2): it changes to a new group.
I would reverse this if a capture waits over 100 ms on a claim of 1,000 groups on PG, or a claimed group is ever found by a capture or a flush.

## 2. Orphans (T124)
### Context
Reproduced on PG and MySQL. (a) delete_old_occurrences beside a delete: 1 bucket left for a deleted group, both when paused after its read and after its bucket write. (b) A delete between a capture's occurrence and its context: 1 context left.
NEW, same cause, worse: two occurrence-retention runs at once count events twice. 1 event, bucket sum 2, on PG and MySQL. The rows are read outside the transaction with no lock. Dashboard counts are then wrong for good.
### Alternatives for (a)
1. Lock the groups first (proposed). Works against a delete; a FOR KEY SHARE is enough on PG, but captures take FOR UPDATE, so each batch blocks captures of up to 1,000 live groups. Two runs are only serialised if the lock is exclusive.
2. Lock the OCCURRENCES: move the read into the transaction, `batch.reorder(:id).lock.pluck(...)`. A delete must delete those rows before its group and before its buckets, so it waits, then sees the new buckets. A second run finds the rows gone.
3. FK on event_counts. Migration on every host, orphans cleaned first. The bucket INSERT then takes KEY SHARE on the group after the occurrence locks, the reverse of the delete's order: a deadlock with 2.
4. Sweeper. Leaves the double count.
### Decision for (a)
Option 2, not the proposed one. Measured: 0 orphans at both pause points, bucket sum 1 for 1 event with two runs, PG and MySQL. No capture touches those rows, so none waits. Case against: the delete waits for one batch of at most 1,000 occurrences.
I would reverse this if the two deadlock in any test or report.
### Alternatives for (b)
1. Lock the group before the context: one more lock per capture. 2. Insert the occurrence and its context in ONE transaction (context in a savepoint so its failure never costs the occurrence). The occurrence's FK holds KEY SHARE on the group, so the delete's final lock waits, then deletes both. 3. FK on contexts: migration, and the capture logs a failure instead. 4. Sweeper: only where retention is scheduled.
### Decision for (b)
Option 2, trim after the commit so no extra row is locked. Measured on both: 0 orphans.
Cost, 4 threads x 100 captures of one error, 6 runs, median ms: PG 2,200 now, 2,318 (spread 1,781-3,020 now, 2,046-2,899 after: no difference I can show). MySQL 2,188 now, 2,637 (1,919-2,535 / 2,213-2,867: about 20% slower under that contention). One thread: PG 6.4 / 6.5 ms per capture, MySQL 7.8 / 7.4 (that run trimmed inside). No deadlocks.
I would reverse this if a capture on PG gets over 0.5 ms slower at the median, or a context failure loses an occurrence.

## 3. A delete over 1,000 ids that fails part way (T125)
### Context
Reproduced: 1,500 ids, second batch raises: success false, count 0, 1,000 gone, 500 left, no plugin event. The cache isn't cleared either (read, not run). The dashboard page sends far fewer ids; this is the Ruby API.
### Alternatives
1. One transaction for all: honest 0, but every group locked to the end. 2. Work out what's gone by re-reading the ids: also counts rows someone else deleted. 3. delete_with_dependents yields each committed batch's ids; the command collects them. 4. Carry on after a failed batch: a store outage then fails every batch in turn.
### Decision
Option 3, stop at the first failure. Return success: false, count: the real number, errors: [message]; in every outcome where count > 0, clear the cache and dispatch on_errors_batch_deleted once with those ids. The flash says how many went. It also replaces T122's `gone = ids.size - groups.count`, which has option 2's flaw. As the other batch commands already do on partial failure.
Case against: a plugin gets an event from a call that returned success: false. BatchMute and BatchResolve already do that.
I would reverse this if a plugin needs all-or-nothing deletes.

## 4. BatchMuteErrors (T129)
### Context
Reproduced on PG: a 10,001-character reason gives success false, count 0, muted=1, comments=0.
Same pattern elsewhere? BatchResolve and BatchUnmute write one row each, no comment: not affected. Snooze, UpdateStatus and Mute already use a transaction.
### Alternatives
1. requires_new per row (proposed). 2. One transaction for the batch with a savepoint per row: holds up to every group's lock to the end, in the caller's order, and captures of them wait. 3. update_all + insert_all: skips the live-update broadcasts and per-row failures. 4. Validate the comment first: doesn't cover a store failure.
### Decision
Option 1, the row first and then the comment, as in MuteError. 100 rows, 5 runs, ms: PG now 217-240, per row 195-222, one transaction 169-214. MySQL now 217-351, per row 219-301, one 187-205. The transaction costs nothing.
Take the ids in id order. Keep the count, broadcast and plugin event after the transaction.
I would reverse this if batches of thousands become normal.

## 5. Text over the column or comment limit
### Context (POST through the real routes, status by length 300 / 10,001 / 70,000)
| field | PG and SQLite | MySQL |
|---|---|---|
| mute reason | 302 / 500 / 500 | 500 / 500 / 500 |
| mute name | 500 / 500 / 500 | 500 / 500 / 500 |
| snooze reason, status comment | 302 / 500 / 500 | 302 / 500 / 500 |
| resolve name, reference | 302 / 302 / 302 | 500 / 500 / 500 |
| resolve comment | 302 / 302 / 302 | 302 / 302 / 500 |
| assign | 302 (cut to 255) | 302 (cut to 255) |
| link issue URL | 302 / 302 / 302 | 302 with a raw ValueTooLong alert |
| batch mute reason | ok / alert / alert | alert x3 |
| batch resolve name | ok | alert x3 |
So it isn't only MySQL: on PG a mute name over 255 (ErrorComment validates it) and any reason or comment over 10,000 is a 500 too.
### Alternatives
1. maxlength + a clear message (proposed). 2. Cut silently. 3. Widen muted_reason to text: table rebuild on MySQL, fixes one field of nine, and rc.3 adds no migration. 4. Model validations on ErrorLog: they would run in the capture, where a failure loses the error.
### Decision
The proposed fix, for every field and not only the mute reason, plus one refinement:
- maxlength: 255 on names, reference and issue URL; on reasons and comments, 10,000 less the longest prefix; 16,000 on the resolution comment (65,535 bytes at 4 bytes a character).
- One handler in the dashboard for ActiveRecord::RecordInvalid and ValueTooLong: back to the error with an alert naming the field and its limit, nothing stored. maxlength alone misses scripts, and CRLF counts two.
- muted_reason: store what the column holds (255 on MySQL, all of it on PG and SQLite). The comment always keeps the full reason, so nothing is lost and a 300-character reason works on MySQL. Names are cut at 255 as AssignError does; a reference or a URL is refused, never cut, because half a link is wrong.
Case against: on MySQL the sidebar shows a shortened reason. Needs one or two new strings in eleven locales.
I would reverse this if the next migration window opens: then muted_reason becomes text and the cut goes.

## Also seen
- FindOrIncrementError can lose a capture: its INSERT is refused by a group being deleted, claim_conflicting_row waits, finds it gone and raises. Seen once in the probe on PG, with everything under the lock and a group unseen for 60 days that still had today's group_window (made by hand). The claim design didn't lose it. A retry on RecordNotUnique like the Deadlocked one would close it. Not reproduced with natural data.
- The current code's two runs double count (item 2) needs no delete at all, only the job and the rake task, or two workers, at once.

## Open for the maintainer
1. Item 1 replaces the agreed design: yes to the claim? A recurrence during a delete becomes a new group.
2. Should retention finish leftovers when retention_days is nil (today the job does nothing then)?
3. Item 5: cut muted_reason on MySQL with the full text in the comment, or refuse over 255 there?
