# frozen_string_literal: true

# hardening-1-0-rc2/REQ-90. An example run inside the cleaner's transaction
# must neither find nor leave RED rows committed. Rows a test commits by
# mistake (MySQL commits DDL implicitly; a thread or a second pool writes on a
# connection of its own) outlive their example and break an unrelated one
# later, in some orders only: 8ccdc73b's mysql row failed three
# flush_missing_translations examples on an application row that
# failure_log_privacy_spec.rb committed with a table rename.
#
# database_cleaner.rb runs every such example between two checks. A check that
# finds committed rows deletes them, so the next example starts clean, and
# fails this one, naming the tables. Examples that commit on purpose are
# :non_transactional or :migration, and are cleaned by deletion instead.
module CommittedRowsGuard
  class Leak < StandardError; end

  RED_TABLE = /\Arails_error_dashboard_/
  BEFORE = "before it started: an earlier example left them, or wrote them after it ended"
  AFTER = "after it ended: this example committed them"

  class << self
    def around(location)
      check!(location, BEFORE)
      begin
        yield
      rescue Exception => error # rubocop:disable Lint/RescueException
        # The example failed on its own (on MySQL, DDL takes the cleaner's
        # savepoint with it). Rows it committed still go, so the next example
        # starts clean, and the leak is reported with that failure as its cause.
        tables = (committed rescue [])
        raise if tables.empty? || error.is_a?(SignalException)

        leak!(location, AFTER, tables)
      end
      check!(location, AFTER)
    end

    # RED's tables in the primary database that hold a committed row, in one
    # query. Called outside any transaction, so it sees committed rows only.
    def committed
      ActiveRecord::Base.with_connection do |connection|
        query(connection)
      rescue ActiveRecord::StatementInvalid
        # A table a migration spec dropped or renamed since the list was read.
        @tables = nil
        query(connection)
      end
    end

    private

    def check!(location, moment)
      tables = committed
      leak!(location, moment, tables) unless tables.empty?
    end

    def leak!(location, moment, tables)
      DatabaseCleaner.clean_with(:deletion)
      raise Leak, "RED rows committed #{moment} (#{location}): #{tables.join(", ")}. " \
        "Make the group :non_transactional if it must commit, or find the write that left the transaction."
    end

    def query(connection)
      @tables ||= connection.tables.grep(RED_TABLE).sort
      return [] if @tables.empty?

      dual = connection.adapter_name.match?(/mysql|trilogy/i) ? " FROM DUAL" : ""
      connection.select_values(@tables.map { |table|
        "SELECT #{connection.quote(table)}#{dual} WHERE EXISTS (SELECT 1 FROM #{connection.quote_table_name(table)})"
      }.join(" UNION ALL "))
    end
  end
end
