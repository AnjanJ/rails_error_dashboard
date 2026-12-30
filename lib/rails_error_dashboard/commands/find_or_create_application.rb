# frozen_string_literal: true

module RailsErrorDashboard
  module Commands
    # Command: Find an existing application by name or create a new one
    # Caches application IDs (not objects) to avoid stale ActiveRecord references.
    class FindOrCreateApplication
      CACHE_PREFIX = "error_dashboard/application_id"
      CACHE_EXPIRY = 1.hour

      def self.call(name)
        new(name).call
      end

      # Creates the application, or returns the row another process stored
      # first. For a caller whose lookup failed and that found none stored: it
      # leaves the cache alone, which may be what failed
      # (hardening-1-0-rc2/REQ-112).
      def self.create(name)
        new(name).create
      end

      def initialize(name)
        @name = name
      end

      def call
        find_from_cache || find_from_database || remember(create)
      end

      # Another process can store the application between the lookup and the
      # INSERT. The unique index then refuses ours, or the uniqueness
      # validation does if it was stored a moment earlier. Theirs is the row
      # both use (hardening-1-0-rc2/REQ-112). The savepoint keeps a caller's
      # transaction usable on PostgreSQL after the refused INSERT.
      #
      # Deadlocked is MySQL's and MariaDB's, when an earlier INSERT of the name
      # was rolled back or its row deleted a moment ago: both INSERTs share the
      # lock on the old index entry, each waits for the other, and one is rolled
      # back. A caller's transaction goes with it, so only the caller can start
      # again.
      def create
        Application.transaction(requires_new: true) { Application.create!(name: @name) }
      rescue ActiveRecord::RecordNotUnique, ActiveRecord::RecordInvalid, ActiveRecord::Deadlocked => e
        raise if e.is_a?(ActiveRecord::Deadlocked) && Application.connection.transaction_open?

        stored_by_another_process || raise
      end

      private

      def cache_key
        "#{CACHE_PREFIX}/#{@name}"
      end

      def find_from_cache
        cached_id = Rails.cache.read(cache_key)
        return nil unless cached_id

        record = Application.find_by(id: cached_id)
        if record
          record
        else
          Rails.cache.delete(cache_key)
          nil
        end
      end

      def find_from_database
        found = Application.find_by(name: @name)
        found && remember(found)
      end

      # A caller's transaction on MySQL and MariaDB (REPEATABLE READ) keeps the
      # snapshot it read before the row was committed; only a locking read sees
      # past it. This spelling works on every version of both. The other
      # adapters need no lock.
      def stored_by_another_process
        scope = Application.where(name: @name)
        scope = scope.lock("LOCK IN SHARE MODE") if mysql?
        scope.first
      end

      def mysql?
        Application.connection.adapter_name.match?(/mysql|trilogy/i)
      end

      def remember(application)
        Rails.cache.write(cache_key, application.id, expires_in: CACHE_EXPIRY)
        application
      end
    end
  end
end
