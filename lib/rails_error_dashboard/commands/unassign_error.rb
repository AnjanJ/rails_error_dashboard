# frozen_string_literal: true

module RailsErrorDashboard
  module Commands
    # Command: Unassign an error from its current user
    # This is a write operation that clears assignment fields on an ErrorLog record
    class UnassignError
      def self.call(error_id)
        new(error_id).call
      end

      def initialize(error_id)
        @error_id = error_id
      end

      def call
        error = ErrorLog.find(@error_id)
        ErrorLog.write_transaction do
          error.update!(
            assigned_to: nil,
            assigned_at: nil
          )
        end
        # The assignee filter is cached (Queries::FilterOptions), as the stat
        # cards are; a user action must show up at once.
        Services::AnalyticsCacheManager.clear
        error
      end
    end
  end
end
