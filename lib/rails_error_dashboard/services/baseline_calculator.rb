# frozen_string_literal: true

module RailsErrorDashboard
  module Services
    # Calculates baseline statistics for error types
    #
    # This service analyzes historical error data to calculate statistical baselines
    # for different time periods (hourly, daily, weekly). These baselines enable
    # anomaly detection by establishing "normal" error behavior.
    #
    # Statistical methods used:
    # - Mean and Standard Deviation
    # - 95th and 99th Percentiles
    # - Outlier removal (> 3 std devs)
    #
    # @example
    #   BaselineCalculator.calculate_all_baselines
    #   # Calculates baselines for all error types and platforms
    class BaselineCalculator
      # Lookback periods for baseline calculation
      HOURLY_LOOKBACK = 4.weeks
      DAILY_LOOKBACK = 12.weeks
      WEEKLY_LOOKBACK = 1.year

      # Outlier threshold (standard deviations)
      OUTLIER_THRESHOLD = 3

      # How many error types calculate_all_baselines works out at once. Their
      # buckets are in memory together: up to 672 hourly ones for each pair.
      TYPES_PER_SLICE = 50

      def self.calculate_all_baselines
        new.calculate_all_baselines
      end

      def self.calculate_for_error_type(error_type, platform)
        new.calculate_for_error_type(error_type, platform)
      end

      def initialize
        @calculated_count = 0
      end

      # Calculate baselines for all error types and platforms
      # @return [Hash] Summary of calculated baselines
      #
      # A slice of error types at a time, so the buckets and the stored rows of
      # one slice are all that is in memory, however many pairs there are
      # (hardening-1-0-rc2/REQ-109). The statements grow by one round for each
      # TYPES_PER_SLICE types: the stored baselines, then two grouped queries
      # for each of the three periods. They never grow by one for each (error
      # type, platform) pair (hardening-1-0-rc2/REQ-98).
      def calculate_all_baselines
        return { calculated: 0, message: "ErrorBaseline table not available" } unless can_calculate?

        all_periods = periods # one Time.current for every slice
        ErrorLog.distinct.pluck(:error_type).each_slice(TYPES_PER_SLICE) do |error_types|
          only = { error_type: error_types }
          stored = stored_baselines(all_periods, only: only)
          all_periods.each_value { |period| calculate_period(*period, stored: stored, only: only) }
        end

        { calculated: @calculated_count }
      end

      # Calculate baselines for a specific error type and platform
      # @param error_type [String] The error type
      # @param platform [String] The platform
      # @return [Hash] Summary with hourly, daily, weekly baseline info
      def calculate_for_error_type(error_type, platform)
        return {} unless can_calculate?

        only = { error_type: error_type, platform: platform }
        stored = stored_baselines(periods, only: only)
        periods.transform_values { |period| calculate_period(*period, stored: stored, only: only)[only.values] }
      end

      private

      def can_calculate?
        defined?(ErrorBaseline) && ErrorBaseline.table_exists?
      end

      # The events a baseline is built from: occurrences of this error type on
      # this platform (one row per captured event) when the occurrences table
      # exists, else the group rows themselves. Public so the anomaly check
      # counts the current period in exactly the same units.
      #
      # @param application_id [Integer, nil] restrict to one application's
      #   events (the baselines themselves have no application dimension;
      #   the current-period observation must still be scoped, or one app's
      #   spike shows up as an anomaly on another app's dashboard)
      def self.counting_relation(error_type, platform, application_id: nil)
        conditions = { error_type: error_type, platform: platform }
        conditions[:application_id] = application_id if application_id.present?

        if defined?(ErrorOccurrence) && ErrorOccurrence.table_exists?
          ErrorOccurrence.joins(:error_log).where(ErrorLog.table_name => conditions)
        else
          ErrorLog.where(conditions)
        end
      end

      # The event-count buckets of this error type on this platform: events
      # with no occurrence row, shed by storm protection or left by
      # occurrence_retention_days when it deleted their rows (EventCount). A
      # baseline counts them with the occurrence rows (hardening-1-0-rc2/REQ-73),
      # and so does the anomaly check. nil before the table exists.
      def self.bucket_relation(error_type, platform, application_id: nil)
        return nil unless defined?(EventCount) && EventCount.table_exists?

        conditions = { error_type: error_type, platform: platform }
        conditions[:application_id] = application_id if application_id.present?
        EventCount.joins(:error_log).where(ErrorLog.table_name => conditions)
      end

      # The timestamp column of #bucket_relation, qualified for the join. A
      # bucket is 15 minutes wide and starts on a local midnight in every
      # offset in use, so none straddles an hour, a day or a week.
      def self.bucket_column
        "#{EventCount.table_name}.bucket_at"
      end

      # The timestamp column of #counting_relation, qualified for the join.
      def self.time_column
        if defined?(ErrorOccurrence) && ErrorOccurrence.table_exists?
          "#{ErrorOccurrence.table_name}.occurred_at"
        else
          "occurred_at"
        end
      end

      # baseline type => what calculate_period takes: its name, the groupdate
      # period that is one sample, and the lookback's bounds.
      #   hourly: the last 4 weeks, one sample per calendar hour
      #   daily:  the last 12 weeks, one sample per calendar day
      #   weekly: the last year, one sample per calendar week
      def periods
        now = Time.current
        {
          hourly: [ "hourly", :hour, HOURLY_LOOKBACK.ago.beginning_of_hour, now.beginning_of_hour ],
          daily: [ "daily", :day, DAILY_LOOKBACK.ago.beginning_of_day, now.beginning_of_day ],
          weekly: [ "weekly", :week, WEEKLY_LOOKBACK.ago.beginning_of_week, now.beginning_of_week ]
        }
      end

      # The baselines of one type for every pair +only+ covers that has events
      # in the lookback: { [error_type, platform] => ErrorBaseline }.
      #
      # One sample per DATED bucket across the whole lookback, zero buckets
      # included, so the statistics describe "how many events in an hour /
      # day / week" — the unit the anomaly check compares against.
      #
      # The previous implementation grouped four weeks by hour-of-day, which
      # summed 28 days into at most 24 totals (seven noon failures on seven
      # days: mean 7, sample size 1), dropped quiet periods, and embedded a
      # SQLite-only date function so it could not run on PostgreSQL or MySQL
      # at all. Groupdate does the bucketing per adapter.
      #
      # @param only [Hash] the group columns to match: a slice of error types,
      #   or one pair's error type and platform
      def calculate_period(baseline_type, period, period_start, period_end, stored:, only:)
        return {} if period_end <= period_start

        events = events_by_pair(period, period_start, period_end, only)
        return {} if events.empty?

        buckets = lookback_buckets(period, period_start, period_end)
        stored_for_type = stored.fetch(baseline_type, {})

        events.each_with_object({}) do |(pair, events_by_bucket), baselines|
          error_type, platform = pair
          # ErrorBaseline requires a platform. A group stored without one (a
          # row from before the column was always set, or written directly)
          # gets no baseline; raising on it left every later pair without one.
          next if platform.blank?

          counts = buckets.map { |bucket| events_by_bucket.fetch(bucket, 0) }
          next if counts.sum.zero?

          baselines[pair] = Commands::UpsertBaseline.call(
            error_type: error_type, platform: platform, baseline_type: baseline_type,
            period_start: period_start, period_end: period_end,
            stats: calculate_statistics(counts), count: counts.sum, sample_size: counts.size, stored: stored_for_type
          )
          @calculated_count += 1
        end
      end

      # { [error_type, platform] => { bucket => events } } for the buckets that
      # had events: occurrence rows and event-count buckets, summed. Two
      # grouped queries for all the pairs +only+ covers, where each pair ran its
      # own two. The hash holds every one of those pairs' buckets at once, which
      # is why calculate_all_baselines passes a slice of the error types.
      #
      # Only the buckets with events come back (`series: false`); the quiet
      # ones are filled in per pair from lookback_buckets. Asking groupdate to
      # fill them here would hold each of those pairs' whole lookback at once.
      def events_by_pair(period, period_start, period_end, only)
        logs = ErrorLog.table_name
        pair_columns = [ "#{logs}.error_type", "#{logs}.platform" ]
        options = groupdate_options(period, period_start, period_end).merge(series: false)
        events = Hash.new { |by_pair, pair| by_pair[pair] = Hash.new(0) }

        occurrence_rows(only).group(*pair_columns).group_by_period(period, self.class.time_column, **options).count
                             .each { |(error_type, platform, bucket), rows| events[[ error_type, platform ]][bucket] += rows }
        if event_counts_available?
          scoped(EventCount.joins(:error_log), only)
            .group(*pair_columns).group_by_period(period, self.class.bucket_column, **options).sum(:count)
            .each { |(error_type, platform, bucket), shed| events[[ error_type, platform ]][bucket] += shed.to_i }
        end
        events
      end

      # Every bucket of the lookback, keyed as groupdate keys them: the
      # samples of a baseline, the quiet ones included. Built by groupdate
      # from the same options as the counts, so the two always agree on where
      # an hour, a day or a week starts; it runs no query for this.
      def lookback_buckets(period, period_start, period_end)
        ErrorLog.none.group_by_period(period, :occurred_at, **groupdate_options(period, period_start, period_end)).count.keys
      end

      # Week boundaries and time zone are passed explicitly so the buckets
      # line up with the Rails `beginning_of_week` / `Time.current` calls the
      # period bounds and the anomaly check use. Groupdate's own default week
      # starts on Sunday; Rails' starts on Monday, and with the two disagreeing
      # a Sunday event and a Monday event landed in one bucket instead of two.
      def groupdate_options(period, period_start, period_end)
        options = { range: period_start...period_end, time_zone: Time.zone }
        options[:week_start] = Date.beginning_of_week if period == :week # groupdate rejects it for other periods
        options
      end

      # The baselines already stored for these periods, read in one query for
      # the three types and every pair +only+ covers:
      # { baseline_type => { [error_type, platform] => ErrorBaseline } }.
      def stored_baselines(periods, only:)
        rows = periods.each_value.map do |baseline_type, _period, period_start, _period_end|
          ErrorBaseline.where(baseline_type: baseline_type, period_start: period_start)
        end.reduce(:or).where(only)

        rows.each_with_object({}) do |baseline, by_type|
          (by_type[baseline.baseline_type] ||= {})[[ baseline.error_type, baseline.platform ]] = baseline
        end
      end

      # The single-pair, single-period entry points, and one pair's samples.
      def calculate_hourly_baseline(error_type, platform)
        calculate_one(:hourly, error_type, platform)
      end

      def calculate_daily_baseline(error_type, platform)
        calculate_one(:daily, error_type, platform)
      end

      def calculate_weekly_baseline(error_type, platform)
        calculate_one(:weekly, error_type, platform)
      end

      def calculate_one(kind, error_type, platform)
        only = { error_type: error_type, platform: platform }
        one = periods.slice(kind)
        calculate_period(*one.fetch(kind), stored: stored_baselines(one, only: only), only: only)[only.values]
      end

      # @return [Array<Integer>] one count per bucket in [period_start, period_end)
      def bucket_counts(error_type, platform, period, period_start, period_end)
        only = { error_type: error_type, platform: platform }
        events = events_by_pair(period, period_start, period_end, only).fetch(only.values, {})
        lookback_buckets(period, period_start, period_end).map { |bucket| events.fetch(bucket, 0) }
      end

      # The events counting_relation counts, for the pairs +only+ covers.
      def occurrence_rows(only)
        if defined?(ErrorOccurrence) && ErrorOccurrence.table_exists?
          scoped(ErrorOccurrence.joins(:error_log), only)
        else
          scoped(ErrorLog.all, only)
        end
      end

      def scoped(relation, only)
        relation.where(ErrorLog.table_name => only)
      end

      # EventCount answers table_exists? from the database every time, so it
      # is asked once for a run, not once for every pair and period.
      def event_counts_available?
        return @event_counts_available if defined?(@event_counts_available)

        @event_counts_available = defined?(EventCount) && EventCount.table_exists?
      end

      # === Pure algorithm methods (no database access) ===
      # These can be called directly as class methods for testability

      # Calculate statistical metrics from an array of counts
      # Removes outliers (> 3 std devs from mean)
      # @param counts [Array<Integer>] Array of error counts
      # @return [Hash] Statistics hash with :mean, :std_dev, :percentile_95, :percentile_99
      def calculate_statistics(counts)
        self.class.calculate_statistics(counts)
      end

      # Class-level pure algorithm: calculate statistics from counts
      def self.calculate_statistics(counts)
        return default_stats if counts.empty?

        # Remove outliers (a storm hour must not become the baseline) — but
        # never the whole signal: for a rare error most zero-filled buckets
        # are 0, the few 1s sit many sigmas out, and trimming them would
        # leave a baseline that says the error never happens.
        clean_counts = remove_outliers(counts)
        clean_counts = counts if clean_counts.empty? || (clean_counts.sum.zero? && counts.sum.positive?)

        mean = clean_counts.sum.to_f / clean_counts.size
        variance = clean_counts.map { |c| (c - mean)**2 }.sum / clean_counts.size
        std_dev = Math.sqrt(variance)

        sorted = clean_counts.sort
        percentile_95 = percentile(sorted, 95)
        percentile_99 = percentile(sorted, 99)

        {
          mean: mean.round(2),
          std_dev: std_dev.round(2),
          percentile_95: percentile_95.round(2),
          percentile_99: percentile_99.round(2)
        }
      end

      # Remove outliers from counts (values > 3 std devs from mean)
      # @param counts [Array<Integer>] Raw counts
      # @return [Array<Integer>] Counts with outliers removed
      def self.remove_outliers(counts)
        return counts if counts.size < 3

        mean = counts.sum.to_f / counts.size
        variance = counts.map { |c| (c - mean)**2 }.sum / counts.size
        std_dev = Math.sqrt(variance)

        # Remove values more than OUTLIER_THRESHOLD std devs from mean
        counts.select { |c| (c - mean).abs <= (OUTLIER_THRESHOLD * std_dev) }
      end

      # Calculate percentile value using linear interpolation
      # @param sorted_array [Array] Sorted array of numbers
      # @param pct [Integer] Percentile to calculate (0-100)
      # @return [Float] Percentile value
      def self.percentile(sorted_array, pct)
        return 0 if sorted_array.empty?
        return sorted_array.first if sorted_array.size == 1

        rank = (pct / 100.0) * (sorted_array.size - 1)
        lower_index = rank.floor
        upper_index = rank.ceil

        if lower_index == upper_index
          sorted_array[lower_index].to_f
        else
          # Linear interpolation
          lower_value = sorted_array[lower_index]
          upper_value = sorted_array[upper_index]
          fraction = rank - lower_index
          lower_value + (upper_value - lower_value) * fraction
        end
      end

      # Default statistics for empty datasets
      # @return [Hash] Zero-valued statistics hash
      def self.default_stats
        {
          mean: 0.0,
          std_dev: 0.0,
          percentile_95: 0.0,
          percentile_99: 0.0
        }
      end
    end
  end
end
