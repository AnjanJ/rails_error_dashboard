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
    # Runs in batches, and in each batch one UPDATE for the rows that take the
    # same environment (hardening-1-0-rc2/REQ-98). The value is inside a JSON
    # text column, so it has to be parsed in Ruby and no portable single UPDATE
    # can do it across PostgreSQL, MySQL and SQLite.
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
          ids_by_environment = Hash.new { |ids, env| ids[env] = [] }
          batch.pluck(:id, :environment_info).each do |id, raw|
            env = rails_env_from(raw)
            ids_by_environment[env] << id if env
          end

          ids_by_environment.each do |env, ids|
            changed, refused = fill_all(ids, env)
            updated += changed
            left += refused
          end
        end
        # Analytics groups by environment, and its result is cached.
        Services::AnalyticsCacheManager.clear if updated.positive?
        { updated: updated, left: left }
      end

      private

      # The rows of a batch that take one environment, in one UPDATE. When the
      # unique index refuses it, at least one of the rows can't take the
      # environment and the savepoint has undone the others with it, so each
      # is tried on its own, as every row used to be: the ones that can are
      # filled in and the others are left.
      # @return [Array(Integer, Integer)] rows changed, rows the index refused
      def fill_all(ids, env)
        changed = fill(ids, env)
        return [ changed, 0 ] if changed
        return [ 0, 1 ] if ids.one?

        ids.each_with_object([ 0, 0 ]) do |id, counts|
          one = fill(id, env)
          one.nil? ? counts[1] += 1 : counts[0] += one
        end
      end

      # Giving an open error an environment changes its group identity, and an
      # open error may hold that identity already: pre-0.12 history, reopened,
      # keeps group_window NULL. The unique index refuses, and the row is left
      # as it is (REQ-81). A savepoint, so that on PostgreSQL the refusal can't
      # abort a transaction around the task.
      # @return [Integer, nil] rows changed, or nil when the index refused
      def fill(id, env)
        # Locked by id first: an UPDATE takes the groups as it scans them, and
        # deadlocked with a storm flush of the same ones (hardening-1-0-rc2/REQ-110).
        ErrorLog.write_transaction(requires_new: true) do
          held = ErrorLog.where(id: id, environment: nil).lock_by_id.pluck(:id)
          ErrorLog.where(id: held).update_all(environment: env)
        end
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
