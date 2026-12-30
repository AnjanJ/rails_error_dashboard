# frozen_string_literal: true

module RailsErrorDashboard
  module Commands
    # Command: Delete multiple errors at once
    # This is a write operation that deletes multiple ErrorLog records and
    # everything that references them
    class BatchDeleteErrors
      include RailsErrorDashboard::Translation

      def self.call(error_ids)
        new(error_ids).call
      end

      def initialize(error_ids)
        @error_ids = Array(error_ids).compact
      end

      def call
        return { success: false, count: 0, errors: [ red_t("red.commands.no_error_ids") ] } if @error_ids.empty?

        deleted_ids = []
        failure = nil
        begin
          delete_groups(deleted_ids)
        rescue => e
          RailsErrorDashboard::Logger.error("Batch delete failed: #{e.message}")
          failure = e.message
        end

        # 1,000 errors are committed at a time, so some can have gone before a
        # failure (hardening-1-0-rc2/REQ-126). They are counted, and the plugins
        # hear of them, once, whatever came after.
        if deleted_ids.any?
          Services::AnalyticsCacheManager.clear
          PluginRegistry.dispatch(:on_errors_batch_deleted, deleted_ids)
        end

        {
          success: failure.nil?,
          count: deleted_ids.size,
          total: @error_ids.size,
          errors: [ failure ].compact
        }
      end

      private

      # Dependents first, each table 1,000 rows at a time, no row loaded: the
      # retention job's delete. destroy_all loaded every error, occurrence,
      # comment and cascade pattern, and deleted them one statement each.
      #
      # A capture can hold two groups in an order it can't choose
      # (FindOrIncrementError#call), so a delete that takes them by id can still
      # deadlock with it. When the database ends the delete, the groups that are
      # left are deleted again, once (hardening-1-0-rc2/REQ-126). Not inside a
      # caller's transaction, which the deadlock ended too.
      #
      # @param deleted_ids [Array<Integer>] takes the ids of the errors that went
      def delete_groups(deleted_ids)
        retried = false
        begin
          RetentionCleanupJob.delete_with_dependents(ErrorLog.where(id: @error_ids)) { |ids| deleted_ids.concat(ids) }
        rescue ActiveRecord::Deadlocked
          raise if retried || ErrorLog.current_transaction.open?

          retried = true
          retry
        end
      end
    end
  end
end
