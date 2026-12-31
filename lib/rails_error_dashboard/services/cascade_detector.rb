# frozen_string_literal: true

module RailsErrorDashboard
  module Services
    # Detects cascade patterns by analyzing error occurrences
    #
    # Runs periodically to find errors that often follow other errors. For each
    # pair it counts how many times the parent happened, and how many of those
    # times the child followed: the pattern's probability is the second as a
    # share of the first (hardening-1-0-rc2/REQ-124).
    #
    # Every pattern records how far it is counted, so a run counts each of its
    # parent's occurrences once, however the runs' windows overlap and wherever
    # an earlier run stopped.
    class CascadeDetector
      # Time window to look for cascades (errors within this window may be related)
      DETECTION_WINDOW = 60.seconds

      # Minimum times a pattern must occur to be considered a cascade
      MIN_CASCADE_FREQUENCY = 3

      # Minimum probability threshold (share of the parent's occurrences the child followed)
      MIN_CASCADE_PROBABILITY = 0.7

      # How old a parent's occurrence is before it is judged: its child has had
      # the DETECTION_WINDOW to happen, and the rest for a queue to store it.
      SETTLE_TIME = 5.minutes

      # How many standard deviations above what chance would give a new pair's
      # count has to be. Fewer let coincidences in by the hundred.
      CHANCE_DEVIATIONS = 5

      # How much of the lookback is read at a time. The rows of one slice, and
      # of the DETECTION_WINDOW after it, are all that is in memory, however
      # long the lookback (hardening-1-0-rc2/REQ-115).
      READ_SLICE = 1.hour

      MICROSECONDS = 1_000_000

      NOT_MIGRATED = "the cascade patterns table has no counted_until column yet: run bin/rails " \
                     "generate rails_error_dashboard:install, then bin/rails db:migrate"

      def self.call(lookback_hours: 24)
        new(lookback_hours: lookback_hours).detect_cascades
      end

      def initialize(lookback_hours: 24)
        @lookback = lookback_hours.hours
      end

      # @return [Hash] { detected:, updated: }, the patterns stored for the
      #   first time and the known ones counted further, with skipped: and the
      #   reason when it could not run
      def detect_cascades
        return { detected: 0, updated: 0 } unless can_detect?

        unless CascadePattern.counts_parents?
          RailsErrorDashboard::Logger.error("Cascade detection skipped: #{NOT_MIGRATED}")
          return { detected: 0, updated: 0, skipped: NOT_MIGRATED }
        end

        @judged_until = Time.current - SETTLE_TIME
        @judged_from = @judged_until - @lookback
        read_known_patterns
        tally_occurrences
        stored = store_patterns
        delete_hidden_patterns
        stored
      end

      private

      # The patterns this stores are bounded here too, since the gem schedules
      # neither this job nor retention (hardening-1-0-rc2/REQ-114). A failure
      # is logged, not raised: what was detected is stored by now, and the next
      # run deletes them.
      def delete_hidden_patterns
        Commands::DeleteCascadePatterns.hidden
      rescue => e
        RailsErrorDashboard::Logger.error("Deleting hidden cascade patterns failed: #{e.class} - #{e.message}")
      end

      # How far each known pattern is counted: parent => child => that time, as
      # stored. A pattern without one was written by rc.2 and is not known: it
      # is started again when its pair is found.
      def read_known_patterns
        @counted_until = Hash.new { |hash, parent_id| hash[parent_id] = {} }
        CascadePattern.counted.pluck(:parent_error_id, :child_error_id, :counted_until).each do |parent_id, child_id, time|
          @counted_until[parent_id][child_id] = time
        end
      end

      # Counts, in one pass over the lookback:
      #   @happened  id => its occurrences
      #   @since     parent => time => its occurrences from then on, for the
      #              times its known patterns are counted until
      #   @followed  parent => child => [ the parent's occurrences the child
      #              followed, the delays to the first child added up ]
      # For a known pair @followed starts where the pattern's count stopped.
      # Two numbers a pair, in whole microseconds: the times compare and add up
      # exactly, and faster than as times.
      def tally_occurrences
        @happened = Hash.new(0)
        @since = Hash.new { |hash, parent_id| hash[parent_id] = Hash.new(0) }
        @followed = Hash.new { |hash, parent_id| hash[parent_id] = {} }
        starts = @counted_until.transform_values { |children| children.transform_values { |time| microseconds(time) } }
        distinct_starts = starts.transform_values { |children| children.values.uniq }
        window = DETECTION_WINDOW.to_i * MICROSECONDS

        each_slice do |rows, slice_end|
          ids = rows.map(&:first)
          times = rows.map { |_id, time| microseconds(time) }
          last = microseconds(slice_end)
          # The parent that last counted each child, so that it counts it once.
          counted_by = {}

          # Two-pointer sweep: the rows are time-sorted, so each parent looks
          # only at the ones after it, up to the end of its detection window.
          ids.each_with_index do |parent_id, i|
            parent_time = times[i]
            # The rest is the overlap: children for this slice's parents, and
            # parents of the next slice, which counts them.
            break if parent_time >= last

            @happened[parent_id] += 1
            distinct_starts[parent_id]&.each { |start| @since[parent_id][start] += 1 if parent_time >= start }
            known = starts[parent_id]
            followed = @followed[parent_id]
            window_end = parent_time + window

            j = i + 1
            while (child_time = times[j]) && child_time <= window_end
              child_id = ids[j]
              j += 1
              # Strictly after: two occurrences with identical timestamps
              # don't form a cascade pair.
              next if child_id == parent_id || child_time == parent_time || counted_by[child_id] == i

              counted_by[child_id] = i
              start = known && known[child_id]
              next if start && parent_time < start

              pair = (followed[child_id] ||= [ 0, 0 ])
              pair[0] += 1
              pair[1] += child_time - parent_time
            end
          end
        end
      end

      # Yields the window's occurrences a READ_SLICE at a time, oldest first,
      # each slice with the DETECTION_WINDOW after it, and the time the slice
      # ends. Plucked, not loaded: an occurrence is an id and a time here.
      def each_slice
        slice_start = @judged_from

        while slice_start < @judged_until
          slice_end = [ slice_start + READ_SLICE, @judged_until ].min
          # To the end of the window of a parent on the slice's last microsecond.
          rows = ErrorOccurrence.where("occurred_at >= ? AND occurred_at < ?", slice_start, slice_end + DETECTION_WINDOW)
          # Uncached: a job runs with the query cache on, which would keep every
          # slice's rows until the job ends.
          yield ErrorOccurrence.uncached { rows.order(:occurred_at).pluck(:error_log_id, :occurred_at) }, slice_end

          slice_start = slice_end
        end
      end

      # A chunk of patterns at a time: the command holds the groups of a chunk
      # locked while it stores it.
      def store_patterns
        stored = { detected: 0, updated: 0 }
        # By pair, so that a chunk has few parents, and reads few patterns of
        # pairs that aren't in it.
        (known_tallies + new_tallies).sort_by { |tally| tally.values_at(:parent_error_id, :child_error_id) }
                                     .each_slice(Commands::UpsertCascadePattern::CHUNK_SIZE) do |chunk|
          result = Commands::UpsertCascadePattern.call(chunk, counted_until: @judged_until)
          stored[:detected] += result[:created]
          stored[:updated] += result[:updated]
        end
        stored
      end

      # Every known pattern whose parent happened since it was last counted,
      # whether or not the child followed.
      def known_tallies
        @since.flat_map do |parent_id, since|
          @counted_until[parent_id].filter_map do |child_id, time|
            happened = since[microseconds(time)]
            tally(parent_id, child_id, happened, counted_from: time) if happened.positive?
          end
        end
      end

      def new_tallies
        @followed.flat_map do |parent_id, children|
          known = @counted_until.fetch(parent_id, {})
          children.filter_map do |child_id, (frequency, _delay)|
            next if known.key?(child_id) || frequency < MIN_CASCADE_FREQUENCY
            next unless beyond_chance?(frequency, @happened[parent_id], @happened[child_id])

            tally(parent_id, child_id, @happened[parent_id], counted_from: nil)
          end
        end
      end

      def tally(parent_id, child_id, happened, counted_from:)
        frequency, delay = @followed.fetch(parent_id, {}).fetch(child_id, [ 0, 0 ])
        { parent_error_id: parent_id, child_error_id: child_id, frequency: frequency, parent_occurrences: happened,
          total_delay_seconds: delay / MICROSECONDS.to_f, counted_from: counted_from }
      end

      # Whether the child followed the parent more often than it would by
      # happening as often as it does, at any time. An error that happens every
      # few seconds follows everything: of the pairs of one hour of unrelated
      # errors, nearly all had a probability over 50%
      # (hardening-1-0-rc2/REQ-131).
      #
      # q is the chance that it falls in one parent's window, so N parents would
      # see it N * q times, give or take the binomial's standard deviation.
      def beyond_chance?(frequency, parent_occurrences, child_occurrences)
        q = 1 - Math.exp(-child_occurrences * DETECTION_WINDOW.to_f / @lookback.to_f)
        expected = parent_occurrences * q
        frequency > expected + CHANCE_DEVIATIONS * Math.sqrt(expected * (1 - q))
      end

      # Any nanoseconds are cut off, as they are where the database is given a
      # time: a slice's end means the same to the query and to the sweep.
      def microseconds(time)
        time.to_i * MICROSECONDS + time.usec
      end

      def can_detect?
        defined?(CascadePattern) && CascadePattern.table_exists? &&
        defined?(ErrorOccurrence) && ErrorOccurrence.table_exists?
      end
    end
  end
end
