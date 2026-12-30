# frozen_string_literal: true

module RailsErrorDashboard
  module Commands
    # Command: Reconcile counted-not-stored storm events onto ErrorLog rows
    # and maintain the storm_events episode record.
    #
    # Runs in a background job (DB allowed). For each counted fingerprint:
    #   1. Recompute the canonical error_hash from the stored identity parts
    #      (the gate's key deliberately omits application_id — resolved here)
    #   2. Unresolved match  → the ONE row FindOrIncrementError would pick
    #      (last seen within 24 h, exact environment first): occurrence_count += N,
    #      or on the open group that already holds the identity it would take
    #      with the entry's environment
    #   3. Resolved match    → reopen (mirrors FindOrIncrementError semantics),
    #      or count on the open group that already holds its identity
    #   4. No match          → create a minimal ErrorLog from the exemplar
    #
    # A chunk locks the groups it knows before it writes any, by id, and only
    # then opens or renames groups, in one order (#hold_groups,
    # #in_lock_order), so two flushes that share groups wait in turn instead of
    # deadlocking.
    #
    # Counts are exact. Notifications are NOT dispatched from here — during a
    # storm they're suppressed by design; the storm notification covers it.
    class FlushStormCounts
      # A bucket write failed in a way that may succeed on retry. Raised so the
      # per-entry rescue in #call classifies it exactly as it classifies a
      # transient COUNT failure: roll the batch back, leave the ledger
      # unclaimed, let the job retry the whole batch intact.
      class EventCountWriteFailed < StandardError; end

      # A group is not as the chunk's read saw it, or is one the chunk does not
      # hold. Waiting for it now, with others held, is how two flushes
      # deadlock, so the chunk rolls back, reads its groups again and starts
      # over (hardening-1-0-rc2/REQ-110). Never leaves #apply_chunk.
      class GroupsChanged < StandardError; end

      def self.call(entries:, overflow: 0, episode: nil, batch_id: nil)
        new(entries: entries, overflow: overflow, episode: episode, batch_id: batch_id).call
      end

      def initialize(entries:, overflow: 0, episode: nil, batch_id: nil)
        # The gate scrubs what it buffers, so this is normally a no-op scan. It
        # covers entries buffered by an older release and direct callers: the
        # exemplar becomes an ErrorLog row, and its message is matched by regex.
        @entries = Array(Services::EncodingSanitizer.scrub_deep(entries))
        @overflow = overflow.to_i
        # Set when a bucket write was permanently unavailable. The counts are
        # still correct; only their placement in TIME is missing, and a caller
        # reading a time window deserves to know that.
        @buckets_incomplete = false
        @episode = episode
        @batch_id = batch_id
      end

      # The groups a flush holds locked at once: one transaction for each chunk
      # of this many, so a capture of a group in the flush waits for one chunk,
      # not for the whole flush (hardening-1-0-rc2/REQ-116).
      CHUNK_SIZE = 100

      # How often a chunk is applied from the start when its groups change
      # under it, or the database ends it as deadlocked. The last attempt takes
      # what it finds, waiting where it must: a deadlock is then possible, a
      # chunk that never ends is not.
      CHUNK_ATTEMPTS = 5

      # What the chunk's read takes of a group, and what must still be so once
      # the group is locked.
      GROUP_STATE = %i[id environment error_hash status resolved].freeze

      def call
        application = FindOrCreateApplication.call
        @batch_entries = @entries
        chunks = in_chunks(application)
        committed = 0
        skipped = 0
        failed = 0
        aborted = false

        # A flush of more than one chunk claims each in the ledger on its own,
        # so the batch's own digest is never written for it. One that is
        # already there was applied whole, by this release for a batch of one
        # chunk or by rc.2 for any: a queue that redelivers it after an
        # upgrade must not count it again.
        return already_applied_result if chunks.size > 1 && recorded?(batch_digest)

        chunks.each do |chunk|
          outcome = apply_chunk(chunk, application, single: chunks.size == 1)
          committed += outcome[:counted]
          skipped += outcome[:skipped]
          failed += outcome[:failed]
        rescue StandardError
          failed += @chunk_failed.to_i
          aborted = true
          raise
        end

        return already_applied_result if committed.zero? && skipped.positive? && failed.zero?

        # Every entry failed and none was written. Reporting success with
        # reconciled: 0 made a total loss indistinguishable from an empty
        # batch, so the job acknowledged counts that never reached the
        # database.
        #
        # Reaching here means every failure was PERMANENT -- a transient store
        # failure re-raises and rolls its chunk back. Partial success over
        # permanent failures stays successful: the entries that were written
        # are written, replaying would double them, and retrying a corrupt
        # payload only loops forever.
        if failed.positive? && committed.zero? && skipped.zero?
          return { success: false, retryable: false, reconciled: 0, failed: failed, overflow: @overflow,
                   buckets_incomplete: @buckets_incomplete,
                   error: "all #{failed} entries failed to reconcile" }
        end

        # A chunk skipped here was committed by an earlier attempt of this
        # batch that failed later on, before it reached the episode: its
        # counts belong to the episode as much as this attempt's do.
        upsert_storm_event(committed + skipped)
        result = { success: true, reconciled: committed, failed: failed, overflow: @overflow }
        result[:buckets_incomplete] = true if @buckets_incomplete
        result
      rescue => e
        RailsErrorDashboard::Services::CaptureFailureLog.report("Commands::FlushStormCounts#call", e) do
          "FlushStormCounts failed: #{e.class} - #{e.message}"
        end
        # retryable: true says "the rest of the batch is intact, replay it" --
        # the failed chunk was rolled back and the committed ones are in the
        # ledger, so the job can retry without doubling. A permanent failure
        # carries no such promise.
        retryable = Commands::LogError::RETRYABLE_STORE_ERRORS.any? { |klass| e.is_a?(klass) }
        result = { success: false, retryable: retryable, error: "#{e.class}: #{e.message}" }
        # reconciled: what the chunks before the failure committed. The failed
        # chunk rolled back, so whatever it counted in memory never reached the
        # database.
        result.merge!(reconciled: committed.to_i, failed: failed, overflow: @overflow) if aborted
        result
      end

      private

      # One chunk in one transaction, claimed in the ledger with its counts.
      #
      # Counts are applied additively (occurrence_count + N), which is not
      # idempotent: delivering the same snapshot twice counted it twice. The
      # realistic replay is this job's own retry -- StormFlushJob raises when
      # a batch reconciles nothing, and ApplicationJob retries it three times
      # with the identical payload -- and a queue that redelivers does the
      # same.
      #
      # The chunk's digest is inserted in the SAME transaction as its
      # increments, so either both land or neither does. A replay violates the
      # unique index and is reported as already applied rather than counted
      # again. A retry after a later chunk failed skips the chunks committed
      # before it, and applies the rest.
      def apply_chunk(chunk, application, single:)
        @entries = chunk
        @chunk_failed = 0
        @refused = Set.new

        ledger = batch_ledger_entry(single: single)
        if ledger == :already_applied
          return { counted: 0, skipped: StormFlushBatch.where(digest: @chunk_digest).pick(:occurrences_applied).to_i,
                   failed: 0 }
        end

        attempt = 0
        begin
          attempt += 1
          @may_start_over = attempt < CHUNK_ATTEMPTS
          @transient = nil
          apply_entries(ledger, application, again: attempt > 1)
        rescue GroupsChanged
          retry
        rescue StandardError => e
          # The database ended the whole chunk, so nothing of it is stored and it
          # can be applied again: a drain at exit has no job that would, and the
          # job gives up after three (hardening-1-0-rc2/REQ-153). Not inside a
          # caller's transaction, which a deadlock on MySQL ended too.
          retry if e.is_a?(ActiveRecord::Deadlocked) && @may_start_over && !ErrorLog.current_transaction.open?

          # Reported once the chunk is given up, not for each time it was tried
          # again, here or in write_transaction (hardening-1-0-rc2/REQ-130).
          report_transient_failure(e) if e.equal?(@transient)
          raise
        end
      end

      # One attempt at a chunk: nothing of it is left when GroupsChanged leaves
      # here. requires_new, because inside a caller's transaction a plain one
      # only joins it, and neither the locks nor the writes would be undone.
      def apply_entries(ledger, application, again:)
        @known_groups = nil
        counted = 0
        failed = 0
        # What the chunk could not store if its groups can't be read or locked.
        @chunk_failed = @entries.size
        known, refusing = groups_to_hold(application, again: again)
        ordered = in_lock_order(application)

        ErrorLog.write_transaction(requires_new: true) do
          # SQLite before Rails 8 can have this run again from here.
          @written_hashes = nil
          @bucket_counts = Hash.new(0)
          counted = 0
          failed = 0
          claim_batch!(ledger)
          hold_groups(known, refusing)
          @chunk_failed = 0

          ordered.each do |entry|
            entry = entry.with_indifferent_access if entry.respond_to?(:with_indifferent_access)
            counted += reconcile_entry(entry, application)
          rescue GroupsChanged
            raise
          rescue EventCountWriteFailed, *Commands::LogError::RETRYABLE_STORE_ERRORS => e
            # A transient store failure is NOT a bad entry. Claiming the chunk
            # here would commit the ledger row and strand every entry not yet
            # applied: the retry is then suppressed as a replay and those events
            # are lost for good. Re-raise so the chunk's transaction rolls back
            # -- nothing of it was committed, so nothing can double -- and let
            # the job retry the batch. The generic rescue below still keeps a
            # permanently malformed entry from poisoning its chunk.
            @chunk_failed = failed + 1
            @transient = e
            raise
          rescue => e
            # A corrupt (non-Hash) entry must not abort the whole batch — and the
            # log line itself must not assume `entry` is subscriptable (an Integer
            # from a broken serializer would raise again here, escaping this rescue).
            failed += 1
            error_class = entry.is_a?(Hash) ? entry["error_class"] : entry.class
            RailsErrorDashboard::Services::CaptureFailureLog.report("Commands::FlushStormCounts#call (entry)", e, error_class) do
              "Storm count reconcile failed for #{error_class}: #{e.class} - #{e.message}"
            end
          end

          # Nothing was written, so there is nothing to protect from a replay:
          # roll the claim back and let the job retry the whole chunk.
          raise ActiveRecord::Rollback if failed.positive? && counted.zero?

          begin
            write_event_buckets
          rescue EventCountWriteFailed, *Commands::LogError::RETRYABLE_STORE_ERRORS => e
            # As for a count: roll the chunk back and let the job retry it.
            @chunk_failed = failed + 1
            @transient = e
            raise
          end

          # INSIDE the transaction, deliberately.
          #
          # The counts and the record that their timing is unreliable have to
          # land together or not at all. Writing this after the commit (as the
          # storm-episode marker did) meant a transient failure lost the
          # marker while the ledger had already recorded the batch as applied
          # -- the replay was then suppressed and the gap was never recorded,
          # so the dashboard reported completeness it could not vouch for.
          #
          # If this write fails, the chunk rolls back and stays replayable.
          # Counts whose unreliability we cannot record are worth retrying, not
          # committing silently.
          record_timing_gap!(counted, application) if @buckets_incomplete && counted.positive?

          finalize_batch!(ledger, counted)
        end

        { counted: counted, skipped: 0, failed: failed }
      end

      def report_transient_failure(error)
        RailsErrorDashboard::Services::CaptureFailureLog.report("Commands::FlushStormCounts#call (transient store failure)", error) do
          "Storm batch aborted by a transient store failure: #{error.class} - #{error.message}"
        end
      end

      # The batch's entries in chunks of CHUNK_SIZE groups, cut from the payload
      # alone: sorted by the entry's own hash and environment, never by what
      # the database holds, so every attempt of a batch cuts the same chunks and
      # finds the ones an earlier attempt committed. Entries with one hash and
      # environment are one group, and stay in one chunk. An entry that can't
      # be read goes in the first, where reconciling it reports it.
      def in_chunks(application)
        return [ @entries ] if @entries.size <= CHUNK_SIZE

        keyed = @entries.each_with_index.map do |entry, index|
          hashes, env = hashes_and_environment(entry, application)
          [ entry, [ hashes.first.to_s, env.to_s ], index ]
        end
        keyed.sort_by { |_entry, key, index| [ key, index ] }
             .chunk_while { |(_, key_a, _), (_, key_b, _)| key_a == key_b }
             .each_slice(CHUNK_SIZE)
             .map { |groups| groups.flatten(1).map(&:first) }
      end


      # nil when the ledger is unavailable (table not migrated yet -- the
      # command then behaves exactly as it did before), :already_applied when
      # this exact batch is already recorded, otherwise the digest to claim.
      #
      # A batch of one chunk is claimed under the batch's own digest, as it
      # always was; each chunk of a larger one under a digest of its own.
      def batch_ledger_entry(single:)
        @chunk_digest = nil
        return nil unless ledger_available?

        digest = single ? batch_digest : StormFlushBatch.digest_for(
          entries: @entries, overflow: @overflow, episode: @episode, batch_id: @batch_id, chunk: true
        )
        @chunk_digest = digest
        return :already_applied if StormFlushBatch.exists?(digest: digest)

        digest
      rescue => e
        # The ledger is a safety net, not a gate: if it cannot be consulted,
        # reconcile anyway rather than dropping counts that exist nowhere else.
        RailsErrorDashboard::Logger.debug(
          "Storm batch ledger unavailable: #{e.class} - #{e.message}"
        )
        nil
      end

      # The digest the whole batch is claimed under when it is one chunk.
      def batch_digest
        StormFlushBatch.digest_for(
          entries: @batch_entries, overflow: @overflow, episode: @episode, batch_id: @batch_id
        )
      end

      # Whether the ledger holds this digest. A ledger that can't be asked
      # holds nothing, as in #batch_ledger_entry.
      def recorded?(digest)
        ledger_available? && StormFlushBatch.exists?(digest: digest)
      rescue StandardError
        false
      end

      def claim_batch!(digest)
        return unless digest.is_a?(String)

        StormFlushBatch.create!(
          digest: digest,
          entry_count: @entries.size,
          occurrences_applied: 0,
          applied_at: Time.current
        )
      end

      # Record what the batch actually applied, for an operator reading the
      # ledger. The row already exists; this only fills in the total.
      def finalize_batch!(digest, counted)
        return unless digest.is_a?(String)

        StormFlushBatch.where(digest: digest).update_all(occurrences_applied: counted)
      end

      def already_applied_result
        RailsErrorDashboard::Logger.info(
          "Storm flush batch already applied — skipping replay"
        )
        { success: true, reconciled: 0, failed: 0, overflow: @overflow, already_applied: true }
      end

      def ledger_available?
        defined?(StormFlushBatch) && StormFlushBatch.table_exists?
      rescue StandardError
        false
      end


      # The groups the chunk will write to, read before its transaction opens:
      # the ones its entries' counts go to and, for a chunk that starts over,
      # the ones its INSERTs, its reopenings and the environments it gives would
      # be refused for, which the lookups can't see (another flush's, or an open
      # group past the group window that still has the identity).
      def groups_to_hold(application, again:)
        known = []
        refusing = []
        @entries.each do |entry|
          hashes, env = hashes_and_environment(entry, application)
          next if hashes.empty?

          if (group = known_group(hashes, application, env))
            known << group
            changes_identity = group.status == "resolved" || (env && group.environment.blank?)
            twin = open_twin(group.id, env) if again && changes_identity
            refusing << twin if twin
          elsif again && (group = existing_target(hashes, application, env))
            refusing << group
          end
        end
        [ known, refusing ]
      end

      # Locks them, in one statement and by id, before the chunk writes to any
      # (hardening-1-0-rc2/REQ-110).
      #
      # Every process flushes its own buffer, so two flushes that took the same
      # groups in different orders deadlocked. The id is the one thing about a
      # group that never changes: the hash it is stored under does, once, when
      # it moves from v1 to v2, so flushes that read it before and after the
      # move sorted it differently.
      #
      # What is left to wait for once the rows are held is a group identity
      # another transaction is about to commit: by an INSERT, or by a move to
      # the v2 hash. Those are taken in #in_lock_order, and nothing waits for a
      # row while holding one, so no cycle can form.
      def hold_groups(known, refusing)
        ids = (known + refusing).map(&:id).uniq
        held = ids.empty? ? {} : ErrorLog.where(id: ids).lock_by_id.select(*GROUP_STATE).index_by(&:id)
        @held = held.keys.to_set
        return unless @may_start_over

        raise GroupsChanged unless known.all? { |group| held[group.id]&.attributes == group.attributes }
      end

      # A group the chunk is about to write to. One it does not hold was found
      # after the locks were taken.
      def hold!(id)
        return if @held.include?(id)
        raise GroupsChanged if @may_start_over

        @held << id
      end

      # The chunk's entries in the order every flush takes the identities it
      # writes: the hash an entry's group ends up under, then the environment.
      # An INSERT, and a group's move to its v2 hash, wait for another
      # transaction that has written the same identity.
      #
      # An entry that can't be read goes first, and reconciling it reports it.
      def in_lock_order(application)
        @entries.each_with_index.sort_by do |entry, index|
          hashes, env = hashes_and_environment(entry, application)
          [ hashes.first.to_s, env.to_s, index ]
        end.map(&:first)
      end

      # The hashes an entry is counted under and its environment; none for an
      # entry that can't be read.
      def hashes_and_environment(entry, application)
        entry = entry.with_indifferent_access if entry.respond_to?(:with_indifferent_access)
        [ canonical_hashes(entry, application).compact.uniq, entry_environment(entry) ]
      rescue StandardError
        [ [], nil ]
      end

      # Reconcile one buffered entry and, on every path that adds counts, give
      # those shed events a TIME BUCKET as well as a total.
      #
      # occurrence_count alone is a lifetime counter: it says how many events
      # there were but not when, so no window query can place them. Ordinary
      # captures carry their own ErrorOccurrence row; shed events write none by
      # design, which is what made them invisible to "errors today". The bucket
      # written here is what Queries::EventVolume adds to the occurrence rows.
      def reconcile_entry(entry, application)
        error_log_id = nil
        count = reconcile_entry_count(entry, application) { |id| error_log_id = id }
        add_to_event_buckets(entry, error_log_id, count) if count.positive? && error_log_id
        count
      end

      # One row per BUCKET the producer recorded, not one row for the whole
      # entry. Written once every entry is counted (#write_event_buckets).
      #
      # The buffer tallies events per 15-minute bucket precisely so this does
      # not have to guess: assigning the entry's whole total to last_seen_at's
      # bucket put an event from 23:59:59 and one from 00:00:01 on the same
      # day. A payload from an older release carries no buckets, so it falls
      # back to the old behaviour rather than losing the count.
      def add_to_event_buckets(entry, error_log_id, count)
        buckets = entry["buckets"]
        buckets = nil unless buckets.is_a?(Hash) && buckets.any?

        pairs =
          if buckets
            buckets.map { |at, n| [ Time.zone.at(at.to_i), n.to_i ] }
          else
            [ [ parse_time(entry["last_seen_at"]) || Time.current, count ] ]
          end

        pairs.each do |at, n|
          @bucket_counts[[ error_log_id, EventCount.bucket_for(at) ]] += n if n.positive?
        end
      end

      # The chunk's buckets, by group and time: the order every writer of
      # several buckets takes them in (hardening-1-0-rc2/REQ-110). Occurrence
      # retention adds to buckets, and deleting a group deletes them, without
      # holding the group, so the group's lock doesn't keep them apart.
      def write_event_buckets
        return if @bucket_counts.empty?

        stored = EventCount.stored_among(@bucket_counts.keys) if bucket_table_usable?
        @bucket_counts.sort.each do |(error_log_id, bucket_at), n|
          # Three outcomes, three responses.
          #
          # :written     -- done.
          # raises       -- TRANSIENT. Handled by the caller's rescue, which
          #                 aborts and replays the batch intact. Swallowing it
          #                 finalized the ledger with the bucket missing, so
          #                 the replay was suppressed as already-applied and
          #                 the time window lost those events permanently
          #                 while the lifetime count stayed correct.
          # :unavailable -- PERMANENT. Degrade: the rollup is simply not
          #                 usable on this host (never migrated, adapter
          #                 refuses the statement). Raising here rolled back
          #                 the surrounding transaction and destroyed the
          #                 authoritative lifetime count along with it --
          #                 turning a missing time bucket into a lost count,
          #                 which is strictly worse. Record it instead, so the
          #                 result can say the timing evidence is incomplete.
          case accumulate_bucket(error_log_id, bucket_at, n, stored&.include?([ error_log_id, bucket_at ]))
          when :written then next
          else @buckets_incomplete = true
          end
        end
      end

      # One bucket write. `stored` is EventCount.accumulate's.
      def accumulate_bucket(error_log_id, bucket_at, count, stored)
        return :unavailable unless bucket_table_usable?

        EventCount.accumulate(error_log_id: error_log_id, bucket_at: bucket_at, count: count, table_checked: true, stored: stored)
      end

      # Whether the rollup table is there is asked once for the flush, at its
      # first bucket, not once a bucket: EventCount answers that from the
      # database every time, so a flush of a thousand fingerprints asked more
      # than a thousand times
      # (hardening-1-0-rc2/REQ-98). A transient failure of that question
      # raises, and the caller aborts and replays the batch, as for a write.
      def bucket_table_usable?
        @bucket_table_usable = EventCount.table_exists? unless defined?(@bucket_table_usable)
        @bucket_table_usable
      end

      def reconcile_entry_count(entry, application)
        count = entry["count"].to_i
        return 0 if count <= 0

        error_hash, error_hash_v1 = canonical_hashes(entry, application)
        hashes = [ error_hash, error_hash_v1 ].compact.uniq
        last_seen = parse_time(entry["last_seen_at"]) || Time.current
        env = entry_environment(entry)

        # Priority 1: unresolved match — ONE row, chosen exactly as
        # FindOrIncrementError chooses it (same hash + application, last seen
        # within 24 h by FindOrIncrementError.within_group_window, exact
        # environment before a legacy NULL row, most recently seen first),
        # then a single atomic UPDATE on that id.
        #
        # It must be one row: the normal path opens a fresh group once the
        # previous one has gone 24 h without an occurrence, so an error that
        # keeps coming back legitimately owns several unresolved rows. An update_all across the whole hash would add N to every one
        # of them — seven real events becoming twelve counted occurrences.
        #
        # Priority 0, tried first: a wont_fix row absorbs its recurrences at any
        # age and keeps its status (FindOrIncrementError#find_wont_fix). Same
        # atomic increment, so it shares the branch below.
        #
        # Which groups hold the batch's hashes is read once for the whole
        # batch, not three times for every entry (hardening-1-0-rc2/REQ-98;
        # see #known_groups). `alone` is an entry that can't use that read.
        alone = looked_up_alone?(hashes)
        target, still = alone ? open_target_now(hashes, application, env) : known_open_target(hashes, application, env)
        hold!(target.id) if target
        counted_on = add_to_open_group(target, count, last_seen, env, hashes, still) if target
        if target && !counted_on
          # No row took the count: the group was resolved, reopened or deleted
          # after it was read. Look this entry up on its own, now, and carry on
          # from what the database holds.
          alone = true
          target, = open_target_now(hashes, application, env)
          hold!(target.id) if target
          counted_on = add_to_open_group(target, count, last_seen, env, hashes) if target
        end
        if counted_on
          yield counted_on.id if block_given?
          return count
        end

        # Priority 2: resolved match — reopen, mirroring
        # FindOrIncrementError so storm recurrences don't stay buried
        resolved_scope = with_hashes(ErrorLog, hashes)
          .where(application_id: application.id)
          .where(status: "resolved")
        if env
          resolved_scope = resolved_scope.where(environment: [ env, nil ])
            .order(Arel.sql("CASE WHEN environment IS NULL THEN 1 ELSE 0 END"))
        end
        # Locked, and held to commit by the chunk's transaction, as
        # FindOrIncrementError does for the same reopen.
        # Without it this branch read occurrence_count into Ruby and wrote an
        # ABSOLUTE value back, so two concurrent batches both read N and both
        # wrote N+count -- one batch's events vanished while both reported
        # success. The unresolved branch above is safe because it increments in
        # SQL; this branch cannot use update_all because reopening is a state
        # transition the dashboard must see, and update_all skips the
        # after_update_commit broadcast.
        #
        # This read is the one lookup still made for an entry on its own, and
        # only for an entry the chunk's read found a resolved group for (or one
        # that is looked up alone). It takes the row by its id, one the chunk
        # already holds. A new fingerprint has no resolved group and skips it.
        resolved_id = alone ? resolved_scope.order(last_seen_at: :desc).pick(:id) : known_resolved(hashes, application, env)&.id
        if resolved_id
          hold!(resolved_id)
          resolved = resolved_scope.lock(ErrorLog.row_lock).find_by(id: resolved_id)
        end
        if resolved
          target = reopen(resolved, count, last_seen, env, hashes)
          yield target.id if block_given?
          return count
        end

        # An INSERT of this entry was refused in an earlier attempt, and the
        # group that refused it is held now.
        if @refused.include?([ hashes, env ]) && (target = existing_target(hashes, application, env))
          add_to_refusing_group(target, count, last_seen, hashes)
          yield target.id if block_given?
          return count
        end

        # Priority 3: first seen during count-only mode — minimal ErrorLog
        # from the exemplar (no backtrace/context was captured; the next
        # occurrence after the storm fills in detail via the normal path).
        #
        # The exemplar message arrives ALREADY REDACTED: the gate filters it
        # before buffering, because the buffer is shipped to StormFlushJob over
        # a durable queue. Grouping does not depend on the raw text -- the gate
        # hashed the identity from it and sent the digest along
        # (opaque_identity) -- so this row still lands where the full capture
        # path would put it. The filter below stays as a second line of
        # defence for entries from an older release still in flight.
        create_attrs = {
          environment: env,
          application_id: application.id,
          error_type: entry["error_class"],
          message: entry["message"],
          backtrace: entry["first_app_frame"],
          controller_name: entry["controller_name"],
          action_name: entry["action_name"],
          occurred_at: parse_time(entry["first_seen_at"]) || Time.current,
          last_seen_at: last_seen,
          occurrence_count: count,
          error_hash: error_hash,
          resolved: false
        }.compact

        # This row is reconstructed from a counted-only exemplar: there is no
        # backtrace beyond the first app frame and no context at all. Saying so
        # is what lets the dashboard distinguish "nothing was captured" from
        # "nothing happened", and what lets the next full capture upgrade the
        # backtrace instead of leaving a bare path forever.
        if ErrorLog.column_names.include?("context_fidelity")
          create_attrs[:context_fidelity] = "minimal"
        end
        if ErrorLog.column_names.include?("context_captured_at")
          create_attrs[:context_captured_at] = create_attrs[:occurred_at]
        end
        # The backtrace above is the exemplar's first frame, so it is a
        # client's when the counted event was a client report. An entry from
        # a release that did not record the source reads as server.
        if ErrorLog.column_names.include?("backtrace_source")
          create_attrs[:backtrace_source] = entry["capture_source"] == "client" ? "client" : "server"
        end
        begin
          # requires_new opens a SAVEPOINT: on PostgreSQL a failed INSERT aborts
          # its transaction, and every later statement -- including the recovery
          # lookup below -- fails with InFailedSqlTransaction. The savepoint
          # confines the damage to this INSERT so the batch can continue.
          ErrorLog.write_transaction(requires_new: true) do
            # The block runs before the row is validated, and hands it the
            # application this command already holds: validating the new row
            # otherwise loads it again, one SELECT for every group a flush
            # creates (hardening-1-0-rc2/REQ-98).
            created = ErrorLog.create!(**ErrorLog.clamp_text_attributes(ErrorLog.clamp_string_attributes(Services::SensitiveDataFilter.filter_attributes(create_attrs)))) do |record|
              record.application = application
            end
            @held << created.id
            yield created.id if block_given?
          end
        rescue ActiveRecord::RecordNotUnique
          # Another flush created this group between our lookups and this
          # INSERT -- the group-identity index objected. Two concurrent batches
          # for the same fingerprint is the NORMAL storm shape (every process
          # flushes its own batch), so this must not fail the entry: the counts
          # exist nowhere but in this payload. Re-run the same lookups and add
          # to the row that now exists, exactly as FindOrIncrementError does.
          #
          # Nested in its own transaction because the failed INSERT poisons the
          # surrounding one on PostgreSQL.
          @refused << [ hashes, env ]
          unless (target = existing_target(hashes, application, env))
            # MySQL's repeatable read: the group is newer than this
            # transaction's snapshot. A new attempt sees it.
            raise GroupsChanged if @may_start_over

            raise
          end

          add_to_refusing_group(target, count, last_seen, hashes)
          # Yield on the RECOVERY path too: these counts are as real as the ones
          # the winning INSERT wrote, so they need a time bucket as well, or a
          # raced create silently loses its volume from every window query.
          yield target.id if block_given?
        end
        count
      end

      # Reopens a resolved group the chunk holds, with an entry's count, and
      # returns the group that took the count.
      #
      # An open group may hold the identity already: groups from before
      # group_window existed keep it NULL, and share one. The unique index then
      # refuses, the resolved group stays as it was, and the count goes to the
      # open one, as in FindOrIncrementError#claim_conflicting_row
      # (hardening-1-0-rc2/REQ-122). The savepoint undoes the increment with
      # the reopen, and keeps the chunk's transaction usable on PostgreSQL.
      def reopen(resolved, count, last_seen, env, hashes)
        ErrorLog.write_transaction(requires_new: true) do
          # The count is incremented in SQL, never read into Ruby and written
          # back. This branch used to compute `resolved.occurrence_count + count`
          # and write that ABSOLUTE value, so two concurrent batches both read N
          # and both wrote N+count -- one batch's events vanished while both
          # reported success. The caller's lock serializes the pair on
          # PostgreSQL/MySQL; the atomic increment below conserves the count on
          # every adapter, including SQLite where FOR UPDATE is a no-op.
          ErrorLog.where(id: resolved.id).update_all([
            "occurrence_count = occurrence_count + ?", count
          ])

          # The reopen is a state transition the dashboard must see, so it stays
          # an update! -- update_all would skip the after_update_commit
          # broadcast. Reload first so this write does not clobber the increment
          # just made with a stale in-memory occurrence_count.
          resolved.reload
          attrs = {
            resolved: false,
            status: "new",
            resolved_at: nil,
            last_seen_at: last_seen
          }
          attrs[:reopened_at] = Time.current if ErrorLog.column_names.include?("reopened_at")
          attrs[:environment] = env if env && resolved.environment.blank?
          resolved.update!(attrs)
        end
        move_to_current_hash(resolved, hashes)
        resolved
      rescue ActiveRecord::RecordNotUnique
        add_to_open_twin(resolved, count, last_seen, env, hashes) || raise
      end

      # Adds an entry's count to the open group whose identity refused what the
      # entry would have done to `group`, and returns it. nil when no such group
      # can be seen and the chunk may not start over.
      def add_to_open_twin(group, count, last_seen, env, hashes)
        unless (target = open_twin(group.id, env))
          # MySQL's repeatable read, as for a refused INSERT.
          raise GroupsChanged if @may_start_over

          return
        end

        add_to_refusing_group(target, count, last_seen, hashes)
        target
      end

      # The open group holding the identity another would take from this entry,
      # by being reopened or by being given the entry's environment where it has
      # none.
      def open_twin(id, env)
        return unless (group = ErrorLog.find_by(id: id))

        group.environment = env if env && group.environment.blank?
        Queries::UnresolvedTwin.call(group)
      end

      # Adds an entry's count to the group that refused its INSERT, or its
      # reopening of another, or the environment it gave another.
      def add_to_refusing_group(target, count, last_seen, hashes)
        hold!(target.id)
        ErrorLog.where(id: target.id).update_all([
          "occurrence_count = occurrence_count + ?, last_seen_at = ?", count, last_seen
        ])
        move_to_current_hash(target, hashes)
      end

      # The row a retried INSERT should add to: any row holding this group
      # identity, whatever its status. Deliberately wider than the
      # priority-ordered lookups above -- the index has already proved a row
      # with this identity exists, so refusing to match a resolved or wont_fix
      # one would drop the counts instead.
      def existing_target(hashes, application, env)
        scope = with_hashes(ErrorLog, hashes).where(application_id: application.id)
        scope = scope.where(environment: [ env, nil ]) if env
        scope.order(last_seen_at: :desc).select(:id, :error_hash).first
      end

      # Rows with the entry's hash or, failing that, its v1 hash: the v1
      # fallback FindOrIncrementError applies, kept until 2.0 (REQ-5).
      def with_hashes(scope, hashes)
        return scope.where(error_hash: hashes.first) if hashes.size == 1

        scope.where(error_hash: hashes)
             .order(Arel.sql(ErrorLog.sanitize_sql_array([ "CASE WHEN error_hash = ? THEN 0 ELSE 1 END", hashes.first ])))
      end

      # A row found by the v1 hash takes the current one, in a savepoint. If
      # another row already holds that identity, the unique index raises and
      # the row keeps v1; its counts are already added.
      def move_to_current_hash(row, hashes)
        return if hashes.size == 1 || row.error_hash != hashes.last

        ErrorLog.write_transaction(requires_new: true) do
          ErrorLog.where(id: row.id).update_all(error_hash: hashes.first)
        end
      rescue ActiveRecord::RecordNotUnique
        nil
      end

      # Adds an entry's count to an open group in one atomic UPDATE, and returns
      # the group that took it; nil when no row did.
      #
      # `still` is what the batch's read saw of the row ({ resolved: false },
      # { status: "wont_fix" }). That read can be as old as the flush is long,
      # and a storm is when somebody is resolving groups on the dashboard, so
      # the UPDATE repeats the condition: a count never lands on a group that
      # has been resolved since without reopening it, or on one that is gone.
      #
      # A group with no environment takes the entry's, which changes its
      # identity, and another open group may hold that one already. The unique
      # index then refuses, this group stays as it was, and the count goes to
      # the other, as in FindOrIncrementError#update_or_claim
      # (hardening-1-0-rc2/REQ-125). Only that write takes a savepoint, which
      # keeps the chunk's transaction usable on PostgreSQL.
      def add_to_open_group(target, count, last_seen, env, hashes, still = nil)
        scope = ErrorLog.where(id: target.id)
        scope = scope.where(still) if still
        changed =
          if env && target.environment.blank?
            begin
              ErrorLog.write_transaction(requires_new: true) do
                scope.update_all([
                  "occurrence_count = occurrence_count + ?, last_seen_at = ?, environment = ?",
                  count, last_seen, env
                ])
              end
            rescue ActiveRecord::RecordNotUnique
              return add_to_open_twin(target, count, last_seen, env, hashes) || raise
            end
          else
            scope.update_all([
              "occurrence_count = occurrence_count + ?, last_seen_at = ?", count, last_seen
            ])
          end
        return unless changed.positive?

        move_to_current_hash(target, hashes)
        target
      end

      # true for an entry whose hash an earlier entry of this batch has
      # written to. That entry may have created the group, reopened it or
      # moved it from its v1 hash, none of which the batch's read knows, so
      # this one is looked up on its own, as every entry used to be.
      def looked_up_alone?(hashes)
        @written_hashes ||= Set.new
        written = hashes.any? { |hash| @written_hashes.include?(hash) }
        @written_hashes.merge(hashes)
        written
      end

      # The open group an entry's counts go to, asked of the database now: its
      # wont_fix row, else the unresolved row the full capture path would
      # increment.
      def open_target_now(hashes, application, env)
        [ wont_fix_target(hashes, application, env) || unresolved_target(hashes, application, env), nil ]
      end

      # The same choice from the batch's read, with the condition the read
      # applied to the row.
      def known_open_target(hashes, application, env)
        known = known_groups(application, env)
        if (row = first_holding(known[:wont_fix], hashes))
          [ row, { status: "wont_fix" } ]
        elsif (row = first_holding(known[:unresolved], hashes))
          [ row, { resolved: false } ]
        end
      end

      def known_resolved(hashes, application, env)
        first_holding(known_groups(application, env)[:resolved], hashes)
      end

      # The group the batch's read says an entry's counts go to: the open one,
      # else the resolved one they reopen, else nil for a group to create.
      def known_group(hashes, application, env)
        open_group, = known_open_target(hashes, application, env)
        open_group || known_resolved(hashes, application, env)
      end

      # The groups holding any hash of the batch, read once for the entries
      # with this environment (a batch has one, unless the gate recorded
      # others): three queries a flush where there were three an entry.
      #
      #   { hash => [[row, position], ...] } for each status: the rows
      #   wont_fix_target, unresolved_target and the locked read of a resolved
      #   group would choose from, under their conditions and in their ORDER
      #   BY, both evaluated by the database. Position is the row's place in
      #   that order.
      def known_groups(application, env)
        (@known_groups ||= {})[env] ||= begin
          in_application = ErrorLog.where(application_id: application.id, error_hash: batch_hashes(application))
          unresolved = FindOrIncrementError.within_group_window(
            in_application.unresolved.where("status IS NULL OR status <> ?", "wont_fix")
          )
          {
            wont_fix: by_hash_in_lookup_order(in_application.where(status: "wont_fix"), env),
            unresolved: by_hash_in_lookup_order(unresolved, env),
            resolved: by_hash_in_lookup_order(in_application.where(status: "resolved"), env)
          }
        end
      end

      def by_hash_in_lookup_order(scope, env)
        if env
          scope = scope.where(environment: [ env, nil ])
            .order(Arel.sql("CASE WHEN environment IS NULL THEN 1 ELSE 0 END"))
        end
        scope.order(last_seen_at: :desc).select(*GROUP_STATE)
             .each_with_index.group_by { |row, _position| row.error_hash }
      end

      # The first row holding one of the entry's hashes: its current hash
      # before its v1 hash (with_hashes), then the order the rows came in.
      def first_holding(rows_by_hash, hashes)
        hashes.each_with_index
              .flat_map { |hash, rank| rows_by_hash.fetch(hash, []).map { |row, position| [ rank, position, row ] } }
              .min_by { |rank, position, _row| [ rank, position ] }&.last
      end

      # Every hash an entry of this batch is counted under. An entry that
      # can't be read contributes none here; reconciling it reports it.
      def batch_hashes(application)
        @entries.flat_map do |entry|
          entry = entry.with_indifferent_access if entry.respond_to?(:with_indifferent_access)
          canonical_hashes(entry, application).compact
        rescue StandardError
          []
        end.uniq
      end

      # The unresolved row the full capture path would increment right now.
      # No time window: "won't fix" holds for as long as the row keeps the status.
      def wont_fix_target(hashes, application, env)
        scope = with_hashes(ErrorLog, hashes)
          .where(application_id: application.id)
          .where(status: "wont_fix")
        if env
          scope = scope.where(environment: [ env, nil ])
            .order(Arel.sql("CASE WHEN environment IS NULL THEN 1 ELSE 0 END"))
        end
        scope.order(last_seen_at: :desc).select(:id, :environment, :error_hash).first
      end

      def unresolved_target(hashes, application, env)
        # Disjoint from wont_fix_target. Not where.not(...): that would also
        # drop rows whose status is NULL.
        scope = FindOrIncrementError.within_group_window(
          with_hashes(ErrorLog.unresolved, hashes)
            .where("status IS NULL OR status <> ?", "wont_fix")
            .where(application_id: application.id)
        )
        if env
          scope = scope.where(environment: [ env, nil ])
            .order(Arel.sql("CASE WHEN environment IS NULL THEN 1 ELSE 0 END"))
        end
        scope.order(last_seen_at: :desc).select(:id, :environment, :error_hash).first
      end

      # The redaction LogError applies to a message, for exemplars that reach
      # the database by any other route (first-seen rows, the storm ledger).
      def redact_message(message)
        return message if message.blank?

        Services::SensitiveDataFilter.filter_attributes({ message: message.to_s })[:message]
      end

      # Finishes the same two-stage fingerprint the full capture path uses, so
      # counts land on the ErrorLog that path would have chosen.
      #
      # Returns [error_hash, error_hash_v1]. An entry buffered from 1.0.0-rc.2
      # on carries v2 as opaque_identity and v1 beside it. One buffered by
      # rc.1 or earlier has no v1: its opaque_identity is v1, and it is counted
      # under v1 alone (REQ-6).
      def canonical_hashes(entry, application)
        return [ entry["custom_hash"], nil ] if entry["custom_hash"].present?

        v1 = entry["opaque_identity_v1"].presence
        [
          canonical_hash(entry, application),
          v1 && Services::ErrorHashGenerator.complete(v1, application.id)
        ]
      end

      # The entry's own hash: v2 from rc.2 on, v1 for an entry buffered by rc.1.
      def canonical_hash(entry, application)
        # The gate hashed the identity from the RAW message and buffered only
        # the digest; the buffered "message" is redacted, so recomputing from
        # it here would produce a DIFFERENT fingerprint and storm counts would
        # land on a different row than the full capture path.
        opaque = entry["opaque_identity"].presence || Services::ErrorHashGenerator.opaque_identity(
          error_class: entry["error_class"],
          normalized_message: Services::ErrorHashGenerator.normalize_message(entry["message"]),
          frames: entry["first_app_frame"],
          controller_name: entry["controller_name"],
          action_name: entry["action_name"]
        )

        Services::ErrorHashGenerator.complete(opaque, application.id)
      end

      # An explicit environment captured at the gate wins over the worker's
      # own, mirroring LogError#resolve_environment for full captures.
      def entry_environment(entry)
        current_environment && (entry["environment"].presence || current_environment)
      end

      # nil when the column is not migrated yet, so every environment clause
      # above disappears and the command behaves exactly as before.
      def current_environment
        return nil unless ErrorLog.column_names.include?("environment")

        RailsErrorDashboard.configuration.current_environment
      end

      # Record the interval whose per-event timing was lost.
      #
      # Keyed by the interval, NOT by a storm episode: the gate can shed events
      # with its breaker closed and pass episode: nil, and a marker on the
      # episode vanished in exactly that case. The events are just as
      # untimed whether or not an episode object happens to exist.
      #
      # Bounds come from the entries themselves, so the gap describes when the
      # events actually happened rather than when the worker got to them.
      def record_timing_gap!(counted, application)
        return unless EventTimingGap.table_exists?

        times = @entries.filter_map do |entry|
          entry = entry.with_indifferent_access if entry.respond_to?(:with_indifferent_access)
          parse_time(entry["last_seen_at"]) || parse_time(entry["first_seen_at"])
        end
        first_seen = @entries.filter_map do |entry|
          entry = entry.with_indifferent_access if entry.respond_to?(:with_indifferent_access)
          parse_time(entry["first_seen_at"])
        end

        now = Time.current
        EventTimingGap.create!(
          application_id: application.id,
          covered_from: (first_seen + times).min || now,
          covered_until: times.max || now,
          events_affected: counted
        )
      end

      def upsert_storm_event(counted)
        return unless @episode.is_a?(Hash)
        return unless StormEvent.table_exists?

        started_at = parse_time(@episode["started_at"])
        return unless started_at

        # Read inside, and locked: every process flushes into this row, and what
        # is added to must be what the one before stored (hardening-1-0-rc2/REQ-152).
        # A lock and not `x = x + ?` in SQL, which could add the counts but not
        # merge the top fingerprints. The groups' transactions are over by now, so
        # nothing else is held while this waits.
        StormEvent.write_transaction do
          event = StormEvent.lock_active || StormEvent.create!(started_at: started_at)

          event.events_counted_only = event.events_counted_only.to_i + counted
          event.events_overflow = event.events_overflow.to_i + @overflow
          # events_total is the count-only total: in-map reconciled + overflow.
          # It deliberately excludes :lite/:full admissions (those became real
          # ErrorLog rows on the hot path and are never counted here), so it is
          # always events_counted_only + events_overflow. Derive it rather than
          # accumulate so it can't drift from its two components.
          event.events_total = event.events_counted_only.to_i + event.events_overflow.to_i
          event.fingerprints_affected = [ event.fingerprints_affected.to_i, @batch_entries.size ].max
          event.peak_rate_per_minute = [ event.peak_rate_per_minute.to_i, @episode["peak_rate_per_minute"].to_i ].max
          event.reached_open ||= @episode["reached_open"] == true
          # Sticky, like reached_open: once an episode has lost bucket timing it
          # has lost it, and a later flush that happens to succeed does not make
          # the earlier gap reappear. Guarded on the column so a host that has
          # not run the migration yet keeps flushing normally.
          if @buckets_incomplete && event.respond_to?(:buckets_incomplete)
            event.buckets_incomplete = true
          end
          event.top_fingerprints = top_fingerprints_json(event)
          event.ended_at = parse_time(@episode["ended_at"]) if @episode["ended_at"]
          event.save!
        end
      rescue => e
        RailsErrorDashboard::Services::CaptureFailureLog.report("Commands::FlushStormCounts#upsert_storm_event", e) do
          "Storm event upsert failed: #{e.class} - #{e.message}"
        end
      end

      def top_fingerprints_json(event)
        existing = event.top_fingerprints_list
        fresh = @batch_entries.map { |e|
          e = e.with_indifferent_access if e.respond_to?(:with_indifferent_access)
          { "class" => e["error_class"], "message" => redact_message(e["message"]).to_s[0, 120], "count" => e["count"].to_i }
        }

        merged = (existing + fresh)
          .group_by { |f| [ f["class"], f["message"] ] }
          .map { |_k, group| group.first.merge("count" => group.sum { |f| f["count"].to_i }) }

        merged.sort_by { |f| -f["count"].to_i }.first(5).to_json
      end

      def parse_time(value)
        return value if value.is_a?(Time) || value.is_a?(ActiveSupport::TimeWithZone)
        return nil if value.blank?

        Time.zone.parse(value.to_s)
      rescue ArgumentError
        nil
      end
    end
  end
end
