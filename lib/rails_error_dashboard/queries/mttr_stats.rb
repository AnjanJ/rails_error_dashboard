# frozen_string_literal: true

module RailsErrorDashboard
  module Queries
    # Query: Calculate Mean Time to Resolution (MTTR) statistics
    # Provides metrics on how quickly errors are resolved.
    #
    # Every figure is an aggregate the database computes, so no error row is
    # loaded (hardening-1-0-rc2/REQ-44). This used to load every resolved row
    # of the window into Ruby, and each week's rows again for the trend.
    class MttrStats
      SEVERITIES = %i[critical high medium low].freeze

      def self.call(days = 30, application_id: nil)
        new(days, application_id: application_id).call
      end

      # The seconds from a group's first sighting to its resolution, in the
      # connected adapter's SQL. PlatformComparison averages the same
      # expression per platform, so the two pages cannot disagree on what a
      # resolution time is.
      def self.duration_sql
        adapter = ErrorLog.connection.adapter_name.downcase
        if adapter.include?("postgresql")
          "EXTRACT(EPOCH FROM (resolved_at - occurred_at))"
        elsif adapter.include?("mysql") || adapter.include?("trilogy")
          "TIMESTAMPDIFF(SECOND, occurred_at, resolved_at)"
        else
          "((julianday(resolved_at) - julianday(occurred_at)) * 86400)"
        end
      end

      def initialize(days = 30, application_id: nil)
        @days = days
        @application_id = application_id
        @start_date = days.days.ago
      end

      def call
        count, average, fastest, slowest = resolved_errors.pick(
          Arel.sql("COUNT(*)"), Arel.sql("AVG(#{duration_sql})"), Arel.sql("MIN(#{duration_sql})"), Arel.sql("MAX(#{duration_sql})")
        )
        resolved = count.to_i.positive?

        {
          overall_mttr: resolved ? hours(average) : 0,
          mttr_by_platform: mttr_by_platform,
          mttr_by_severity: mttr_by_severity,
          mttr_trend: mttr_trend_by_week,
          fastest_resolution: resolved ? (fastest.to_f / 60.0).round : nil, # minutes
          slowest_resolution: resolved ? (slowest.to_f / 3600.0).round(1) : nil, # hours
          total_resolved: count.to_i
        }
      end

      private

      def resolved_errors
        scoped(ErrorLog.where.not(resolved_at: nil).where("occurred_at >= ?", @start_date))
      end

      def scoped(relation)
        @application_id.present? ? relation.where(application_id: @application_id) : relation
      end

      # Crash-capture platforms and errors without one are left out, as the
      # platform filter leaves them out.
      def mttr_by_platform
        resolved_errors.platform_listed.where.not(platform: nil)
                       .group(:platform)
                       .pluck(:platform, Arel.sql("AVG(#{duration_sql})"))
                       .to_h { |platform, average| [ platform, hours(average) ] }
      end

      # Severity comes from the error type in Ruby (SeverityClassifier), so the
      # database sums by type and the types are folded into their severities.
      def mttr_by_severity
        totals = {}
        resolved_errors.group(:error_type)
                       .pluck(:error_type, Arel.sql("SUM(#{duration_sql})"), Arel.sql("COUNT(*)"))
                       .each do |error_type, seconds, count|
          total = totals[Services::SeverityClassifier.classify(error_type)] ||= [ 0.0, 0 ]
          total[0] += seconds.to_f
          total[1] += count.to_i
        end

        SEVERITIES.each_with_object({}) do |severity, result|
          seconds, count = totals[severity]
          result[severity] = hours(seconds / count) if count
        end
      end

      # Weeks from the window's start, while a week starts before now, each
      # keyed by its first day. A week with nothing resolved is left out.
      def mttr_trend_by_week
        starts = week_starts
        return {} if starts.empty?

        week = week_index_sql(starts)
        scoped(ErrorLog.where.not(resolved_at: nil).where(occurred_at: starts.first...(starts.last + 1.week)))
          .group(Arel.sql(week))
          .pluck(Arel.sql(week), Arel.sql("AVG(#{duration_sql})"))
          .sort_by { |index, _| index.to_i }
          .to_h { |index, average| [ starts[index.to_i].to_date.to_s, hours(average) ] }
      end

      def week_starts
        starts = []
        current = @start_date
        while current < Time.current
          starts << current
          current += 1.week
        end
        starts
      end

      # The index into week_starts of the week a row's occurred_at falls in.
      # Each week ends where Rails' 1.week from its start ends, and the scope
      # stops at the last week's end, so a row always meets one WHEN.
      def week_index_sql(starts)
        cases = starts.each_with_index.map do |start, index|
          ErrorLog.sanitize_sql_array([ "WHEN occurred_at < ? THEN #{index}", start + 1.week ])
        end
        "CASE #{cases.join(" ")} END"
      end

      # Seconds from occurrence to resolution, as DashboardStats computes them.
      def duration_sql
        @duration_sql ||= self.class.duration_sql
      end

      def hours(seconds)
        (seconds.to_f / 3600.0).round(2)
      end
    end
  end
end
