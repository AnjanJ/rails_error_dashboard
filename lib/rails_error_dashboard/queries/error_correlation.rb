# frozen_string_literal: true

module RailsErrorDashboard
  module Queries
    # Query object for error correlation analysis
    #
    # Provides analytics for correlating errors with:
    # - Releases (app_version, git_sha)
    # - Users (affected users, multi-error users)
    # - Time patterns (hour-of-day correlation)
    #
    # @example
    #   correlation = ErrorCorrelation.new(days: 30)
    #   correlation.errors_by_version
    #   # => { "1.0.0" => { count: 100, error_types: 15, critical_count: 5 } }
    class ErrorCorrelation
      attr_reader :days, :application_id

      # @param days [Integer] Number of days to analyze (default: 30)
      # @param application_id [Integer, nil] Optional application ID to filter by
      def initialize(days: 30, application_id: nil)
        @days = days
        @application_id = application_id
        @start_date = days.days.ago
      end

      # Get error statistics grouped by app version
      # @return [Hash] Version => { count, error_types, critical_count, platforms }
      #
      # Five grouped queries for every version, read once: problematic_releases
      # reads the same figures. It used to run four queries for each version
      # (hardening-1-0-rc2/REQ-95).
      def errors_by_version
        return {} unless has_version_column?

        @errors_by_version ||= begin
          versioned = base_query.where.not(app_version: nil)
          counts = versioned.group(:app_version).count
          first_seen = versioned.group(:app_version).minimum(:occurred_at)
          last_seen = versioned.group(:app_version).maximum(:occurred_at)
          platforms = values_by(versioned.platform_listed.where.not(platform: nil).distinct.pluck(:app_version, :platform))

          # Groups per (version, error type). Both the unique-types count and
          # the critical count come from it: severity is a Ruby-side reading of
          # error_type, not a column.
          groups_by_type = Hash.new { |by_version, version| by_version[version] = {} }
          versioned.group(:app_version, :error_type).count.each do |(version, error_type), groups|
            groups_by_type[version][error_type] = groups
          end

          counts.each_with_object({}) do |(version, count), result|
            types = groups_by_type.fetch(version, {})

            result[version] = {
              count: count,
              error_types: types.size,
              critical_count: types.sum { |error_type, groups| Services::SeverityClassifier.classify(error_type) == :critical ? groups : 0 },
              platforms: platforms.fetch(version, []),
              first_seen: first_seen[version],
              last_seen: last_seen[version]
            }
          end
        end
      end

      # Get error statistics grouped by git SHA
      # @return [Hash] SHA => { count, error_types, app_version }
      def errors_by_git_sha
        return {} unless has_git_sha_column?

        # Five grouped queries for every SHA, where there were four for each.
        with_sha = base_query.where.not(git_sha: nil)
        counts = with_sha.group(:git_sha).count
        error_types = with_sha.group(:git_sha).distinct.count(:error_type)
        first_seen = with_sha.group(:git_sha).minimum(:occurred_at)
        last_seen = with_sha.group(:git_sha).maximum(:occurred_at)
        # Associated versions (may be several)
        versions = values_by(with_sha.where.not(app_version: nil).distinct.pluck(:git_sha, :app_version))

        counts.each_with_object({}) do |(sha, count), result|
          result[sha] = {
            count: count,
            error_types: error_types[sha] || 0,
            app_versions: versions.fetch(sha, []),
            first_seen: first_seen[sha],
            last_seen: last_seen[sha]
          }
        end
      end

      # Find problematic releases (versions with >2x average error rate)
      # @return [Array<Hash>] Array of problematic version data
      def problematic_releases
        return [] unless has_version_column?

        versions_data = errors_by_version
        return [] if versions_data.empty?

        total_errors = versions_data.values.map { |v| v[:count] }.sum
        avg_errors = total_errors.to_f / versions_data.count
        threshold = avg_errors * 2

        versions_data
          .select { |_, data| data[:count] > threshold }
          .map do |version, data|
            deviation = avg_errors > 0 ? ((data[:count] - avg_errors) / avg_errors * 100).round(1) : 0.0

            {
              version: version,
              error_count: data[:count],
              deviation_from_avg: deviation,
              critical_count: data[:critical_count],
              error_types: data[:error_types],
              platforms: data[:platforms]
            }
          end
          .sort_by { |v| -v[:error_count] }
      end

      # Find users affected by multiple different error types
      # @param min_error_types [Integer] Minimum number of different error types (default: 2)
      # @param emails_for [Integer, nil] How many of the returned users, from
      #   the top, get their email looked up; every one when nil. The rest keep
      #   "User #<id>". The whole list is returned either way, so the caller
      #   can count it, but a page that shows twenty rows asks the host's user
      #   table for twenty users, in one query (hardening-1-0-rc2/REQ-95).
      # @return [Array<Hash>] Users with multiple error type exposure
      def multi_error_users(min_error_types: 2, emails_for: nil)
        users_with_errors = base_query
          .where.not(user_id: nil)
          .group(:user_id, :error_type)
          .count

        # Group by user_id
        users_by_id = users_with_errors.group_by { |(user_id, _), _| user_id }

        users = users_by_id
          .select { |_, error_data| error_data.count >= min_error_types }
          .map do |user_id, error_data|
            error_type_names = error_data.map { |(_, type), _| type }
            total_errors = error_data.map { |_, count| count }.sum

            {
              user_id: user_id,
              user_email: "User ##{user_id}",
              error_types: error_type_names,
              error_type_count: error_type_names.count,
              total_errors: total_errors
            }
          end
          .sort_by { |u| -u[:error_type_count] }

        emails = UserEmails.call(users.first(emails_for || users.size).map { |user| user[:user_id] })
        users.each { |user| user[:user_email] = emails.fetch(user[:user_id], user[:user_email]) }
      end

      # Calculate user overlap between two error types
      # Returns percentage of users affected by both errors
      # @param error_type_a [String] First error type
      # @param error_type_b [String] Second error type
      # @return [Hash] Overlap statistics
      def error_type_user_overlap(error_type_a, error_type_b)
        users_a = base_query
          .where(error_type: error_type_a)
          .where.not(user_id: nil)
          .distinct
          .pluck(:user_id)

        users_b = base_query
          .where(error_type: error_type_b)
          .where.not(user_id: nil)
          .distinct
          .pluck(:user_id)

        overlap = users_a & users_b

        {
          error_type_a: error_type_a,
          error_type_b: error_type_b,
          users_a_count: users_a.count,
          users_b_count: users_b.count,
          overlap_count: overlap.count,
          overlap_percentage: calculate_percentage(overlap.count, [ users_a.count, users_b.count ].min),
          overlapping_user_ids: overlap.first(10) # Sample of overlapping users
        }
      end

      # Analyze time-based correlation between error types
      # Finds error types that tend to occur at similar hours of day
      # @return [Hash] Error type pairs with correlation scores
      def time_correlated_errors
        # Get hourly distribution for each error type
        error_types = base_query.distinct.pluck(:error_type)
        return {} if error_types.count < 2

        # Bucket counts by (error_type, hour-of-day) in a single SQL GROUP BY.
        # Groupdate's group_by_hour_of_day generates database-portable SQL
        # (PG/MySQL/SQLite) so we don't load full ErrorLog records into Ruby.
        # Result shape: { [hour_int, error_type] => count }
        grouped = base_query
          .group_by_hour_of_day(:occurred_at)
          .group(:error_type)
          .count

        hourly_distributions = error_types.each_with_object({}) do |error_type, h|
          h[error_type] = (0..23).map { |hour| grouped[[ hour, error_type ]] || 0 }
        end

        # Calculate correlation between error type pairs
        correlations = {}
        error_types.combination(2).each do |type_a, type_b|
          correlation = Services::PearsonCorrelation.call(
            hourly_distributions[type_a],
            hourly_distributions[type_b]
          )

          # Only include significant correlations (>0.5)
          if correlation > 0.5
            correlations["#{type_a} <-> #{type_b}"] = {
              error_type_a: type_a,
              error_type_b: type_b,
              correlation: correlation,
              strength: Services::StatisticalClassifier.correlation_strength(correlation)
            }
          end
        end

        correlations.sort_by { |_, v| -v[:correlation] }.to_h
      end

      # Compare error rates across different time periods
      # @return [Hash] Comparison of current vs previous period
      def period_comparison
        current_start = (@days / 2).days.ago
        previous_start = @start_date
        previous_end = current_start

        # EVENTS in each period, counted where they happened, over app_scope
        # (which carries the application filter -- querying ErrorLog directly
        # once made this the one panel that counted every app). Counting groups
        # BORN in each period measured how many new errors appeared, not whether
        # the application errors more or less: a chronic error that fired all
        # month counted as zero in both halves.
        current_errors = Queries::EventVolume.in_window(app_scope, current_start)
        previous_errors = Queries::EventVolume.in_window(app_scope, previous_start, previous_end)

        change_percentage = if previous_errors > 0
          ((current_errors - previous_errors).to_f / previous_errors * 100).round(1)
        else
          current_errors > 0 ? 100.0 : 0.0
        end

        {
          current_period: {
            start: current_start,
            end: Time.current,
            count: current_errors
          },
          previous_period: {
            start: previous_start,
            end: previous_end,
            count: previous_errors
          },
          change: current_errors - previous_errors,
          change_percentage: change_percentage,
          trend: Services::StatisticalClassifier.trend_direction(change_percentage)
        }
      end

      # Get top error types by platform
      # Shows which errors are platform-specific vs cross-platform
      # @return [Hash] Platform => top error types
      #
      # EVENT ranking: each platform's error types by their events in the
      # window, and `also_on` from where else that type had events. Counting
      # groups first seen in the window left out every chronic error, and
      # ranked a type with many one-off groups above one that fired all day.
      def platform_specific_errors
        platforms = app_scope.platform_listed.distinct.pluck(:platform).compact
        # One breakdown by platform and error type for every platform, not one
        # by error type per platform.
        counts_by_platform = platforms.index_with { {} }
        Queries::EventVolume.by_group_attributes(app_scope.platform_listed, [ :platform, :error_type ], @start_date)
                            .each do |(platform, error_type), count|
          counts_by_platform[platform][error_type] = count if count.positive? && counts_by_platform.key?(platform)
        end

        counts_by_platform.each_with_object({}) do |(platform, counts_by_type), result|
          next if counts_by_type.empty?

          top_errors = counts_by_type.sort_by { |error_type, count| [ -count, error_type.to_s ] }.first(5)

          result[platform] = top_errors.map do |error_type, count|
            # Other platforms where this type had events in the window
            other_platforms = counts_by_platform
              .select { |other, other_counts| other != platform && other_counts.key?(error_type) }
              .keys

            {
              error_type: error_type,
              count: count,
              platform_specific: other_platforms.empty?,
              also_on: other_platforms
            }
          end
        end
      end

      private

      # Every group of the application, NOT cut by date -- what EventVolume
      # must be handed, or it never sees an older group's recurrences.
      def app_scope
        scope = ErrorLog.all
        scope = scope.where(application_id: @application_id) if @application_id.present?
        scope
      end

      # Groups FIRST SEEN in the window. Release attribution (errors by
      # version / git SHA) is first-seen by design, so those figures use this.
      def base_query
        app_scope.where("occurred_at >= ?", @start_date)
      end

      # Check if app_version column exists
      def has_version_column?
        ErrorLog.column_names.include?("app_version")
      end

      # Check if git_sha column exists
      def has_git_sha_column?
        ErrorLog.column_names.include?("git_sha")
      end

      # [[key, value], ...] rows of a DISTINCT pluck, to { key => [values] }.
      #
      # The values are sorted, without regard to case. A DISTINCT has no order
      # of its own, so the list used to come out in whatever order the
      # database scanned the rows, which differs between adapters and changed
      # when the per-version queries became one.
      def values_by(pairs)
        pairs.group_by(&:first).transform_values { |rows| rows.map(&:last).sort_by { |value| value.to_s.downcase } }
      end

      # Calculate percentage
      def calculate_percentage(part, whole)
        return 0.0 if whole.zero?
        (part.to_f / whole * 100).round(1)
      end
    end
  end
end
