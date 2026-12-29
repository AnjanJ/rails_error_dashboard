# frozen_string_literal: true

module RailsErrorDashboard
  module Queries
    # Query: Fetch errors with filtering and pagination
    # This is a read operation that returns a filtered collection of errors
    class ErrorsList
      # Escape character for LIKE patterns; see filter_by_search.
      LIKE_ESCAPE = "!"

      # The most matches of a search the list counts exactly
      # (hardening-1-0-rc2/REQ-117). Above it the page says "1,000+".
      SEARCH_COUNT_CAP = 1_000

      def self.call(filters = {})
        new(filters).call
      end

      # How many rows a searched list has, up to SEARCH_COUNT_CAP + 1, which
      # means "more than the cap". A plain COUNT tests every row: to_tsvector
      # again for each match on PostgreSQL, LIKE over the table elsewhere. This
      # one stops at the first row past the cap. The list's order goes: the
      # database would sort every match by it before it could stop, and
      # Rails 7.2 keeps it in a limited count (8.0 on drops it).
      def self.search_count(query)
        query.unscope(:order).limit(SEARCH_COUNT_CAP + 1).count(:all)
      end

      def initialize(filters = {})
        @filters = filters
      end

      def call
        # No preload here: the caller preloads what it reads and nothing else
        # (hardening-1-0-rc2/REQ-96). The list preloads each row's application
        # while it has an Application column. This used to preload the user,
        # which the list never reads (a row shows its user_id): a query on the
        # host's table for every page, read by nothing.
        query = ErrorLog.all
        query = apply_filters(query)
        query = apply_sorting(query)
        query
      end

      private

      def apply_filters(query)
        query = filter_by_error_type(query)
        query = filter_by_resolved(query)
        query = filter_by_platform(query)
        query = filter_by_environment(query)
        query = filter_by_application(query)
        query = filter_by_user_id(query)
        query = filter_by_app_version(query)
        query = filter_by_git_sha(query)
        query = filter_by_search(query)
        query = filter_by_severity(query)
        query = filter_by_timeframe(query)
        query = filter_by_frequency(query)
        # Phase 3: Workflow filters
        query = filter_by_status(query)
        query = filter_by_assignment(query)
        query = filter_by_priority(query)
        query = filter_by_snoozed(query)
        query = filter_by_muted(query)
        query = filter_by_reopened(query)
        query
      end

      def filter_by_app_version(query)
        return query unless @filters[:app_version].present?
        return query unless ErrorLog.column_names.include?("app_version")
        query.where(app_version: @filters[:app_version])
      end

      def filter_by_git_sha(query)
        return query unless @filters[:git_sha].present?
        return query unless ErrorLog.column_names.include?("git_sha")
        query.where(git_sha: @filters[:git_sha])
      end

      def filter_by_error_type(query)
        return query unless @filters[:error_type].present?

        query.where(error_type: @filters[:error_type])
      end

      def filter_by_resolved(query)
        # Handle unresolved filter with explicit true/false values
        # When checkbox is unchecked: unresolved=false → show all errors
        # When checkbox is checked: unresolved=true → show only unresolved errors
        # When no filter: nil → default to unresolved only

        case @filters[:unresolved]
        when false, "false", "0"
          # Explicitly show all errors (resolved and unresolved)
          query
        when true, "true", "1"
          # Explicitly show only unresolved errors
          query.unresolved
        when nil, ""
          # Default: show only unresolved errors when no filter is set
          query.unresolved
        else
          # Fallback: show only unresolved errors
          query.unresolved
        end
      end

      def filter_by_platform(query)
        return query unless @filters[:platform].present?

        query.where(platform: @filters[:platform])
      end

      def filter_by_environment(query)
        return query unless @filters[:environment].present?
        return query unless ErrorLog.column_names.include?("environment")

        query.where(environment: @filters[:environment])
      end

      def filter_by_application(query)
        return query unless @filters[:application_id].present?

        # ActiveRecord handles both single values and arrays automatically
        query.where(application_id: @filters[:application_id])
      end

      def filter_by_user_id(query)
        return query unless @filters[:user_id].present?

        query.where(user_id: @filters[:user_id])
      end

      def filter_by_search(query)
        return query unless @filters[:search].present?

        # Use PostgreSQL full-text search if available (much faster with GIN index)
        # Otherwise fall back to LIKE query
        if postgresql?
          # Use plainto_tsquery for full-text search with GIN index created in migration
          # This leverages index_error_logs_on_searchable_text for fast searches
          # across message, backtrace, and error_type fields
          query.where(
            "to_tsvector('english', COALESCE(message, '') || ' ' || COALESCE(backtrace, '') || ' ' || COALESCE(error_type, '')) @@ plainto_tsquery('english', ?)",
            @filters[:search]
          )
        else
          # Fall back to LIKE for SQLite/MySQL - search across all relevant fields
          # Use LOWER() for case-insensitive search
          #
          # % and _ in the term are escaped so they match themselves: a search
          # for "snake_case" must not match "snakeXcase", and "%" must not
          # match every row. The escape character is named explicitly because
          # SQLite has no default one, and it is "!" rather than a backslash
          # because a backslash inside a quoted SQL literal means different
          # things to MySQL and to everyone else.
          escaped = ActiveRecord::Base.sanitize_sql_like(@filters[:search].to_s, LIKE_ESCAPE)
          search_pattern = "%#{escaped}%"
          query.where(
            "LOWER(message) LIKE LOWER(?) ESCAPE '#{LIKE_ESCAPE}' " \
            "OR LOWER(COALESCE(backtrace, '')) LIKE LOWER(?) ESCAPE '#{LIKE_ESCAPE}' " \
            "OR LOWER(error_type) LIKE LOWER(?) ESCAPE '#{LIKE_ESCAPE}'",
            search_pattern, search_pattern, search_pattern
          )
        end
      end

      # RED's own connection: with a separate error database, the main
      # database can use a different adapter.
      def postgresql?
        ErrorLogsRecord.connection.adapter_name.downcase == "postgresql"
      end

      def filter_by_severity(query)
        return query unless @filters[:severity].present?

        # Severity is not a column: it is classified from error_type, built-in
        # lists plus config.custom_severity_rules. The classifier owns both, so
        # the filter agrees with the badges by construction.
        case @filters[:severity].to_sym
        when :critical, :high, :medium
          query.where(error_type: Services::SeverityClassifier.error_types_for(@filters[:severity]))
        when :low
          # Low severity = everything NOT in the other categories
          query.where.not(error_type: Services::SeverityClassifier.categorized_error_types)
        else
          query
        end
      end

      # Phase 3: Workflow filter methods

      def filter_by_status(query)
        return query unless @filters[:status].present?
        return query unless ErrorLog.column_names.include?("status")

        query.by_status(@filters[:status])
      end

      def filter_by_assignment(query)
        return query unless ErrorLog.column_names.include?("assigned_to")

        # Handle assigned_to filter (All/Unassigned/Assigned)
        if @filters[:assigned_to].present?
          case @filters[:assigned_to]
          when "__unassigned__"
            query = query.unassigned
          when "__assigned__"
            query = query.assigned
            # If assignee_name is also provided, filter by specific assignee
            if @filters[:assignee_name].present?
              query = query.by_assignee(@filters[:assignee_name])
            end
          else
            # Specific assignee name provided in assigned_to
            query = query.by_assignee(@filters[:assigned_to])
          end
        elsif @filters[:assignee_name].present?
          # If only assignee_name is provided without assigned_to filter
          query = query.by_assignee(@filters[:assignee_name])
        end

        query
      end

      def filter_by_priority(query)
        return query unless @filters[:priority_level].present?
        return query unless ErrorLog.column_names.include?("priority_level")

        query.by_priority(@filters[:priority_level])
      end

      def filter_by_snoozed(query)
        return query unless ErrorLog.column_names.include?("snoozed_until")

        # If hide_snoozed is checked, exclude snoozed errors
        if @filters[:hide_snoozed] == "1" || @filters[:hide_snoozed] == true
          query.active
        else
          query
        end
      end

      def filter_by_muted(query)
        return query unless ErrorLog.column_names.include?("muted")

        if @filters[:hide_muted] == "1" || @filters[:hide_muted] == true
          query.unmuted
        else
          query
        end
      end

      def filter_by_reopened(query)
        return query unless @filters[:reopened] == "true"
        return query unless ErrorLog.column_names.include?("reopened_at")

        query.where.not(reopened_at: nil)
      end

      def filter_by_timeframe(query)
        return query unless @filters[:timeframe].present?

        case @filters[:timeframe]
        when "last_hour"
          query.where("occurred_at >= ?", 1.hour.ago)
        when "today"
          query.where("occurred_at >= ?", Time.current.beginning_of_day)
        when "yesterday"
          query.where("occurred_at BETWEEN ? AND ?",
                      1.day.ago.beginning_of_day,
                      1.day.ago.end_of_day)
        when "last_7_days"
          query.where("occurred_at >= ?", 7.days.ago)
        when "last_30_days"
          query.where("occurred_at >= ?", 30.days.ago)
        when "last_90_days"
          query.where("occurred_at >= ?", 90.days.ago)
        else
          query
        end
      end

      def filter_by_frequency(query)
        return query unless @filters[:frequency].present?

        case @filters[:frequency]
        when "once"
          query.where(occurrence_count: 1)
        when "few"
          query.where("occurrence_count BETWEEN ? AND ?", 2, 9)
        when "frequent"
          query.where("occurrence_count BETWEEN ? AND ?", 10, 99)
        when "very_frequent"
          query.where("occurrence_count >= ?", 100)
        when "recurring"
          # Errors that occurred multiple times AND are still active
          query.where("occurrence_count > ?", 5)
               .where("last_seen_at > ?", 24.hours.ago)
        else
          query
        end
      end

      def apply_sorting(query)
        sort_column = @filters[:sort_by].presence || "occurred_at"
        sort_direction = @filters[:sort_direction].presence || "desc"

        # Validate sort direction
        sort_direction = %w[asc desc].include?(sort_direction) ? sort_direction : "desc"

        # Map severity to priority for sorting (since severity is an enum/method)
        # We'll use priority_score which factors in severity
        case sort_column
        when "occurred_at", "first_seen_at", "last_seen_at", "created_at", "resolved_at"
          query.order(sort_column => sort_direction)
        when "occurrence_count", "priority_score"
          query.order(sort_column => sort_direction, occurred_at: :desc)
        when "error_type", "platform", "app_version"
          query.order(sort_column => sort_direction, occurred_at: :desc)
        when "severity"
          # Sort by priority_score as proxy for severity (critical=highest score)
          query.order(priority_score: sort_direction, occurred_at: :desc)
        else
          # Default sort
          query.order(occurred_at: :desc)
        end
      end
    end
  end
end
