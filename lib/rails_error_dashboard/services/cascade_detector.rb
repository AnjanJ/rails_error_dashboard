# frozen_string_literal: true

module RailsErrorDashboard
  module Services
    # Detects cascade patterns by analyzing error occurrences
    #
    # Runs periodically to find errors that consistently follow other errors,
    # indicating a causal relationship.
    class CascadeDetector
      # Time window to look for cascades (errors within this window may be related)
      DETECTION_WINDOW = 60.seconds

      # Minimum times a pattern must occur to be considered a cascade
      MIN_CASCADE_FREQUENCY = 3

      # Minimum probability threshold (% of time parent leads to child)
      MIN_CASCADE_PROBABILITY = 0.7

      # How much of the lookback is read at a time. The rows of one slice, and
      # of the DETECTION_WINDOW after it, are all that is in memory, however
      # long the lookback (hardening-1-0-rc2/REQ-115).
      READ_SLICE = 1.hour

      MICROSECONDS = 1_000_000.0

      def self.call(lookback_hours: 24)
        new(lookback_hours: lookback_hours).detect_cascades
      end

      def initialize(lookback_hours: 24)
        @lookback_hours = lookback_hours
        @detected_count = 0
      end

      def detect_cascades
        return { detected: 0, updated: 0 } unless can_detect?

        counts, delays = tally_pairs

        # Filter and persist cascade patterns via Command, a chunk of pairs at a
        # time: what the command reads is read once for the chunk, not once for
        # each pair.
        updated_count = 0
        frequent = counts.select { |_pair, count| count >= MIN_CASCADE_FREQUENCY }
        return { detected: 0, updated: 0 } if frequent.empty?

        batch = Commands::UpsertCascadePattern::Batch.new(frequent.keys)
        # By pair, so that a chunk has few parents, and reads few patterns of
        # pairs that aren't in it.
        frequent.sort.each_slice(Commands::UpsertCascadePattern::Batch::CHUNK_SIZE) do |chunk|
          detections = chunk.map do |pair, count|
            { parent_error_id: pair.first, child_error_id: pair.last, frequency: count,
              avg_delay_seconds: delays[pair] / (count * MICROSECONDS) }
          end

          created, updated = batch.store(detections).partition { |result| result[:created] }
          @detected_count += created.size
          updated_count += updated.size
        end

        { detected: @detected_count, updated: updated_count }
      end

      private

      # How often each [parent_id, child_id] was seen, and its delays added up,
      # in microseconds. Two numbers a pair: a list of the delays grew with
      # every repetition, by several hundred for one parent in a busy minute.
      # The database keeps microseconds, so the whole-number total is exact.
      #
      # @return [Array(Hash, Hash)] pair => count, pair => total delay
      def tally_pairs
        counts = Hash.new(0)
        delays = Hash.new(0)

        each_slice do |rows, slice_end|
          # Two-pointer sweep: the rows are time-sorted, so each parent looks
          # only at the ones after it, up to the end of its detection window.
          rows.each_with_index do |(parent_id, parent_time), i|
            # The rest is the overlap: children for this slice's parents, and
            # parents of the next slice, which counts them.
            break if slice_end && parent_time >= slice_end

            window_end = parent_time + DETECTION_WINDOW
            j = i + 1
            while j < rows.length
              child_id, child_time = rows[j]
              break if child_time > window_end

              # Strictly after: two occurrences with identical timestamps
              # don't form a cascade pair.
              if child_id != parent_id && child_time > parent_time
                pair = [ parent_id, child_id ]
                counts[pair] += 1
                delays[pair] += ((child_time - parent_time) * MICROSECONDS).round
              end
              j += 1
            end
          end
        end

        [ counts, delays ]
      end

      # Yields the lookback's occurrences a READ_SLICE at a time, oldest first,
      # each slice with the DETECTION_WINDOW after it, and the time the slice
      # ends. The last slice has no end (nil): it takes whatever is dated after
      # now too. Plucked, not loaded: an occurrence is an id and a time here.
      def each_slice
        # Whole microseconds, as the database compares them. A slice's end with
        # nanoseconds would put a parent on that microsecond in both slices.
        now = Time.current.floor(6)
        slice_start = now - @lookback_hours.hours

        while slice_start
          slice_end = slice_start + READ_SLICE
          slice_end = nil if slice_end >= now

          rows = ErrorOccurrence.where("occurred_at >= ?", slice_start)
          rows = rows.where("occurred_at < ?", slice_end + DETECTION_WINDOW) if slice_end
          # Uncached: a job runs with the query cache on, which would keep every
          # slice's rows until the job ends.
          yield ErrorOccurrence.uncached { rows.order(:occurred_at).pluck(:error_log_id, :occurred_at) }, slice_end

          slice_start = slice_end
        end
      end

      def can_detect?
        defined?(CascadePattern) && CascadePattern.table_exists? &&
        defined?(ErrorOccurrence) && ErrorOccurrence.table_exists?
      end
    end
  end
end
