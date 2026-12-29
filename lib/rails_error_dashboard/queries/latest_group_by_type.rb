# frozen_string_literal: true

module RailsErrorDashboard
  module Queries
    # The most recently seen group of each error type in a scope.
    #
    # A row that stands for a whole error type (the User Impact page, the
    # digest's top errors) shows that group's message and links to it. Each
    # caller asked for it with a query per type, sorted and cut to one row; this
    # asks once for every type (hardening-1-0-rc2/REQ-95).
    #
    # "Most recently seen" is COALESCE(last_seen_at, occurred_at): a row from
    # before last_seen_at existed has only its first sighting. The scope is
    # joined to each type's latest such instant, which the database works out
    # in one grouped pass, so nothing is sorted and no instant makes a round
    # trip through Ruby. Two groups of a type seen at the same instant both
    # come back; the one stored last wins, as `ORDER BY ... DESC, id DESC` chose.
    #
    # @example
    #   LatestGroupByType.call(ErrorLog.where(resolved: false), %w[NoMethodError ArgumentError])
    #   # => { "NoMethodError" => #<ErrorLog id: 12, ...>, "ArgumentError" => #<ErrorLog id: 7, ...> }
    class LatestGroupByType
      # What a row shows. Severity is read from error_type. The backtrace and
      # the captured context stay in the database.
      COLUMNS = %i[id error_type message last_seen_at occurred_at].freeze

      def self.call(scope, error_types)
        new(scope, error_types).call
      end

      # @param scope [ActiveRecord::Relation] an ErrorLog scope
      # @param error_types [Array<String>] the types to find a group for
      def initialize(scope, error_types)
        @scope = scope
        @error_types = error_types
      end

      # @return [Hash] error type => ErrorLog holding COLUMNS; a type with no
      #   group in the scope is absent
      def call
        return {} if @error_types.empty?

        logs = ErrorLog.quoted_table_name
        seen = "COALESCE(#{logs}.last_seen_at, #{logs}.occurred_at)"
        candidates = @scope.where(error_type: @error_types)
        latest = candidates.group(:error_type).select("#{logs}.error_type AS error_type, MAX(#{seen}) AS seen")

        candidates
          .joins("INNER JOIN (#{latest.to_sql}) latest_groups " \
                 "ON latest_groups.error_type = #{logs}.error_type AND #{seen} = latest_groups.seen")
          .select(*COLUMNS)
          .group_by(&:error_type)
          .transform_values { |groups| groups.max_by(&:id) }
      end
    end
  end
end
