# frozen_string_literal: true

module RailsErrorDashboard
  module Services
    # Pure algorithm: Build a digest summary of error activity for a time period.
    # Aggregates stats from existing queries into a single hash suitable for email templates.
    #
    # @example
    #   DigestBuilder.call(period: :daily)
    #   # => { period: :daily, stats: { new_errors: 12, ... }, top_errors: [...], ... }
    class DigestBuilder
      # Labels are keys, not literals: they leak into both the mail subject
      # and the body, so a translated digest with an English "Last 24 hours"
      # in its subject line would be obviously half-done (P4-T2 REQ-4).
      PERIODS = {
        daily: { days: 1, label_key: "red.mailers.digest.periods.daily" },
        weekly: { days: 7, label_key: "red.mailers.digest.periods.weekly" }
      }.freeze

      def self.call(period: :daily, application_id: nil, locale: I18nStore::DEFAULT_LOCALE)
        new(period: period, application_id: application_id, locale: locale).call
      end

      # locale is carried from the enqueue site (P4-T1) and is what
      # #period_label resolves against. Never Current: a digest is built inside
      # a job, where Current is nil or belongs to an unrelated request.
      def initialize(period: :daily, application_id: nil, locale: I18nStore::DEFAULT_LOCALE)
        @period = PERIODS.key?(period) ? period : :daily
        @days = PERIODS[@period][:days]
        @application_id = application_id
        @locale = locale
        @start_date = @days.days.ago
      end

      def call
        {
          period: @period,
          period_label: period_label,
          generated_at: Time.current,
          stats: build_stats,
          top_errors: top_errors,
          critical_unresolved: critical_unresolved,
          comparison: build_comparison
        }
      rescue => e
        Rails.logger.error("[RailsErrorDashboard] DigestBuilder failed: #{e.class}: #{e.message}")
        empty_result
      end

      private

      # Resolved with the locale carried from the enqueue site (P4-T1), not
      # from Current — a digest is built inside a job, where Current is nil or
      # belongs to an unrelated request.
      def period_label
        I18nStore.translate(PERIODS[@period][:label_key], locale: @locale)
      end

      # Two counting units, kept distinct on purpose (as in AnalyticsStats).
      #
      #   EVENT figures -> Queries::EventVolume over app_scope: how much
      #                    erroring happened in the period. Occurrences, the
      #                    top-errors counts and the period comparison.
      #   GROUP figures -> base_scope, groups FIRST SEEN in the period: new,
      #                    resolved, unresolved, critical/high, resolution rate
      #                    and the critical-unresolved list.
      #
      # Summing the lifetime counts of groups born in the period reported an
      # unresolved August error that fired all day today as zero occurrences,
      # absent from Top Errors, with an empty comparison.

      # Every group of the application, NOT cut by date -- what EventVolume
      # must be handed, or it never sees an older group's recurrences.
      def app_scope
        scope = ErrorLog.all
        scope = scope.where(application_id: @application_id) if @application_id.present?
        scope
      end

      def base_scope
        app_scope.where("occurred_at >= ?", @start_date)
      end

      def build_stats
        scope = base_scope

        # GROUP figure: errors first seen in the period, however often they
        # fired. `occurrence_count <= 1` counted "seen once", so a brand-new
        # error that fired twice was missing from the headline and the subject.
        new_errors = scope.count
        total_occurrences = current_event_count
        resolved = scope.where(resolved: true).count
        unresolved = scope.where(resolved: false).count
        # Severity is computed from error_type via SeverityClassifier (not a DB column).
        # Count critical+high by matching known error type patterns via SQL WHERE IN.
        critical_high = scope.where(error_type: critical_and_high_types).count

        total = resolved + unresolved
        resolution_rate = total > 0 ? (resolved.to_f / total * 100).round(1) : 0

        {
          new_errors: new_errors,
          total_occurrences: total_occurrences,
          resolved: resolved,
          unresolved: unresolved,
          critical_high: critical_high,
          resolution_rate: resolution_rate
        }
      rescue => e
        Rails.logger.error("[RailsErrorDashboard] DigestBuilder.build_stats failed: #{e.class}: #{e.message}")
        { new_errors: 0, total_occurrences: 0, resolved: 0, unresolved: 0, critical_high: 0, resolution_rate: 0 }
      end

      # Events in the period. The headline and the comparison both show it, so
      # it is counted once.
      def current_event_count
        @current_event_count ||= Queries::EventVolume.in_window(app_scope, @start_date)
      end

      # Unresolved error types ranked by their events in the period. This used
      # to count GROUPS per type (a type with five groups scored 5 however
      # often each fired), and only groups born in the period.
      def top_errors
        unresolved = app_scope.where(resolved: false)

        top = Queries::EventVolume.by_group_attribute(unresolved, :error_type, @start_date)
          .select { |_, count| count.positive? }
          .sort_by { |error_type, count| [ -count, error_type.to_s ] }
          .first(5)
        # Each type's most recently seen unresolved group, in one query for the five.
        samples = Queries::LatestGroupByType.call(unresolved, top.map(&:first))

        top.map do |error_type, count|
          sample = samples[error_type]
          {
            error_type: error_type,
            message: sample&.message.to_s.truncate(100),
            count: count,
            id: sample&.id
          }
        end
      rescue => e
        Rails.logger.error("[RailsErrorDashboard] DigestBuilder.top_errors failed: #{e.class}: #{e.message}")
        []
      end

      def critical_unresolved
        base_scope
          .where(resolved: false)
          .where(error_type: critical_and_high_types)
          .order(occurred_at: :desc)
          .limit(5)
          .map do |error|
            {
              error_type: error.error_type,
              message: error.message.to_s.truncate(100),
              severity: error.severity,
              id: error.id
            }
          end
      rescue => e
        Rails.logger.error("[RailsErrorDashboard] DigestBuilder.critical_unresolved failed: #{e.class}: #{e.message}")
        []
      end


      # Built-in lists adjusted by custom_severity_rules, so the digest's
      # "critical/high" agrees with the dashboard's badges.
      def critical_and_high_types
        Services::SeverityClassifier.error_types_for(:critical) +
          Services::SeverityClassifier.error_types_for(:high)
      end
      def build_comparison
        previous_start = (@days * 2).days.ago
        previous_end = @start_date

        # Events in each period, counted where they happened. Counting groups
        # born in each period measured how many NEW errors appeared, not
        # whether the application is erroring more or less.
        current_count = current_event_count
        previous_count = Queries::EventVolume.in_window(app_scope, previous_start, previous_end)

        delta = current_count - previous_count
        percentage = previous_count > 0 ? ((delta.to_f / previous_count) * 100).round(1) : nil

        {
          current_count: current_count,
          previous_count: previous_count,
          error_delta: delta,
          error_delta_percentage: percentage
        }
      rescue => e
        Rails.logger.error("[RailsErrorDashboard] DigestBuilder.build_comparison failed: #{e.class}: #{e.message}")
        { current_count: 0, previous_count: 0, error_delta: 0, error_delta_percentage: nil }
      end

      def empty_result
        {
          period: @period,
          period_label: period_label,
          generated_at: Time.current,
          stats: { new_errors: 0, total_occurrences: 0, resolved: 0, unresolved: 0, critical_high: 0, resolution_rate: 0 },
          top_errors: [],
          critical_unresolved: [],
          comparison: { current_count: 0, previous_count: 0, error_delta: 0, error_delta_percentage: nil }
        }
      end
    end
  end
end
