# frozen_string_literal: true

module RailsErrorDashboard
  module Commands
    # Command: Mute notifications for an error
    # Muted errors still appear in the dashboard but do not trigger any notifications.
    class MuteError
      def self.call(error_id, muted_by: nil, reason: nil, muted_by_verified: false)
        new(error_id, muted_by, reason, muted_by_verified).call
      end

      def initialize(error_id, muted_by, reason, muted_by_verified = false)
        @error_id = error_id
        @muted_by = muted_by
        @reason = reason
        @muted_by_verified = muted_by_verified == true
      end

      def call
        error = ErrorLog.find(@error_id)

        if @reason.present?
          error.comments.create!(
            author_name: @muted_by || "System",
            body: "Muted notifications: #{@reason}"
          )
        end

        attributes = { muted: true, muted_at: Time.current, muted_by: @muted_by, muted_reason: @reason }
        # true only when the name came from config.dashboard_actor. Skipped on an
        # app that updated the gem but hasn't migrated.
        attributes[:muted_by_verified] = @muted_by_verified if ErrorLog.column_names.include?("muted_by_verified")
        error.update!(attributes)

        Services::AnalyticsCacheManager.clear
        PluginRegistry.dispatch(:on_error_muted, error)
        error
      end
    end
  end
end
