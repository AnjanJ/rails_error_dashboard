# frozen_string_literal: true

module RailsErrorDashboard
  module Commands
    # Command: Delete cascade patterns, 1,000 at a time
    #
    # Nothing references a pattern, and one that is detected again is stored
    # again.
    class DeleteCascadePatterns
      BATCH_SIZE = 1000

      # How long a pattern the error page doesn't show is kept once detection
      # has stopped finding it.
      HIDDEN_FOR = 30.days

      # Deletes the patterns the error page doesn't show and in which no
      # detection has seen the child follow for HIDDEN_FOR: too improbable, with
      # no probability yet, or written by rc.2, which nothing counts on from
      # (hardening-1-0-rc2/REQ-114). Cascade detection and RetentionCleanupJob
      # both run it.
      #
      # @return [Integer] number of patterns deleted
      def self.hidden = call(hidden_scope)

      # Public because the retention_cleanup rake task previews the same
      # selection before it asks for confirmation.
      #
      # @return [ActiveRecord::Relation] the patterns .hidden deletes
      def self.hidden_scope
        return CascadePattern.none unless CascadePattern.table_exists?

        hidden = CascadePattern.where("cascade_probability < ? OR cascade_probability IS NULL",
                                      Queries::ErrorCascades::DEFAULT_MIN_PROBABILITY)
        # Retention may run before the host has migrated.
        hidden = hidden.or(CascadePattern.where(counted_until: nil)) if CascadePattern.counts_parents?
        hidden.where("last_detected_at < ?", HIDDEN_FOR.ago)
      end

      # @param scope [ActiveRecord::Relation] the CascadePattern rows to delete
      # @return [Integer] number of patterns deleted
      def self.call(scope)
        deleted = 0
        # Locked by id first: a DELETE takes its rows as it scans them, so two
        # deletes of the same patterns could each hold one the other waits for
        # (hardening-1-0-rc2/REQ-110). By id is also the order detection writes
        # them in. The scope is checked again under the
        # lock: a pattern detected while this waited for it stays.
        scope.in_batches(of: BATCH_SIZE) do |batch|
          deleted += CascadePattern.write_transaction do
            CascadePattern.where(id: batch.reorder(:id).lock.pluck(:id)).delete_all
          end
        end
        deleted
      end
    end
  end
end
