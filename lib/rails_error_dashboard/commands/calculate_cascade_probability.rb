# frozen_string_literal: true

module RailsErrorDashboard
  module Commands
    # Command: Calculate and persist cascade probability for a pattern
    # Probability = (times child follows parent) / (total parent occurrences)
    class CalculateCascadeProbability
      # @param parent_occurrences [Integer, nil] the parent's occurrence count
      #   when the caller has already counted it (a batch counts every parent
      #   in one query); nil counts it here
      # @param save [Boolean] false when the caller saves the pattern itself
      def self.call(pattern, parent_occurrences: nil, save: true)
        new(pattern, parent_occurrences: parent_occurrences, save: save).call
      end

      def initialize(pattern, parent_occurrences: nil, save: true)
        @pattern = pattern
        @parent_occurrences = parent_occurrences
        @save = save
      end

      def call
        parent_occurrence_count = @parent_occurrences || @pattern.parent_error.error_occurrences.count
        return if parent_occurrence_count.zero?

        @pattern.cascade_probability = (@pattern.frequency.to_f / parent_occurrence_count).round(3)
        @pattern.save if @save

        @pattern
      end
    end
  end
end
