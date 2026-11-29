# frozen_string_literal: true

module RailsErrorDashboard
  module Queries
    # The unresolved error holding the group identity that a resolved error
    # would take back if it were reopened (hardening-1-0-rc2/REQ-79). Pre-0.12
    # duplicates can leave such a pair: a group resolved before 20260915000001
    # merged the open ones.
    #
    # Matched as index_error_logs_on_group_identity matches: application, error
    # hash, environment and group window, with NULL the same as an empty
    # string. MySQL compares in its collations, as its generated column does.
    #
    # @return [ErrorLog, nil]
    class UnresolvedTwin
      def self.call(error)
        new(error).call
      end

      def initialize(error)
        @error = error
      end

      def call
        return nil if @error.error_hash.blank?

        scope = ErrorLog.unresolved
          .where(application_id: @error.application_id, error_hash: @error.error_hash)
          .where.not(id: @error.id)
        scope = same_or_empty(scope, "environment")
        scope = same_or_empty(scope, "group_window")
        scope.order(:id).first
      end

      private

      def same_or_empty(scope, column)
        return scope unless ErrorLog.column_names.include?(column)

        value = @error.public_send(column)
        value.to_s.empty? ? scope.where(column => [ nil, "" ]) : scope.where(column => value)
      end
    end
  end
end
