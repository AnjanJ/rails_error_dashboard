# frozen_string_literal: true

module RailsErrorDashboard
  module Commands
    # Command: Create or update cascade patterns from detection results
    #
    # This is the only writer of cascade patterns. CascadeDetector (the service)
    # counts, and delegates all persistence to this command, which adds a run's
    # counts to what is stored: a pattern's frequency, the parent occurrences it
    # is a share of, the probability, and how far all three are counted go in
    # one write, so no failure can leave them apart (hardening-1-0-rc2/REQ-124).
    class UpsertCascadePattern
      # Patterns to a transaction. A chunk's groups stay locked until it
      # commits, and a capture of one of them waits for that. A larger chunk
      # holds them longer and is no faster.
      CHUNK_SIZE = 25

      # Stores up to CHUNK_SIZE patterns.
      #
      # @param tallies [Array<Hash>] what a run counted of each pair:
      #   parent_error_id:, child_error_id:,
      #   parent_occurrences: the parent's occurrences it judged,
      #   frequency: those the child followed,
      #   total_delay_seconds: their delays added up,
      #   counted_from: the pattern's counted_until when the run read it, nil
      #   for a pair that had none
      # @param counted_until [Time] the end of the run's window
      # @return [Hash] { created:, updated: }. A pair is in neither when one of
      #   its errors has been deleted, or when its pattern is no longer the one
      #   the run read.
      def self.call(tallies, counted_until:)
        new(tallies, counted_until).call
      end

      def initialize(tallies, counted_until)
        @tallies = tallies
        @counted_until = counted_until
      end

      def call
        parent_ids = @tallies.map { |tally| tally[:parent_error_id] }.uniq
        child_ids = @tallies.map { |tally| tally[:child_error_id] }.uniq

        ErrorLog.write_transaction do
          # The groups by id first: storing a pattern has the database lock its
          # parent and its child, in that order, and a delete of the two
          # deadlocked with it (hardening-1-0-rc2/REQ-110). Under the lock no
          # group can go, and no other run can store the same pair.
          groups = ErrorLog.where(id: parent_ids | child_ids).lock_by_id.pluck(:id).to_set
          # The two lists also match a parent with another pair's child; keyed
          # by the pair, those are never looked up.
          stored = CascadePattern.where(parent_error_id: parent_ids, child_error_id: child_ids)
                                 .index_by { |pattern| [ pattern.parent_error_id, pattern.child_error_id ] }

          counted = @tallies.filter_map do |tally|
            pair = tally.values_at(:parent_error_id, :child_error_id)
            next unless groups.superset?(pair.to_set)

            pattern = stored[pair]
            # Counted by another run since this one read it, or deleted: what
            # this run counted is no longer what is missing. The next run
            # counts the rest.
            next unless pattern&.counted_until == tally[:counted_from]

            [ pattern, tally ]
          end
          write(counted)

          created = counted.count { |_pattern, tally| tally[:counted_from].nil? }
          { created: created, updated: counted.size - created }
        end
      end

      private

      def write(counted)
        return if counted.empty?

        # Known patterns by id, the order a delete of their groups locks them in.
        rows = counted.sort_by { |pattern, _tally| pattern&.id || Float::INFINITY }
                      .map { |pattern, tally| row(pattern, tally) }
        CascadePattern.upsert_all(rows, returning: false, **conflict_target)
      end

      def row(pattern, tally)
        # A pattern rc.2 wrote starts again: its figures are of another kind.
        pattern = nil if tally[:counted_from].nil?
        frequency = pattern&.frequency.to_i + tally[:frequency]
        parent_occurrences = pattern&.parent_occurrences.to_i + tally[:parent_occurrences]
        total_delay = pattern ? pattern.avg_delay_seconds.to_f * pattern.frequency : 0.0

        {
          parent_error_id: tally[:parent_error_id], child_error_id: tally[:child_error_id],
          frequency: frequency, parent_occurrences: parent_occurrences,
          # Not rounded: 0.4996 is under the 0.5 the error page shows from.
          cascade_probability: frequency.to_f / parent_occurrences,
          avg_delay_seconds: (total_delay + tally[:total_delay_seconds]) / frequency,
          counted_until: @counted_until,
          # When the child last followed, not when the parent last happened.
          last_detected_at: tally[:frequency].positive? ? Time.current : pattern.last_detected_at
        }
      end

      # MySQL takes the unique index a row conflicts with, and no other.
      def conflict_target
        return {} if CascadePattern.connection.adapter_name.match?(/mysql|trilogy/i)

        { unique_by: %i[parent_error_id child_error_id] }
      end
    end
  end
end
