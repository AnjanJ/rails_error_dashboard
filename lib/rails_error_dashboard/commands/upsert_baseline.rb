# frozen_string_literal: true

module RailsErrorDashboard
  module Commands
    # Command: Create or update an error baseline record
    #
    # Handles the persistence of baseline statistics calculated by
    # Services::BaselineCalculator. The calculator handles querying
    # and pure statistics; this command handles all writes.
    class UpsertBaseline
      # @param stored [Hash, nil] the baselines the caller has already read for
      #   this baseline_type and period_start, keyed [error_type, platform].
      #   A caller that writes one baseline for every pair reads them all in
      #   one query and hands them over; without it each call looked its own
      #   row up (hardening-1-0-rc2/REQ-98). nil: look the row up here.
      def self.call(error_type:, platform:, baseline_type:, period_start:, period_end:, stats:, count:, sample_size:,
                    stored: nil)
        new(
          error_type: error_type, platform: platform, baseline_type: baseline_type,
          period_start: period_start, period_end: period_end,
          stats: stats, count: count, sample_size: sample_size, stored: stored
        ).call
      end

      def initialize(error_type:, platform:, baseline_type:, period_start:, period_end:, stats:, count:, sample_size:,
                     stored: nil)
        @stored = stored
        @error_type = error_type
        @platform = platform
        @baseline_type = baseline_type
        @period_start = period_start
        @period_end = period_end
        @stats = stats
        @count = count
        @sample_size = sample_size
      end

      def call
        identity = {
          error_type: @error_type,
          platform: @platform,
          baseline_type: @baseline_type,
          period_start: @period_start
        }
        baseline = if @stored
          @stored[[ @error_type, @platform ]] || ErrorBaseline.new(identity)
        else
          ErrorBaseline.find_or_initialize_by(identity)
        end

        ErrorBaseline.write_transaction do
          baseline.update!(
            period_end: @period_end,
            count: @count,
            mean: @stats[:mean],
            std_dev: @stats[:std_dev],
            percentile_95: @stats[:percentile_95],
            percentile_99: @stats[:percentile_99],
            sample_size: @sample_size
          )
        end

        baseline
      end
    end
  end
end
