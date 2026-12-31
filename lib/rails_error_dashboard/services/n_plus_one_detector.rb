# frozen_string_literal: true

module RailsErrorDashboard
  module Services
    # Pure service: Detect N+1 query patterns from SQL breadcrumbs
    #
    # Analyzes already-captured breadcrumbs at display time (NOT on every request).
    # Groups SQL queries by normalized fingerprint and flags patterns where the
    # same query shape appears >= threshold times.
    #
    # SAFETY: O(n) over max 40 breadcrumbs, wrapped in rescue => [].
    class NplusOneDetector
      # What normalize_sql answered for the statements of one page load
      # (hardening-1-0-rc2/REQ-118). N+1 Queries reads the crumbs of every error
      # in its window, where the same statements come back in error after error,
      # and normalizing them was two thirds of its time. The caller makes one,
      # hands it to each call and drops it with the page, so nothing is shared
      # between threads or kept between requests.
      #
      # Never more than LIMIT statements: where every statement holds its own
      # literals each one is new, and the ones past the limit are normalized as
      # if there were no memo. Full it is about 10 MB for statements of 120
      # characters; a crumb's SQL is cut at 200, and equal fingerprints are one
      # string.
      class Fingerprints
        LIMIT = 50_000

        def initialize
          @by_statement = {}
        end

        # @param sql [String] a crumb's statement
        # @return [String] its fingerprint, frozen
        def [](sql)
          @by_statement.fetch(sql) do
            fingerprint = -NplusOneDetector.normalize_sql(sql)
            @by_statement[sql] = fingerprint if size < LIMIT
            fingerprint
          end
        end

        def size
          @by_statement.size
        end
      end

      class << self
        # Detect N+1 patterns in breadcrumbs
        # @param breadcrumbs [Array<Hash>] Parsed breadcrumb array from JSON
        # @param threshold [Integer, nil] Minimum repetitions to flag (default: config or 3)
        # @param fingerprints [Fingerprints, nil] What a caller that analyzes many errors remembers between them
        # @return [Array<Hash>] Detected patterns sorted by count desc
        def call(breadcrumbs, threshold: nil, fingerprints: nil)
          return [] unless breadcrumbs.is_a?(Array) && breadcrumbs.any?

          threshold ||= RailsErrorDashboard.configuration.n_plus_one_threshold || 3

          # Extract SQL breadcrumbs only
          sql_crumbs = breadcrumbs.select { |c| c["c"] == "sql" }
          return [] if sql_crumbs.empty?

          # Group by normalized fingerprint
          groups = Hash.new { |h, k| h[k] = { count: 0, total_duration_ms: 0.0, sample_query: nil } }

          sql_crumbs.each do |crumb|
            sql = crumb["m"].to_s
            next if sql.empty?

            fingerprint = fingerprints ? fingerprints[sql] : normalize_sql(sql)
            group = groups[fingerprint]
            group[:count] += 1
            group[:total_duration_ms] += crumb["d"].to_f
            group[:sample_query] ||= sql
          end

          # Filter by threshold and sort by count desc
          groups
            .select { |_, v| v[:count] >= threshold }
            .map { |fingerprint, v| { fingerprint: fingerprint, count: v[:count], total_duration_ms: v[:total_duration_ms].round(2), sample_query: v[:sample_query] } }
            .sort_by { |p| -p[:count] }
        rescue => e
          []
        end

        # Normalize SQL for fingerprinting
        # Replaces literal values with ? placeholders while preserving structure
        # @param sql [String] Raw SQL query
        # @return [String] Normalized query
        def normalize_sql(sql)
          normalized = sql.to_s.dup

          # Replace single-quoted string literals with ?
          normalized.gsub!(/'[^']*'/, "?")

          # Replace IN (...) contents with single ?
          normalized.gsub!(/\bIN\s*\([^)]+\)/i, "IN (?)")

          # Replace standalone numeric literals with ?
          # Negative lookbehind for " to avoid replacing inside double-quoted identifiers
          normalized.gsub!(/(?<!")(?<!\w)\d+(?!\w)(?!")/, "?")

          normalized
        rescue => e
          sql.to_s
        end
      end
    end
  end
end
