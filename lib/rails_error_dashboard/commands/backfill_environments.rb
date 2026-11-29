# frozen_string_literal: true

module RailsErrorDashboard
  module Commands
    # Command: fill in `environment` on error logs captured before the column
    # existed, using the rails_env recorded in environment_info at capture time.
    #
    # Opt-in (rails_error_dashboard:backfill_environments). Live errors do not
    # need it — FindOrIncrementError adopts a NULL row on its next occurrence —
    # but history that never recurs would otherwise stay unbadged and
    # unfilterable forever.
    #
    # Runs in batches, one UPDATE per row: the value is inside a JSON text
    # column, so it has to be parsed in Ruby and no portable single UPDATE can
    # do it across PostgreSQL, MySQL and SQLite.
    class BackfillEnvironments
      BATCH_SIZE = 500
      COLUMN_LIMIT = 64

      def self.call(batch_size: BATCH_SIZE)
        new(batch_size: batch_size).call
      end

      def initialize(batch_size: BATCH_SIZE)
        @batch_size = batch_size
      end

      # @return [Hash] updated: rows filled in; left: rows left NULL because an
      #   open error with the same group already has that environment
      def call
        return { updated: 0, left: 0 } unless ErrorLog.column_names.include?("environment")

        updated = 0
        left = 0
        ErrorLog.where(environment: nil).where.not(environment_info: nil)
                .in_batches(of: @batch_size) do |batch|
          batch.pluck(:id, :environment_info).each do |id, raw|
            env = rails_env_from(raw)
            next if env.nil?

            changed = fill(id, env)
            changed.nil? ? left += 1 : updated += changed
          end
        end
        # Analytics groups by environment, and its result is cached.
        Services::AnalyticsCacheManager.clear if updated.positive?
        { updated: updated, left: left }
      end

      private

      # Giving an open error an environment changes its group identity, and an
      # open error may hold that identity already: pre-0.12 history, reopened,
      # keeps group_window NULL. The unique index refuses, and the row is left
      # as it is (REQ-81). A savepoint, so that on PostgreSQL the refusal can't
      # abort a transaction around the task.
      # @return [Integer, nil] rows changed, or nil when the index refused
      def fill(id, env)
        ErrorLog.transaction(requires_new: true) { ErrorLog.where(id: id, environment: nil).update_all(environment: env) }
      rescue ActiveRecord::RecordNotUnique
        nil
      end

      def rails_env_from(raw)
        parsed = JSON.parse(raw.to_s)
        return nil unless parsed.is_a?(Hash)

        value = parsed["rails_env"].to_s.strip
        value.empty? ? nil : value[0, COLUMN_LIMIT]
      rescue JSON::ParserError
        nil
      end
    end
  end
end
