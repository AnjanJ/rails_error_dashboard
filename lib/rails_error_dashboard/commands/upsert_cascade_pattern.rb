# frozen_string_literal: true

module RailsErrorDashboard
  module Commands
    # Command: Create or update a cascade pattern from detection results
    #
    # This consolidates all cascade pattern writes: find_or_initialize,
    # set frequency/delay, save, and calculate probability.
    # CascadeDetector (the service) handles pure detection logic and
    # delegates all persistence to this command.
    class UpsertCascadePattern
      # What a caller that upserts many pairs reads once for all of them: the
      # stored patterns, the errors a pattern belongs to, and how often each
      # parent occurred. A detection run used to read each of these again for
      # every pair it found: the pattern, the two errors that validate a new
      # one, and the parent's occurrence count (hardening-1-0-rc2/REQ-98).
      class Batch
        attr_reader :patterns, :errors, :parent_occurrences

        # @param pairs [Array<Array(Integer, Integer)>] [parent_error_id, child_error_id]
        def initialize(pairs)
          parent_ids = pairs.map(&:first).uniq
          child_ids = pairs.map(&:last).uniq

          # The two lists also match a parent with another pair's child;
          # keyed by the pair, those are never looked up.
          @patterns = CascadePattern.where(parent_error_id: parent_ids, child_error_id: child_ids)
                                    .index_by { |pattern| [ pattern.parent_error_id, pattern.child_error_id ] }
          # Ids only: all a pattern needs of its errors is that they exist.
          @errors = ErrorLog.where(id: parent_ids | child_ids).select(:id).index_by(&:id)
          @parent_occurrences = ErrorOccurrence.where(error_log_id: parent_ids).group(:error_log_id).count
        end
      end

      # @param batch [Batch, nil] what the caller read for all its pairs; nil
      #   reads this pair's on its own
      def self.call(parent_error_id:, child_error_id:, frequency:, avg_delay_seconds:, batch: nil)
        new(parent_error_id: parent_error_id, child_error_id: child_error_id,
            frequency: frequency, avg_delay_seconds: avg_delay_seconds, batch: batch).call
      end

      def initialize(parent_error_id:, child_error_id:, frequency:, avg_delay_seconds:, batch: nil)
        @parent_error_id = parent_error_id
        @child_error_id = child_error_id
        @frequency = frequency
        @avg_delay_seconds = avg_delay_seconds
        @batch = batch
      end

      def call
        return call_in_batch if @batch

        pattern = CascadePattern.find_or_initialize_by(
          parent_error_id: @parent_error_id,
          child_error_id: @child_error_id
        )

        is_new = pattern.new_record?

        if is_new
          pattern.frequency = @frequency
          pattern.avg_delay_seconds = @avg_delay_seconds
          pattern.last_detected_at = Time.current
          pattern.save
        else
          IncrementCascadeDetection.call(pattern, @avg_delay_seconds)
        end

        CalculateCascadeProbability.call(pattern)

        { pattern: pattern, created: is_new }
      end

      private

      # The same figures from what the batch read, saved in one statement:
      # the detection and the probability were two.
      def call_in_batch
        pattern = @batch.patterns[[ @parent_error_id, @child_error_id ]] ||
                  CascadePattern.new(parent_error_id: @parent_error_id, child_error_id: @child_error_id)
        # The errors the batch read, so validating the pattern loads neither.
        pattern.parent_error = @batch.errors[@parent_error_id]
        pattern.child_error = @batch.errors[@child_error_id]

        is_new = pattern.new_record?

        if is_new
          pattern.frequency = @frequency
          pattern.avg_delay_seconds = @avg_delay_seconds
          pattern.last_detected_at = Time.current
        else
          IncrementCascadeDetection.call(pattern, @avg_delay_seconds, save: false)
        end

        CalculateCascadeProbability.call(pattern, parent_occurrences: @batch.parent_occurrences[@parent_error_id].to_i,
                                                  save: false)
        pattern.save

        { pattern: pattern, created: is_new }
      end
    end
  end
end
