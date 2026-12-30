# frozen_string_literal: true

module RailsErrorDashboard
  # Background job to enforce the retention_days and occurrence_retention_days
  # configuration. Deletes error logs (and their associated records) not seen
  # for retention_days, then the occurrences of the errors still live that are
  # older than occurrence_retention_days, and, whatever both are, the cascade
  # patterns the error page doesn't show. Uses batch deletion (in_batches +
  # delete_all) for performance on large tables. Whatever the two are set to, it
  # also finishes the deletes a stopped process left half done.
  #
  # Schedule this job daily via your preferred scheduler (SolidQueue, Sidekiq, cron).
  #
  # @example Schedule in initializer
  #   RailsErrorDashboard.configure do |config|
  #     config.retention_days = 90
  #   end
  class RetentionCleanupJob < ApplicationJob
    queue_as :default

    # The errors retention applies to: "not seen for retention_days", not
    # "first seen retention_days ago". occurred_at is stamped when a group is
    # created and never moves, so expiring by it deleted errors that were still
    # happening today -- with their comments and triage history -- the day
    # they turned N days old.
    #
    # Equivalent to COALESCE(last_seen_at, occurred_at) < cutoff (the NULL arm
    # covers rows from before last_seen_at existed), but written so that each
    # arm can use its own index; wrapping the columns in COALESCE would force a
    # full scan of the largest table on every run.
    #
    # Public because the rake task previews the same selection before it asks
    # for confirmation.
    def self.expired_scope(cutoff)
      ErrorLog.where(
        "last_seen_at < :cutoff OR (last_seen_at IS NULL AND occurred_at < :cutoff)", cutoff: cutoff
      )
    end

    # What a claimed group's error_hash starts with; its id is the rest. No
    # capture or storm flush looks for such a hash: theirs are hex digests.
    CLAIM_PREFIX = "deleting:"

    # The groups a delete has claimed. Between runs, those are the ones left by
    # a process that stopped half way.
    def self.claimed_scope
      ErrorLog.where("error_hash LIKE ?", "#{CLAIM_PREFIX}%")
    end

    # Deletes error logs and everything that references them, 1,000 logs at a
    # time. Occurrences, comments and cascade patterns hold foreign keys to the
    # log, so they go first, in batches: one group can have hundreds of
    # thousands of occurrences, and one unbounded DELETE would lock the table.
    # Public because rails_error_dashboard:cleanup_resolved deletes the same way.
    #
    # A capture waits for its group's lock, so the groups can't be held for all
    # of that. Nor can their dependents go before anything is decided: a group
    # that recurred meanwhile would no longer be expired, and would stay, with
    # its occurrences and comments gone. So the groups are claimed first
    # (hardening-1-0-rc2/REQ-133). From then on they are going, and an error
    # that recurs opens a new group. A claim whose process dies is finished by
    # the next retention run.
    #
    # @param scope [ActiveRecord::Relation] the ErrorLog rows to delete
    # @yieldparam ids [Array<Integer>] the error logs just deleted, after each
    #   commit, so a caller knows which went when a later 1,000 fail
    # @return [Integer] number of error logs deleted
    def self.delete_with_dependents(scope)
      deleted = 0
      scope.in_batches(of: 1000) do |batch|
        claimed = claim(batch)
        next if claimed.empty?

        delete_dependents_of(claimed)
        gone = ErrorLog.write_transaction do
          held = ErrorLog.where(id: claimed).lock_by_id(true).pluck(:id)
          # Again, for what was stored since: an occurrence, a comment or a
          # cascade pattern, whose foreign key would refuse the delete
          # (hardening-1-0-rc2/REQ-127). None can be stored now: each needs a
          # lock on its group that this one refuses.
          delete_dependents_of(held)
          # And the buckets by a locking read, which sees what is committed now.
          # MySQL shows a transaction's other reads the rows as they were at its
          # first one, without the bucket of an occurrence that occurrence
          # retention had while this waited for it (hardening-1-0-rc2/REQ-135).
          delete_event_counts(EventCount.where(error_log_id: held)) if EventCount.table_exists?
          ErrorLog.where(id: held).delete_all
          held
        end
        deleted += gone.size
        yield gone if block_given? && gone.any?
      end
      deleted
    end

    # Takes the groups out of the reach of every capture and storm flush, which
    # find a group by its error_hash, and frees its place in the unique index
    # for the group a recurrence opens. Only while it writes that does a capture
    # wait.
    #
    # Locked by id first: an UPDATE takes the groups as it scans them, and
    # deadlocked with a storm flush of the same ones (hardening-1-0-rc2/REQ-110).
    # A group counted on while this waited for it no longer matches an expiry
    # scope, and isn't claimed.
    #
    # @return [Array<Integer>] the ids of the groups claimed
    def self.claim(batch)
      # || is a logical OR on MySQL
      hash = ErrorLog.connection.adapter_name.match?(/mysql|trilogy/i) ? "CONCAT(?, id)" : "? || id"
      ErrorLog.write_transaction do
        batch.lock_by_id(true).pluck(:id).tap do |held|
          ErrorLog.where(id: held).update_all([ "error_hash = #{hash}", CLAIM_PREFIX ]) if held.any?
        end
      end
    end
    private_class_method :claim

    # One DELETE, for rows nothing has to be read or locked for first.
    # @return [Integer] number of rows deleted
    def self.delete_batch(batch)
      batch.klass.write_transaction(single_statement: true) { batch.delete_all }
    end

    # Everything that references the errors, 1,000 rows at a time.
    #
    # @param error_ids [Array<Integer>]
    def self.delete_dependents_of(error_ids)
      # Locked by id, and the occurrences before their contexts: occurrence
      # retention can want the same ones, and takes them in that order. A DELETE
      # takes its rows as it scans them (hardening-1-0-rc2/REQ-135).
      each_thousand_ids(ErrorOccurrence.where(error_log_id: error_ids)) do |ids|
        ErrorOccurrence.write_transaction do
          ErrorOccurrence.where(id: lock_occurrences(ids).pluck(:id)).delete_all
        end
      end
      # Each occurrence's stored context. Named here for the same reason as the
      # event counts below: delete_all fires no :dependent callback.
      if ErrorOccurrenceContext.table_exists?
        each_thousand_ids(ErrorOccurrenceContext.where(error_log_id: error_ids)) do |ids|
          delete_batch(ErrorOccurrenceContext.where(id: ids))
        end
      end
      # Hour buckets for storm-shed events. Listed explicitly because delete_all
      # does not fire the has_many :dependent callback on ErrorLog -- without
      # this line the buckets outlive the group they describe, forever.
      if EventCount.table_exists?
        EventCount.where(error_log_id: error_ids).in_batches(of: 1000) { |batch| delete_event_counts(batch) }
      end
      ErrorComment.where(error_log_id: error_ids).in_batches(of: 1000) { |batch| delete_batch(batch) }
      delete_cascade_patterns_of(error_ids)
    end
    private_class_method :delete_dependents_of

    # The scope's ids, 1,000 at a time. As in_batches reads them, but it yields a
    # relation that keeps the scope's conditions, and a lock or a DELETE has to
    # name ids alone. With a condition on another column MySQL can go through
    # that column's index, and locks the index entry before the row; a DELETE
    # that holds the row wants the entry, and the two deadlock
    # (hardening-1-0-rc2/REQ-135).
    def self.each_thousand_ids(scope)
      last = 0
      loop do
        ids = scope.where(scope.arel_table[:id].gt(last)).reorder(:id).limit(1000).pluck(:id)
        yield ids if ids.any?
        break if ids.size < 1000

        last = ids.last
      end
    end
    private_class_method :each_thousand_ids

    # The occurrences that are still there, locked until the transaction ends.
    def self.lock_occurrences(ids) = ErrorOccurrence.where(id: ids).order(:id).lock
    private_class_method :lock_occurrences

    # Locked in the order a storm flush and accumulate_all add to them: a
    # DELETE takes its rows as it scans them, and deadlocked with either
    # (hardening-1-0-rc2/REQ-110).
    def self.delete_event_counts(scope)
      EventCount.write_transaction do
        ids = scope.reorder(:error_log_id, :bucket_at).lock.pluck(:id)
        EventCount.where(id: ids).delete_all if ids.any?
      end
    end
    private_class_method :delete_event_counts

    def self.delete_cascade_patterns_of(error_ids)
      Commands::DeleteCascadePatterns.call(
        CascadePattern.where(parent_error_id: error_ids).or(CascadePattern.where(child_error_id: error_ids))
      )
    end
    private_class_method :delete_cascade_patterns_of

    # The occurrences occurrence retention deletes. After the job has expired
    # old errors, every row left here belongs to an error that is still live.
    # The (occurred_at, error_log_id) index covers the condition. Public
    # because the rake task previews the same selection.
    def self.expired_occurrences(cutoff)
      ErrorOccurrence.where("occurred_at < ?", cutoff)
    end

    # Deletes the occurrences older than +cutoff+ and their stored contexts,
    # 1,000 at a time. Before a batch goes, its events are added to their
    # groups' EventCount buckets, in the same transaction, so every window
    # count the dashboard shows still includes them: only the per-event detail
    # (user, request, release, context) is lost. The group row isn't touched,
    # so its occurrence_count and first and last seen stay as they were.
    #
    # The occurrences are locked before they are counted, by id. A second run
    # that wants the same ones waits, and finds them gone: read without the
    # lock, both counted them. A delete of their group has to delete them first,
    # so it waits too, and then deletes the buckets they were added to
    # (hardening-1-0-rc2/REQ-135). No capture touches an occurrence it didn't
    # just write, so none waits.
    #
    # A batch whose buckets can't be written is rolled back, buckets and all,
    # and the pass stops there: deleting it would drop its events from every
    # window. A transient store error raises out of here, like any other.
    #
    # @param cutoff [Time]
    # @return [Integer] number of occurrences deleted
    def self.delete_old_occurrences(cutoff)
      with_contexts = ErrorOccurrenceContext.table_exists?
      buckets_usable = nil
      deleted = 0

      each_thousand_ids(expired_occurrences(cutoff)) do |batch|
        # Whether the bucket table is there, asked once for the pass, at its
        # first batch (hardening-1-0-rc2/REQ-98). A transient failure raises
        # from here, as from the write.
        buckets_usable = EventCount.table_exists? if buckets_usable.nil?

        # requires_new: inside a caller's transaction a plain one only joins
        # it, and the Rollback below would undo nothing.
        removed = ErrorOccurrence.write_transaction(requires_new: true) do
          rows = lock_occurrences(batch).pluck(:id, :error_log_id, :occurred_at)
          next 0 if rows.empty?

          # One statement for the whole batch, however many buckets it falls
          # in (hardening-1-0-rc2/REQ-119).
          written = buckets_usable &&
            EventCount.accumulate_all(rows.map { |_id, error_log_id, occurred_at| [ error_log_id, occurred_at ] }) == :written
          raise ActiveRecord::Rollback unless written

          ids = rows.map(&:first)
          if with_contexts
            ErrorOccurrenceContext.where(id: ErrorOccurrenceContext.where(error_occurrence_id: ids).pluck(:id)).delete_all
          end
          ErrorOccurrence.where(id: ids).delete_all
        end

        unless removed
          RailsErrorDashboard::Logger.error(
            "Occurrence retention stopped after #{deleted} occurrences: " \
            "their event count buckets couldn't be written, so no more were deleted"
          )
          break
        end
        deleted += removed
      end

      deleted
    end

    # The number of occurrences the last #perform deleted.
    attr_reader :occurrences_deleted

    # The number of hidden cascade patterns the last #perform deleted, without
    # those that went with an error.
    attr_reader :hidden_patterns_deleted

    # @return [Integer] number of errors deleted
    def perform
      config = RailsErrorDashboard.configuration
      deleted_count = finish_claimed_errors
      deleted_count += expire_errors(config.retention_days) if config.retention_days.present?
      # After the errors, so only live errors' occurrences are left to delete.
      # It runs whatever happened above: each pass has its own rescue.
      @occurrences_deleted = expire_occurrences(config.occurrence_retention_days)
      @hidden_patterns_deleted = delete_hidden_cascade_patterns
      deleted_count
    end

    private

    # Own rescue, like every pass: a claim that can't be finished must not keep
    # the rest from expiring.
    def finish_claimed_errors
      deleted_count = self.class.delete_with_dependents(self.class.claimed_scope)
      if deleted_count > 0
        Services::AnalyticsCacheManager.clear
        RailsErrorDashboard::Logger.info("Retention cleanup: finished deleting #{deleted_count} errors")
      end
      deleted_count
    rescue => e
      RailsErrorDashboard::Logger.error("Retention cleanup of unfinished deletes failed: #{e.class} - #{e.message}")
      0
    end

    def expire_errors(retention_days)
      cutoff = retention_days.days.ago

      # Rack Attack events live in their own table and expire independently of
      # errors — clean them up BEFORE the early return below, which fires
      # whenever no error logs happen to be expired.
      cleanup_rack_attack_events(cutoff)
      cleanup_missing_translations(cutoff)
      cleanup_storm_flush_batches(cutoff)
      cleanup_diagnostic_dumps(cutoff)
      cleanup_swallowed_exceptions(cutoff)
      cleanup_event_timing_gaps(cutoff)

      expired_scope = self.class.expired_scope(cutoff)
      return 0 if expired_scope.none?

      deleted_count = self.class.delete_with_dependents(expired_scope)

      # delete_all skips callbacks, and the stat cards are cached.
      Services::AnalyticsCacheManager.clear if deleted_count > 0

      if deleted_count > 0
        RailsErrorDashboard::Logger.info(
          "Retention cleanup: deleted #{deleted_count} errors older than #{retention_days} days"
        )
      end

      deleted_count
    rescue => e
      RailsErrorDashboard::Logger.error("Retention cleanup failed: #{e.class} - #{e.message}")
      0
    end

    def expire_occurrences(days)
      return 0 if days.blank?

      deleted = self.class.delete_old_occurrences(days.days.ago)
      if deleted > 0
        # The counts are unchanged, but affected users and the occurrence
        # lists aren't, and the stat cards are cached.
        Services::AnalyticsCacheManager.clear
        RailsErrorDashboard::Logger.info(
          "Retention cleanup: deleted #{deleted} occurrences older than #{days} days"
        )
      end
      deleted
    rescue => e
      RailsErrorDashboard::Logger.error("Occurrence retention failed: #{e.class} - #{e.message}")
      0
    end

    # The cascade patterns the error page doesn't show, whatever retention_days
    # is: nil keeps errors, and these aren't errors. Detection deletes them too,
    # but not on a host that has stopped running it (hardening-1-0-rc2/REQ-114).
    def delete_hidden_cascade_patterns
      deleted = Commands::DeleteCascadePatterns.hidden
      if deleted > 0
        RailsErrorDashboard::Logger.info("Retention cleanup: deleted #{deleted} hidden cascade patterns")
      end
      deleted
    rescue => e
      RailsErrorDashboard::Logger.error("Deleting hidden cascade patterns failed: #{e.class} - #{e.message}")
      0
    end

    # Expire the storm batch ledger. Its only job is to make a replayed batch
    # a no-op, and a replay arrives within the job's retry window (minutes),
    # so rows well past the retention cutoff protect nothing. Own rescue, like
    # the rack-attack cleanup: a failure here must never block error cleanup.
    def cleanup_storm_flush_batches(cutoff)
      return unless RailsErrorDashboard.configuration.enable_storm_protection
      return unless StormFlushBatch.table_exists?

      deleted = 0
      StormFlushBatch.where("applied_at < ?", cutoff).in_batches(of: 1000) do |batch|
        deleted += self.class.delete_batch(batch)
      end

      if deleted > 0
        RailsErrorDashboard::Logger.info(
          "Retention cleanup: deleted #{deleted} storm flush batch records"
        )
      end
    rescue => e
      RailsErrorDashboard::Logger.debug(
        "Storm flush batch retention cleanup failed: #{e.class} - #{e.message}"
      )
    end

    # Diagnostic dumps and swallowed-exception aggregates are written
    # independently of error logs and nothing else ever deletes them, so they
    # grew without bound. Not gated on their feature flags: rows written while
    # a feature was on must still expire after it is switched off. Own rescue
    # each, like the cleanups around them.
    def cleanup_diagnostic_dumps(cutoff)
      return unless DiagnosticDump.table_exists?

      deleted = 0
      DiagnosticDump.where("captured_at < ?", cutoff).in_batches(of: 1000) do |batch|
        deleted += self.class.delete_batch(batch)
      end

      if deleted > 0
        RailsErrorDashboard::Logger.info(
          "Retention cleanup: deleted #{deleted} diagnostic dumps"
        )
      end
    rescue => e
      RailsErrorDashboard::Logger.debug(
        "Diagnostic dump retention cleanup failed: #{e.class} - #{e.message}"
      )
    end

    def cleanup_swallowed_exceptions(cutoff)
      return unless SwallowedException.table_exists?

      deleted = 0
      SwallowedException.where("period_hour < ?", cutoff).in_batches(of: 1000) do |batch|
        deleted += self.class.delete_batch(batch)
      end

      if deleted > 0
        RailsErrorDashboard::Logger.info(
          "Retention cleanup: deleted #{deleted} swallowed exception records"
        )
      end
    rescue => e
      RailsErrorDashboard::Logger.debug(
        "Swallowed exception retention cleanup failed: #{e.class} - #{e.message}"
      )
    end

    # Timing gaps are pruned by their OWN age, not by a group.
    #
    # A gap describes an interval, not an error, so there is no error_log_id to
    # cascade from -- without this it would accumulate for the life of the
    # installation. It also runs ABOVE the early return in #perform, which
    # fires whenever no error logs happen to be expired: gaps expire
    # independently of errors, exactly like the rack-attack events whose
    # comment already warns about this.
    #
    # Safe to prune on covered_until: once the cutoff has moved past a gap, no
    # window the dashboard displays can still reach it, so the warning it
    # carries is no longer meaningful. Own rescue, like its siblings.
    def cleanup_event_timing_gaps(cutoff)
      return unless EventTimingGap.table_exists?

      # Kept for the LONGER of the two horizons that govern it.
      #
      # This used the configured retention cutoff alone, which is wrong
      # whenever retention is shorter than the window the dashboard reports on:
      # at retention_days = 7 the gap was deleted while the events it qualified
      # were still on the page -- ten monthly events, no warning, group still
      # active. A gap outlives its own retention precisely because the figures
      # it qualifies do.
      #
      # Deleting it only once BOTH clocks have passed means the warning can
      # never disappear while the numbers it describes are still displayed.
      # The reverse case is unaffected: with the 90-day default the retention
      # cutoff is already the later of the two, so nothing is kept longer than
      # before.
      gap_cutoff = [ cutoff, Queries::DashboardStats::WIDEST_DISPLAYED_WINDOW.ago ].min

      deleted = 0
      EventTimingGap.where("covered_until < ?", gap_cutoff).in_batches(of: 1000) do |batch|
        deleted += self.class.delete_batch(batch)
      end

      if deleted > 0
        RailsErrorDashboard::Logger.info(
          "Retention cleanup: deleted #{deleted} event timing gaps"
        )
      end
    rescue => e
      RailsErrorDashboard::Logger.debug(
        "Event timing gap retention cleanup failed: #{e.class} - #{e.message}"
      )
    end

    # Expire missing-translation rows not seen since the cutoff. A key that
    # is still missing is still being seen, so it keeps its row (and its
    # first_seen_at); only keys that stopped missing age out.
    #
    # Not gated on the feature flag: rows collected while tracking was on
    # must still age out after it is turned off.
    def cleanup_missing_translations(cutoff)
      return unless MissingTranslation.table_exists?

      deleted = 0
      MissingTranslation.where("last_seen_at < ?", cutoff).in_batches(of: 1000) do |batch|
        deleted += self.class.delete_batch(batch)
      end

      if deleted > 0
        RailsErrorDashboard::Logger.info(
          "Retention cleanup: deleted #{deleted} missing translations"
        )
      end
    rescue => e
      RailsErrorDashboard::Logger.debug(
        "Missing translation retention cleanup failed: #{e.class} - #{e.message}"
      )
    end

    # Expire aggregated Rack Attack event rows. Isolated in its own rescue so a
    # failure here (e.g. table not yet migrated) never blocks error cleanup.
    def cleanup_rack_attack_events(cutoff)
      return unless RailsErrorDashboard.configuration.enable_rack_attack_tracking
      return unless RackAttackEvent.table_exists?

      deleted = 0
      RackAttackEvent.where("period_hour < ?", cutoff).in_batches(of: 1000) do |batch|
        deleted += self.class.delete_batch(batch)
      end

      if deleted > 0
        RailsErrorDashboard::Logger.info(
          "Retention cleanup: deleted #{deleted} rack attack events"
        )
      end
    rescue => e
      RailsErrorDashboard::Logger.debug(
        "Rack attack retention cleanup failed: #{e.class} - #{e.message}"
      )
    end
  end
end
