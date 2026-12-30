# frozen_string_literal: true

module RailsErrorDashboard
  module Commands
    # Command: Create or update a cascade pattern from detection results
    #
    # This consolidates all cascade pattern writes: a new pattern's frequency
    # and delay, or a known one's increment, and the probability.
    # CascadeDetector (the service) handles pure detection logic and
    # delegates all persistence to this command.
    class UpsertCascadePattern
      # Stores many pairs, a chunk to a transaction, reading what they need
      # once for all of a chunk's: a detection run used to read the pattern, its
      # two errors and the parent's occurrence count again for every pair it
      # found (hardening-1-0-rc2/REQ-98).
      class Batch
        # Pairs to a transaction. A chunk's groups stay locked until it
        # commits, about 17 ms on PostgreSQL, and a capture of one of them waits
        # for that. A larger chunk holds them longer and is no faster.
        CHUNK_SIZE = 25

        # @param pairs [Array<Array(Integer, Integer)>] [parent_error_id, child_error_id]
        def initialize(pairs)
          @parent_occurrences = ErrorOccurrence.where(error_log_id: pairs.map(&:first).uniq).group(:error_log_id).count
        end

        # Stores up to CHUNK_SIZE pairs. Their groups are locked by id first:
        # storing a pattern has the database lock its parent and its child, in
        # that order, and a delete of the two deadlocked with it
        # (hardening-1-0-rc2/REQ-110). Under the lock no group can go, and no
        # other run can store or count the same pair.
        #
        # @param detections [Array<Hash>] .call's arguments for each pair
        # @return [Array<Hash>] .call's result for each pair stored. A pair with
        #   a group that has been deleted is left out.
        def store(detections)
          parent_ids = detections.map { |detected| detected[:parent_error_id] }.uniq
          child_ids = detections.map { |detected| detected[:child_error_id] }.uniq

          ErrorLog.transaction do
            # Ids only: all a pattern needs of its errors is that they exist.
            errors = ErrorLog.where(id: parent_ids | child_ids).lock_by_id.select(:id).index_by(&:id)
            # The two lists also match a parent with another pair's child;
            # keyed by the pair, those are never looked up.
            known = CascadePattern.where(parent_error_id: parent_ids, child_error_id: child_ids)
                                  .index_by { |pattern| [ pattern.parent_error_id, pattern.child_error_id ] }

            patterns = detections.filter_map do |detected|
              parent, child = errors.values_at(detected[:parent_error_id], detected[:child_error_id])
              next unless parent && child

              pattern = known[[ parent.id, child.id ]] || CascadePattern.new
              # The errors just read, so validating the pattern loads neither.
              pattern.parent_error = parent
              pattern.child_error = child
              [ pattern, detected ]
            end
            # Known patterns by id, the order a delete of their groups locks them in.
            patterns.sort_by { |pattern, _detected| pattern.id || Float::INFINITY }
                    .map { |pattern, detected| save(pattern, detected) }
          end
        end

        private

        # In one statement: the detection and the probability were two.
        def save(pattern, detected)
          is_new = pattern.new_record?

          if is_new
            pattern.frequency = detected[:frequency]
            pattern.avg_delay_seconds = detected[:avg_delay_seconds]
            pattern.last_detected_at = Time.current
          else
            IncrementCascadeDetection.call(pattern, detected[:avg_delay_seconds], save: false)
          end

          CalculateCascadeProbability.call(pattern, parent_occurrences: @parent_occurrences[pattern.parent_error_id].to_i,
                                                    save: false)
          pattern.save

          { pattern: pattern, created: is_new }
        end
      end

      # Stores one pair.
      #
      # @return [Hash] { pattern:, created: }; no pattern when one of the
      #   errors has been deleted
      def self.call(parent_error_id:, child_error_id:, frequency:, avg_delay_seconds:)
        detected = { parent_error_id: parent_error_id, child_error_id: child_error_id,
                     frequency: frequency, avg_delay_seconds: avg_delay_seconds }

        Batch.new([ [ parent_error_id, child_error_id ] ]).store([ detected ]).first || { pattern: nil, created: false }
      end
    end
  end
end
