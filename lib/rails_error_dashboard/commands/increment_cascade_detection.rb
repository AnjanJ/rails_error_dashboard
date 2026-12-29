# frozen_string_literal: true

module RailsErrorDashboard
  module Commands
    # Command: Update a cascade pattern's stats when a new detection occurs
    # This is a write operation that increments frequency, recalculates average delay,
    # and updates last_detected_at timestamp.
    class IncrementCascadeDetection
      # @param save [Boolean] false when the caller saves the pattern itself,
      #   with other changes, in one statement
      def self.call(pattern, delay_seconds, save: true)
        new(pattern, delay_seconds, save: save).call
      end

      def initialize(pattern, delay_seconds, save: true)
        @pattern = pattern
        @delay_seconds = delay_seconds
        @save = save
      end

      def call
        @pattern.frequency += 1

        # Update average delay using incremental formula
        if @pattern.avg_delay_seconds.present?
          @pattern.avg_delay_seconds = ((@pattern.avg_delay_seconds * (@pattern.frequency - 1)) + @delay_seconds) / @pattern.frequency
        else
          @pattern.avg_delay_seconds = @delay_seconds
        end

        @pattern.last_detected_at = Time.current
        @pattern.save if @save

        @pattern
      end
    end
  end
end
