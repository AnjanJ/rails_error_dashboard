# frozen_string_literal: true

module RailsErrorDashboard
  module Commands
    # Command: Mark an error as resolved
    # This is a write operation that updates an ErrorLog record
    class ResolveError
      def self.call(error_id, resolution_data = {})
        new(error_id, resolution_data).call
      end

      def initialize(error_id, resolution_data = {})
        @error_id = error_id
        @resolution_data = resolution_data
      end

      def call
        error = ErrorLog.find(@error_id)

        attributes = {
          resolved: true,
          resolved_at: Time.current,
          resolved_by_name: @resolution_data[:resolved_by_name],
          resolution_comment: @resolution_data[:resolution_comment],
          resolution_reference: @resolution_data[:resolution_reference],
          status: "resolved"
        }
        # true only when the name came from config.dashboard_actor (or a signed
        # webhook). Skipped on an app that updated the gem but hasn't migrated.
        if ErrorLog.column_names.include?("resolved_by_verified")
          attributes[:resolved_by_verified] = @resolution_data[:resolved_by_verified] == true
        end
        ErrorLog.write_transaction { error.update!(attributes) }
        # The stat cards are cached; a user action must show up at once.
        Services::AnalyticsCacheManager.clear

        # Dispatch plugin event for resolved error
        PluginRegistry.dispatch(:on_error_resolved, error)

        # Host callbacks (issue-tracker close) and the instrumentation event.
        Services::ResolutionCallbacks.call(error, resolved_by: @resolution_data[:resolved_by_name])

        error
      end
    end
  end
end
