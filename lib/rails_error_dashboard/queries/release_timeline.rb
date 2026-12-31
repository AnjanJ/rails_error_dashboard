# frozen_string_literal: true

module RailsErrorDashboard
  module Queries
    # Query: Build a release timeline from error data, showing per-version health stats,
    # "new in this release" error detection, stability indicators, and release-over-release deltas.
    #
    # Counting unit: OCCURRENCES. An ErrorLog row is a group that keeps the
    # release of its first capture, so counting rows attributed every later
    # recurrence to that first release. Each occurrence carries the release it
    # happened under (since the add_release_to_error_occurrences migration);
    # before that migration is applied the query falls back to counting group
    # rows as it always did. "New in this release" stays group-based on
    # purpose: a group's first release IS where the error was new.
    #
    # Storm count-only events create no occurrence rows, so a release's total
    # here is the number of captured events, which storm shedding can leave
    # below the group's occurrence_count.
    class ReleaseTimeline
      def self.call(days = 30, application_id: nil)
        new(days, application_id: application_id).call
      end

      def initialize(days = 30, application_id: nil)
        @days = days
        @application_id = application_id
        @start_date = days.days.ago
      end

      def call
        return empty_result unless has_version_column?

        releases = build_releases
        {
          releases: releases,
          summary: build_summary(releases)
        }
      rescue => e
        Rails.logger.error("[RailsErrorDashboard] ReleaseTimeline failed: #{e.class}: #{e.message}")
        empty_result
      end

      private

      def base_scope
        scope = ErrorLog.where("occurred_at >= ?", @start_date)
                        .where.not(app_version: [ nil, "" ])
        scope = scope.where(application_id: @application_id) if @application_id.present?
        without_claimed(scope)
      end

      # Without the groups a delete has claimed (hardening-1-0-rc2/REQ-160).
      # They are going, and their error_hash is the claim's: beside the group a
      # recurrence opened, one counted as a second new error. A group with no
      # error_hash stays: NOT LIKE alone drops NULLs.
      def without_claimed(scope)
        return scope unless has_error_hash_column?

        error_hash = "#{ErrorLog.table_name}.error_hash"
        scope.where("#{error_hash} IS NULL OR #{error_hash} NOT LIKE ?", "#{RetentionCleanupJob::CLAIM_PREFIX}%")
      end

      def build_releases
        version_stats = aggregate_version_stats
        return [] if version_stats.empty?

        new_errors = new_errors_per_version
        avg_errors = version_stats.sum { |_v, s| s[:total_errors] }.to_f / version_stats.size

        # Sort chronologically by first_seen (oldest first) for delta calculation
        sorted_chrono = version_stats.sort_by { |_v, s| s[:first_seen] }

        releases = []
        sorted_chrono.each_with_index do |(version, stats), idx|
          previous_count = idx > 0 ? sorted_chrono[idx - 1][1][:total_errors] : nil

          releases << {
            version: version,
            git_shas: stats[:git_shas],
            first_seen: stats[:first_seen],
            last_seen: stats[:last_seen],
            current: false, # set below
            total_errors: stats[:total_errors],
            unique_error_types: stats[:unique_error_types],
            new_error_count: new_errors[version] || 0,
            stability: stability_indicator(stats[:total_errors], avg_errors),
            problematic: stats[:total_errors] > (avg_errors * 2),
            delta_from_previous: previous_count ? (stats[:total_errors] - previous_count) : nil,
            delta_percentage: previous_count && previous_count > 0 ? ((stats[:total_errors] - previous_count).to_f / previous_count * 100).round(1) : nil
          }
        end

        # Mark the most recent release as current
        releases.last[:current] = true if releases.any?

        # Return in reverse chronological order (newest first)
        releases.reverse
      end

      # Single GROUP BY query for per-version aggregates
      def aggregate_version_stats
        return aggregate_occurrence_stats if occurrences_carry_release?

        rows = base_scope
          .group(:app_version)
          .select(
            :app_version,
            "COUNT(*) AS total_count",
            "COUNT(DISTINCT error_type) AS unique_types",
            "MIN(occurred_at) AS first_seen_at",
            "MAX(occurred_at) AS last_seen_at"
          )

        # Collect git_shas per version in a second lightweight query
        sha_map = {}
        if has_git_sha_column?
          base_scope.where.not(git_sha: [ nil, "" ])
                    .group(:app_version, :git_sha)
                    .pluck(:app_version, :git_sha)
                    .each do |version, sha|
                      # Keyed as the rows below name the release: records are
                      # scrubbed of invalid bytes as they load, values aren't.
                      (sha_map[Services::EncodingSanitizer.scrub(version)] ||= []) << sha
                    end
          sha_map.each_value(&:uniq!)
        end

        rows.each_with_object({}) do |row, result|
          version = row.app_version

          result[version] = {
            total_errors: row.total_count.to_i,
            unique_error_types: row.unique_types.to_i,
            first_seen: Services::StoredTime.read(row.first_seen_at),
            last_seen: Services::StoredTime.read(row.last_seen_at),
            git_shas: sha_map[version] || []
          }
        end
      rescue => e
        Rails.logger.error("[RailsErrorDashboard] ReleaseTimeline aggregate failed: #{e.class}: #{e.message}")
        {}
      end

      def occurrences_carry_release?
        defined?(ErrorOccurrence) && ErrorOccurrence.table_exists? &&
          ErrorOccurrence.column_names.include?("app_version")
      rescue
        false
      end

      def occurrence_scope
        occurrences = ErrorOccurrence.table_name
        scope = ErrorOccurrence.joins(:error_log)
                               .where("#{occurrences}.occurred_at >= ?", @start_date)
                               .where.not(occurrences => { app_version: [ nil, "" ] })
        scope = scope.where(ErrorLog.table_name => { application_id: @application_id }) if @application_id.present?
        without_claimed(scope)
      end

      def aggregate_occurrence_stats
        occurrences = ErrorOccurrence.table_name
        logs = ErrorLog.table_name

        rows = occurrence_scope
          .group("#{occurrences}.app_version")
          .select(
            "#{occurrences}.app_version AS app_version",
            "COUNT(*) AS total_count",
            "COUNT(DISTINCT #{logs}.error_type) AS unique_types",
            "MIN(#{occurrences}.occurred_at) AS first_seen_at",
            "MAX(#{occurrences}.occurred_at) AS last_seen_at"
          )

        sha_map = {}
        occurrence_scope.where.not(occurrences => { git_sha: [ nil, "" ] })
                        .group("#{occurrences}.app_version", "#{occurrences}.git_sha")
                        .pluck("#{occurrences}.app_version", "#{occurrences}.git_sha")
                        .each do |version, sha|
                          # Keyed as the rows below name the release (see above).
                          (sha_map[Services::EncodingSanitizer.scrub(version)] ||= []) << sha
                        end
        sha_map.each_value(&:uniq!)

        rows.each_with_object({}) do |row, result|
          result[row.app_version] = {
            total_errors: row.total_count.to_i,
            unique_error_types: row.unique_types.to_i,
            first_seen: Services::StoredTime.read(row.first_seen_at),
            last_seen: Services::StoredTime.read(row.last_seen_at),
            git_shas: sha_map[row.app_version] || []
          }
        end
      rescue => e
        Rails.logger.error("[RailsErrorDashboard] ReleaseTimeline occurrence aggregate failed: #{e.class}: #{e.message}")
        {}
      end

      # For each error_hash in the window, find which app_version it first appeared in.
      # Count per version to get "new errors introduced in this release".
      def new_errors_per_version
        return {} unless has_error_hash_column?

        # The first row of each error_hash in occurred_at order names its release.
        # Values, not records: there is a row per group in the window. A record
        # is scrubbed as it loads and a value isn't, so scrub here: the counts
        # are looked up by the scrubbed release names of the version stats.
        earliest = {}
        base_scope.where.not(error_hash: [ nil, "" ])
                  .order(:occurred_at)
                  .pluck(:error_hash, :app_version)
                  .each do |error_hash, app_version|
                    earliest[Services::EncodingSanitizer.scrub(error_hash)] ||= Services::EncodingSanitizer.scrub(app_version)
                  end

        # Count how many error_hashes have each version as their earliest
        earliest.values.tally
      rescue => e
        Rails.logger.error("[RailsErrorDashboard] ReleaseTimeline new_errors failed: #{e.class}: #{e.message}")
        {}
      end

      def stability_indicator(count, avg)
        return :green if avg <= 0
        ratio = count.to_f / avg
        if ratio <= 1.0
          :green
        elsif ratio <= 2.0
          :yellow
        else
          :red
        end
      end

      def build_summary(releases)
        {
          total_releases: releases.size,
          current_version: releases.first&.dig(:version),
          avg_errors_per_release: releases.any? ? (releases.sum { |r| r[:total_errors] }.to_f / releases.size).round(1) : 0
        }
      end

      def empty_result
        { releases: [], summary: { total_releases: 0, current_version: nil, avg_errors_per_release: 0 } }
      end

      def has_version_column?
        ErrorLog.column_names.include?("app_version")
      end

      def has_git_sha_column?
        ErrorLog.column_names.include?("git_sha")
      end

      def has_error_hash_column?
        ErrorLog.column_names.include?("error_hash")
      end
    end
  end
end
