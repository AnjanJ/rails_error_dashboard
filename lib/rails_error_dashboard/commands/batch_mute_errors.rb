# frozen_string_literal: true

module RailsErrorDashboard
  module Commands
    # Command: Mute multiple errors at once
    class BatchMuteErrors
      include RailsErrorDashboard::Translation

      def self.call(error_ids, muted_by: nil, reason: nil, muted_by_verified: false)
        new(error_ids, muted_by, reason, muted_by_verified).call
      end

      def initialize(error_ids, muted_by = nil, reason = nil, muted_by_verified = false)
        @error_ids = Array(error_ids).compact
        @muted_by = muted_by
        @reason = reason
        @muted_by_verified = muted_by_verified == true
      end

      def call
        return { success: false, count: 0, errors: [ red_t("red.commands.no_error_ids") ] } if @error_ids.empty?

        # Each row's update is broadcast when live updates are on, so what the
        # broadcasts read is loaded here for all the rows. In id order, the order
        # every writer of several groups takes them in.
        errors = Services::ErrorBroadcaster.rows_for_broadcast(ErrorLog.where(id: @error_ids).order(:id))
        # Skipped on an app that updated the gem but hasn't migrated.
        mark = ErrorLog.column_names.include?("muted_by_verified") ? { muted_by_verified: @muted_by_verified } : {}

        muted_count = 0
        failed_ids = []
        failures = {}
        muted_errors = []

        errors.each do |error|
          begin
            # Both or neither (hardening-1-0-rc2/REQ-128), the error first and
            # then the comment: see MuteError. A transaction for each error, so
            # one is locked at a time and a refused comment undoes its own error
            # only; requires_new, so that it does inside a caller's too.
            ErrorLog.write_transaction(requires_new: true) do
              error.update!(
                muted: true,
                muted_at: Time.current,
                muted_by: @muted_by,
                muted_reason: MuteError.column_reason(@reason),
                **mark
              )
              # The comment a single mute writes, so the reason shows in the thread
              if @reason.present?
                error.comments.create!(author_name: @muted_by || "System", body: "Muted notifications: #{@reason}")
              end
            end
            muted_count += 1
            muted_errors << error
          rescue => e
            failed_ids << error.id
            failures[error.id] = "#{e.class}: #{e.message}"
            # Rails.logger, not RED's logger: log_level defaults to :silent, and
            # this is the only record of why the row failed
            Rails.logger.warn("[RailsErrorDashboard] Failed to mute error #{error.id}: #{e.class}: #{e.message}")
          end
        end

        Services::AnalyticsCacheManager.clear if muted_count.positive?

        PluginRegistry.dispatch(:on_errors_batch_muted, muted_errors) if muted_errors.any?

        {
          success: failed_ids.empty?,
          count: muted_count,
          total: @error_ids.size,
          failed_ids: failed_ids,
          failures: failures,
          errors: failed_ids.empty? ? [] : [ "#{red_tp("red.commands.batch_failed.mute", count: failed_ids.size)} (#{failed_ids.map { |id| "##{id}" }.join(", ")})" ]
        }
      rescue => e
        RailsErrorDashboard::Logger.error("Batch mute failed: #{e.message}")
        { success: false, count: 0, total: @error_ids.size, errors: [ e.message ] }
      end
    end
  end
end
