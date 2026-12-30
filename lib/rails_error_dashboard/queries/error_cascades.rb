# frozen_string_literal: true

module RailsErrorDashboard
  module Queries
    # Find cascade patterns for an error (which errors it often follows, which often follow it)
    #
    # A cascade is one error often following another within 60 seconds. It is a
    # sequence in time, not a cause: a lead to check.
    #
    # @example
    #   cascades = ErrorCascades.call(error_id: 123)
    #   cascades[:parents]  # Errors this one often follows
    #   cascades[:children] # Errors that often follow this one
    class ErrorCascades
      # The lowest probability the error page shows. Patterns below it are
      # deleted once they are no longer detected (Commands::DeleteCascadePatterns).
      DEFAULT_MIN_PROBABILITY = 0.5

      def self.call(error_id:, min_probability: DEFAULT_MIN_PROBABILITY)
        new(error_id, min_probability: min_probability).find_cascades
      end

      def initialize(error_id, min_probability: DEFAULT_MIN_PROBABILITY)
        @error_id = error_id
        @min_probability = min_probability.to_f
      end

      def find_cascades
        return { parents: [], children: [] } unless defined?(CascadePattern)
        return { parents: [], children: [] } unless CascadePattern.table_exists? && CascadePattern.counts_parents?

        target_error = ErrorLog.find_by(id: @error_id)
        return { parents: [], children: [] } unless target_error

        {
          parents: find_parent_cascades,
          children: find_child_cascades
        }
      end

      private

      # Errors this one followed (this error is the child)
      def find_parent_cascades
        shown(CascadePattern.by_child(@error_id), :parent_error)
      end

      # Errors that followed this one (this error is the parent)
      def find_child_cascades
        shown(CascadePattern.by_parent(@error_id), :child_error)
      end

      # Only patterns this version counted: rc.2's could be over 100%, and
      # fell with every run (hardening-1-0-rc2/REQ-124).
      def shown(patterns, other_error)
        patterns.counted
                .where("cascade_probability >= ?", @min_probability)
                .includes(other_error)
                .order(cascade_probability: :desc)
                .map do |pattern|
          {
            error: pattern.public_send(other_error),
            frequency: pattern.frequency,
            parent_occurrences: pattern.parent_occurrences,
            probability: pattern.cascade_probability,
            avg_delay_seconds: pattern.avg_delay_seconds
          }
        end
      end
    end
  end
end
