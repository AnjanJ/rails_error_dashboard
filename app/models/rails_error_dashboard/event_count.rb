# frozen_string_literal: true

module RailsErrorDashboard
  # How many events with no occurrence row landed on one error group in one
  # 15-minute bucket.
  #
  # Storm protection sheds events by folding N of them into the group's
  # occurrence_count and writing no ErrorOccurrence row. That keeps the total
  # exact but leaves the events with no timestamp of their own, so a window
  # query has nothing to filter them by. This table gives them one.
  #
  # Occurrence retention (occurrence_retention_days) puts the events of the
  # occurrence rows it deletes here too, in the same transaction as the delete,
  # so they stay in every window.
  #
  # Window volume is therefore:
  #
  #   ErrorOccurrence rows in the window  +  EventCount buckets in the window
  #
  # Ordinary captures contribute the first term; shed events, and the events of
  # deleted occurrences, the second. Neither is double counted: an event is in a
  # row or a bucket, never both.
  #
  # Inherits ErrorLogsRecord so separate-database routing applies.
  class EventCount < ErrorLogsRecord
    self.table_name = "rails_error_dashboard_event_counts"

    belongs_to :error_log, class_name: "RailsErrorDashboard::ErrorLog", optional: true

    scope :in_window, ->(from, to = nil) {
      scope = where(arel_table[:bucket_at].gteq(from))
      to ? scope.where(arel_table[:bucket_at].lt(to)) : scope
    }

    # Bucket width, shared with the PRODUCER.
    #
    # This must equal CountBuffer::BUCKET_SECONDS, and there is a spec that
    # asserts it. The producer tallies 15-minute buckets precisely so that a
    # local midnight falls on a bucket EDGE in every UTC offset in use --
    # including +05:30 (Kolkata) and +05:45 (Kathmandu). Rounding those buckets
    # to the hour here destroyed exactly the property the producer paid for:
    # a storm event at 23:59:30 and one at 00:00:30 in Kolkata shared one
    # bucket, and a day's total was wrong by the whole straddle.
    BUCKET_SECONDS = Services::StormProtection::CountBuffer::BUCKET_SECONDS

    # The bucket a time belongs to, in UTC. One definition, used by the writer
    # and the readers -- a mismatch here silently splits or merges a bucket.
    # @param time [Time]
    # @return [Time]
    def self.bucket_for(time)
      time = (time || Time.current)
      Time.at((time.to_i / BUCKET_SECONDS) * BUCKET_SECONDS).utc
    end

    # Add +count+ shed events to (error_log_id, bucket_at), creating the row if
    # it is not there yet.
    #
    # For one bucket at a time; accumulate_all adds many events in one
    # statement. The UPDATE-first shape means the common case (a storm flushing
    # repeatedly into the same hour) is a single statement, and the INSERT race
    # is resolved by retrying the UPDATE once.
    #
    # Not on MySQL when the row isn't there: an UPDATE that finds none locks the
    # gap where it would go. Two flushes can both hold that gap, and then each
    # one's INSERT waits for the other (hardening-1-0-rc2/REQ-153). So there the
    # row is looked for first, with a read that locks nothing. An upsert isn't
    # enough: when the row is there, it locks the gap before it.
    #
    # @return [Symbol] :written when the bucket landed, :unavailable when the
    #   rollup is permanently unusable (no table, bad args, an adapter that
    #   refuses the statement). A TRANSIENT failure raises instead.
    #
    #   Three states, not a boolean: the caller has to tell "the bucket is
    #   permanently unavailable, degrade" from "the write failed, retry the
    #   batch". Collapsing both into false made FlushStormCounts abort the
    #   whole transaction on a host that had simply never migrated the rollup
    #   table -- rolling back the authoritative lifetime count with it.
    #
    # @param table_checked [Boolean] true when the caller has already asked
    #   table_exists? for the batch this write belongs to and it answered yes.
    #   table_exists? goes to the database every time (see there), so a caller
    #   writing many buckets asks once and says so here, instead of having
    #   every write ask again (hardening-1-0-rc2/REQ-98). A table that goes
    #   away between the check and the write still ends in :unavailable.
    # @param stored [Boolean, nil] whether stored_among found the bucket. nil
    #   has a write on MySQL look for itself.
    def self.accumulate(error_log_id:, bucket_at:, count:, table_checked: false, stored: nil)
      return :unavailable unless error_log_id && count.to_i.positive?
      return :unavailable unless table_checked || table_exists?

      bucket = bucket_for(bucket_at)
      stored = stored_among([ [ error_log_id, bucket ] ])&.any? if stored.nil?
      return :written if stored != false && add_to_bucket(error_log_id, bucket, count.to_i).positive?

      begin
        # requires_new: a failed INSERT aborts its transaction on PostgreSQL,
        # which would take the caller's surrounding transaction with it.
        write_transaction(requires_new: true) do
          create!(error_log_id: error_log_id, bucket_at: bucket, count: count.to_i)
        end
        :written
      rescue ActiveRecord::RecordNotUnique
        # Another process created the same bucket between the UPDATE and the
        # INSERT. The row exists now, so the UPDATE that missed a moment ago
        # succeeds.
        add_to_bucket(error_log_id, bucket, count.to_i).positive? ? :written : :unavailable
      end
    rescue *Commands::LogError::RETRYABLE_STORE_ERRORS => e
      # TRANSIENT: the store may be back in a moment. Do NOT swallow it.
      #
      # Returning false here let FlushStormCounts finalize its batch ledger
      # with the bucket missing, so the replay was suppressed as
      # already-applied and those events were erased from every time window --
      # permanently -- while the lifetime count stayed correct. The caller
      # turns this into an abort-and-retry of the whole batch.
      RailsErrorDashboard::Logger.debug(
        "EventCount.accumulate hit a transient failure: #{e.class} - #{e.message}"
      )
      raise
    rescue StandardError => e
      # PERMANENT: a malformed row, a missing table, an adapter that refuses
      # this statement. Retrying cannot help, and failing the flush would turn
      # a lost time bucket into a lost COUNT -- the authoritative total is
      # occurrence_count on the group, and it is already written.
      #
      # This is the only case the old comment actually described.
      RailsErrorDashboard::Logger.debug(
        "EventCount.accumulate failed permanently: #{e.class} - #{e.message}"
      )
      :unavailable
    end

    # Which of the buckets have a row, for accumulate's `stored`: one read for a
    # caller with many (hardening-1-0-rc2/REQ-98). Only MySQL needs to know, so
    # nothing is asked elsewhere.
    # @param keys [Array<Array(Integer, Time)>] error_log_id and a time in the bucket
    # @return [Set<Array(Integer, Time)>, nil] those of the keys, or nil
    def self.stored_among(keys)
      return unless connection.adapter_name.match?(/mysql|trilogy/i)

      buckets = keys.to_h { |key| [ key, [ key.first, bucket_for(key.last).to_i ] ] }
      rows = where(error_log_id: keys.map(&:first).uniq, bucket_at: keys.map { |_id, at| bucket_for(at) }.uniq)
               .pluck(:error_log_id, :bucket_at).to_set { |id, at| [ id, at.to_i ] }
      keys.select { |key| rows.include?(buckets[key]) }.to_set
    rescue *Commands::LogError::RETRYABLE_STORE_ERRORS
      raise
    rescue StandardError
      nil # accumulate meets what is wrong again, and says so
    end

    # @return [Integer] rows updated: 0 when the bucket has no row yet
    def self.add_to_bucket(error_log_id, bucket, count)
      write_transaction(single_statement: true) do
        where(error_log_id: error_log_id, bucket_at: bucket)
          .update_all([ "count = count + ?, updated_at = ?", count, Time.current ])
      end
    end
    private_class_method :add_to_bucket

    # Adds many events to their buckets in ONE statement, creating the rows
    # that are not there yet and adding to the ones that are
    # (hardening-1-0-rc2/REQ-119). All of them land or none does. The statement
    # carries one row for each bucket, so a caller with many events passes them
    # a batch at a time.
    #
    # It doesn't ask whether the table is there: that is a catalog query each
    # time, so the caller asks table_exists? once for its whole pass.
    #
    # @param events [Array<Array(Integer, Time)>] each event's error_log_id and
    #   the time it happened
    # @return [Symbol] :written or :unavailable, as for accumulate. A TRANSIENT
    #   failure raises, as there.
    def self.accumulate_all(events)
      return :unavailable if events.empty? || events.any? { |error_log_id, _at| error_log_id.nil? }

      now = Time.current
      # Tallied by bucket first: a statement that names one bucket twice is
      # refused by PostgreSQL. Sorted, so two writers that share buckets lock
      # them in the same order.
      rows = events.map { |error_log_id, at| [ error_log_id, bucket_for(at) ] }.tally.sort
        .map do |(error_log_id, bucket_at), count|
          { error_log_id: error_log_id, bucket_at: bucket_at, count: count, created_at: now, updated_at: now }
        end

      write_transaction(single_statement: true) { write_rows(rows) }
      :written
    rescue *Commands::LogError::RETRYABLE_STORE_ERRORS => e
      RailsErrorDashboard::Logger.debug(
        "EventCount.accumulate_all hit a transient failure: #{e.class} - #{e.message}"
      )
      raise
    rescue StandardError => e
      RailsErrorDashboard::Logger.debug(
        "EventCount.accumulate_all failed permanently: #{e.class} - #{e.message}"
      )
      :unavailable
    end

    # The one statement of accumulate_all, in the form the server takes. What
    # differs is how each names the row that couldn't be inserted:
    #
    # - PostgreSQL and SQLite call it "excluded". The stored count carries the
    #   table's name because PostgreSQL finds a bare "count" ambiguous here.
    # - MySQL, from 8.0.19 on, takes an alias for it (insert_with_row_alias).
    # - MariaDB and older MySQL read it with VALUES().
    def self.write_rows(rows)
      return insert_with_row_alias(rows) if row_alias_supported?

      if connection.supports_insert_conflict_target?
        upsert_all(rows, on_duplicate: Arel.sql(add_to_stored_sql { |column| "excluded.#{column}" }),
                         unique_by: %i[error_log_id bucket_at], returning: false)
      else
        # No conflict target here: any unique index will do.
        upsert_all(rows, on_duplicate: Arel.sql(add_to_stored_sql { |column| "VALUES(#{column})" }), returning: false)
      end
    end
    private_class_method :write_rows

    # MySQL 8.0.20 deprecates VALUES() in an upsert and warns on each one, and
    # a host whose db_warnings_action is :raise would get no retention at all.
    # upsert_all can't send the alias: given SQL of ours for the update, Rails
    # leaves the alias out of the statement. So this one is written here, with
    # every value cast by its column and quoted by the connection, as Rails does.
    def self.insert_with_row_alias(rows)
      columns = rows.first.keys
      values = rows.map do |row|
        "(#{columns.map { |column| connection.quote(type_for_attribute(column).serialize(row[column])) }.join(", ")})"
      end
      new_row = connection.quote_table_name("new_events")

      connection.insert(
        "INSERT INTO #{quoted_table_name} (#{columns.map { |column| connection.quote_column_name(column) }.join(", ")}) " \
        "VALUES #{values.join(", ")} AS #{new_row} " \
        "ON DUPLICATE KEY UPDATE #{add_to_stored_sql { |column| "#{new_row}.#{column}" }}",
        "#{name} Bulk Upsert"
      )
    end
    private_class_method :insert_with_row_alias

    def self.row_alias_supported?
      connection.adapter_name.match?(/mysql|trilogy/i) && !connection.mariadb? &&
        connection.database_version >= "8.0.19"
    end
    private_class_method :row_alias_supported?

    # What to do with a bucket that already has a row. The block names a quoted
    # column of the row that couldn't be inserted.
    def self.add_to_stored_sql
      count = connection.quote_column_name("count")
      updated_at = connection.quote_column_name("updated_at")
      "#{count} = #{quoted_table_name}.#{count} + #{yield count}, #{updated_at} = #{yield updated_at}"
    end
    private_class_method :add_to_stored_sql

    # Whether the rollup table is usable.
    #
    # A transient connection failure here is NOT "the table does not exist":
    # swallowing it returned false before any write was attempted, so a storm
    # flush reported success with no bucket written, and EventVolume silently
    # dropped the bucket term from its reads. Let the transient class through
    # so the caller can retry; only a genuinely absent table returns false.
    def self.table_exists?
      connection.table_exists?(table_name)
    rescue *Commands::LogError::RETRYABLE_STORE_ERRORS
      raise
    rescue StandardError
      false
    end
  end
end
