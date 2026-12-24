# frozen_string_literal: true

module RailsErrorDashboard
  module Queries
    # Query: Fetch available filter options
    # This is a read operation that returns distinct values for filters
    #
    # Cached per application for 5 minutes, under the analytics cache
    # generation (hardening-1-0-rc2/REQ-45): the error list ran these DISTINCT
    # queries on every load. The dashboard's write actions bump the generation
    # (Services::AnalyticsCacheManager.clear), so an unassign shows at once. A
    # capture doesn't, because a capture does no cache work (ErrorLog), so a new
    # error type reaches the filter within 5 minutes.
    class FilterOptions
      CACHE_TTL = 5.minutes

      def self.call(application_id: nil)
        new(application_id: application_id).call
      end

      def initialize(application_id: nil)
        @application_id = application_id
      end

      def call
        key = cache_key
        cached = read_cache(key)
        return cached if cached

        options = {
          error_types: base_scope.distinct.pluck(:error_type).compact.sort,
          platforms: base_scope.platform_listed.distinct.pluck(:platform).compact,
          environments: environments,
          applications: Application.ordered_by_name.pluck(:name, :id),
          assignees: assignees
        }
        write_cache(key, options)
        options
      end

      # Sorted so the select is stable between requests. Empty until the
      # environment migration has run, so the index simply shows no filter.
      def environments
        return [] unless ErrorLog.column_names.include?("environment")

        base_scope.distinct.pluck(:environment).compact.sort
      end

      def assignees
        base_scope.where.not(assigned_to: nil)
                  .select(:assigned_to)
                  .distinct
                  .pluck(:assigned_to)
                  .sort
      end

      private

      def base_scope
        scope = ErrorLog.all
        scope = scope.where(application_id: @application_id) if @application_id.present?
        scope
      end

      def cache_key
        [ "filter_options", @application_id.presence || "all", Services::AnalyticsCacheManager.generation ].join("/")
      end

      # A cache store that is down costs the queries, never the page.
      def read_cache(key)
        Rails.cache.read(key)
      rescue StandardError => e
        RailsErrorDashboard::Logger.debug("Filter options cache unreadable: #{e.class}: #{e.message}")
        nil
      end

      def write_cache(key, options)
        Rails.cache.write(key, options, expires_in: CACHE_TTL)
      rescue StandardError => e
        RailsErrorDashboard::Logger.debug("Filter options cache unwritable: #{e.class}: #{e.message}")
      end
    end
  end
end
