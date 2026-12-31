# frozen_string_literal: true

module RailsErrorDashboard
  module Commands
    # Command: Mute notifications for an error
    # Muted errors still appear in the dashboard but do not trigger any notifications.
    class MuteError
      def self.call(error_id, muted_by: nil, reason: nil, muted_by_verified: false)
        new(error_id, muted_by, reason, muted_by_verified).call
      end

      # What muted_reason stores of a reason: all of it, or on MySQL the 255
      # characters its string column holds. The comment always keeps the whole
      # reason (hardening-1-0-rc2/REQ-141).
      # @api private
      def self.column_reason(reason)
        limit = ErrorLog.columns_hash["muted_reason"]&.limit
        reason.is_a?(String) && limit ? reason[0, limit] : reason
      end

      def initialize(error_id, muted_by, reason, muted_by_verified = false)
        @error_id = error_id
        @muted_by = muted_by
        @reason = reason
        @muted_by_verified = muted_by_verified == true
      end

      def call
        error = ErrorLog.find(@error_id)

        attributes = { muted: true, muted_at: Time.current, muted_by: @muted_by, muted_reason: self.class.column_reason(@reason) }
        # true only when the name came from config.dashboard_actor. Skipped on an
        # app that updated the gem but hasn't migrated.
        attributes[:muted_by_verified] = @muted_by_verified if ErrorLog.column_names.include?("muted_by_verified")

        # Both or neither (hardening-1-0-rc2/REQ-128). The error first, then the
        # comment, as in SnoozeError: on MySQL the comment's foreign key locks
        # its error in share mode, and two writers that each held that lock
        # deadlocked over the update. requires_new, so that a refused comment
        # undoes the update inside a caller's transaction too.
        ErrorLog.write_transaction(requires_new: true) do
          error.update!(attributes)

          if @reason.present?
            error.comments.create!(
              author_name: @muted_by || "System",
              body: "Muted notifications: #{@reason}"
            )
          end
        end

        Services::AnalyticsCacheManager.clear
        PluginRegistry.dispatch(:on_error_muted, error)
        error
      end
    end
  end
end
