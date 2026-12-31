# frozen_string_literal: true

module RailsErrorDashboard
  module Commands
    # Command: Find an existing application by name or create a new one.
    #
    # The one lookup everything RED files under an application uses: captures,
    # the storm flush, the crash import and the diagnostic dumps. By name, in the
    # database, and never through Rails.cache (hardening-1-0-rc2/REQ-112). A
    # cached id saved no query (the row was read again by it), was wrong when
    # another database had cached it or the row had been renamed, and made a
    # capture depend on the host's cache: one that raised lost it, and one that
    # hung was waited for on the request. The name has a unique index.
    #
    # Losing the race to create the name is handled here. Any other failure of
    # the database reaches the caller at once: asking again would wait for a
    # starved pool twice (hardening-1-0-rc2/REQ-21).
    class FindOrCreateApplication
      def self.call(name = RailsErrorDashboard.resolved_application_name)
        new(name).call
      end

      def initialize(name)
        @name = name
      end

      def call
        Application.find_by(name: @name) || create
      end

      private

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
        Application.write_transaction(requires_new: true) { Application.create!(name: @name) }
      rescue ActiveRecord::RecordNotUnique, ActiveRecord::RecordInvalid, ActiveRecord::Deadlocked => e
        raise if e.is_a?(ActiveRecord::Deadlocked) && Application.connection.transaction_open?

        stored_by_another_process || raise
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
    end
  end
end
