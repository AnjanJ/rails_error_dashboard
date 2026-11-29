# frozen_string_literal: true

# Build the group-identity index again when a failed build left it invalid or
# left none.
#
# 20260915000001 builds index_error_logs_on_group_identity with CREATE INDEX
# CONCURRENTLY on PostgreSQL. When that build fails (a duplicate that raced in,
# a lock or statement timeout, a cancelled deploy), PostgreSQL keeps an
# invalid index under that name. The index then stops nothing, and a second
# run of 20260915000001 sees the name and skips it, so the race the index
# exists to stop is back. Hosts that ran 20260915000001 never run it again,
# which is why this is a new migration.
#
# A build that fails before PostgreSQL registers the index (a lock timeout
# while it waits for the table, a deploy killed meanwhile) leaves no index at
# all. That is the state this migration's own build can leave, so a missing
# index is treated like an invalid one.
#
# On PostgreSQL, when the index is invalid or missing: merge the duplicate
# groups, drop the index if there is one and build it, both concurrently.
# Otherwise, and on every other database, it does nothing.
#
# The merge is 20260915000001's, copied because a migration can't rely on
# another migration's class, and extended. An invalid index may have sat for
# months, so a losing duplicate can have comments, occurrence contexts, event
# counts and cascade patterns as well as occurrences, and two of those tables
# have foreign keys. Each group merges in its own transaction, so a failure
# changes no count and the next run can start again. After a failure at any
# step the index is invalid or missing, and the next db:migrate repairs it.
class RepairGroupIdentityIndex < ActiveRecord::Migration[7.0]
  # CONCURRENTLY can't run inside a transaction.
  disable_ddl_transaction!

  TABLE = :rails_error_dashboard_error_logs
  INDEX = "index_error_logs_on_group_identity"
  # As in 20260915000001.
  EXPRESSION = "application_id, error_hash, COALESCE(environment,''), COALESCE(group_window,'')"

  def up
    return unless postgresql?
    return unless table_exists?(TABLE)
    return if index_valid?

    deduplicate_existing_groups!

    remove_index TABLE, name: INDEX, algorithm: :concurrently if index_name_exists?(TABLE, INDEX)
    add_index TABLE, EXPRESSION, name: INDEX, unique: true,
              where: "resolved = false", algorithm: :concurrently
  end

  # Nothing to take away. The index is 20260915000001's, and this migration
  # only made it valid; putting an invalid one back would bring the race back.
  # Merged duplicates stay merged, as they do after 20260915000001.
  def down
  end

  private

  # true only for an index that exists and is valid: none gives nil.
  def index_valid?
    connection.select_value(<<~SQL) == true
      SELECT ix.indisvalid
      FROM pg_index ix
      JOIN pg_class i ON i.oid = ix.indexrelid
      JOIN pg_class t ON t.oid = ix.indrelid
      JOIN pg_namespace n ON n.oid = t.relnamespace
      WHERE i.relname = #{connection.quote(INDEX)}
        AND t.relname = #{connection.quote(TABLE.to_s)}
        AND n.nspname = ANY (current_schemas(false))
    SQL
  end

  def deduplicate_existing_groups!
    duplicate_keys.each do |application_id, error_hash, env_key, window_key|
      # '' is the COALESCE stand-in for NULL (see duplicate_keys).
      environment = env_key.presence
      group_window = window_key.presence

      scope = ErrorLogRow.where(application_id: application_id, error_hash: error_hash, resolved: false)
      scope = environment.nil? ? scope.where(environment: nil) : scope.where(environment: environment)
      scope = group_window.nil? ? scope.where(group_window: nil) : scope.where(group_window: group_window)

      merged = ErrorLogRow.transaction(requires_new: true) { merge_group!(scope) }
      say "merged #{merged[:losers]} duplicate group(s) into error log #{merged[:survivor]}", true if merged
    end
  end

  # The rows are locked: a capture that increments one of them during a
  # deploy finishes first, and its count is in the sum.
  def merge_group!(scope)
    rows = scope.order(:id).lock.to_a
    return if rows.size < 2

    survivor = rows.first
    loser_ids = rows[1..].map(&:id)

    move_dependents!(survivor.id, loser_ids)

    updates = { occurrence_count: rows.sum { |r| r.occurrence_count.to_i } }
    first_seen = rows.filter_map(&:occurred_at).min
    last_seen = rows.filter_map { |r| r.last_seen_at || r.occurred_at }.max
    updates[:occurred_at] = first_seen if first_seen
    updates[:last_seen_at] = last_seen if last_seen
    ErrorLogRow.where(id: survivor.id).update_all(updates)
    ErrorLogRow.where(id: loser_ids).delete_all

    { survivor: survivor.id, losers: loser_ids.size }
  end

  def move_dependents!(survivor_id, loser_ids)
    [ OccurrenceRow, CommentRow, OccurrenceContextRow ].each do |model|
      model.where(error_log_id: loser_ids).update_all(error_log_id: survivor_id) if table_exists?(model.table_name)
    end

    merge_event_counts!(survivor_id, loser_ids) if table_exists?(EventCountRow.table_name)

    # Derived from occurrences, which now belong to the survivor: the cascade
    # detection job builds them again.
    if table_exists?(CascadePatternRow.table_name)
      CascadePatternRow.where(parent_error_id: loser_ids).or(CascadePatternRow.where(child_error_id: loser_ids)).delete_all
    end
  end

  # One bucket per group and time (a unique index), so the losers' counts are
  # added to the survivor's bucket for the same time instead of moved.
  def merge_event_counts!(survivor_id, loser_ids)
    table = connection.quote_table_name(EventCountRow.table_name)
    now = connection.quote(Time.now.utc)
    ids = loser_ids.map { |id| connection.quote(id) }.join(", ")

    connection.execute(<<~SQL)
      INSERT INTO #{table} (error_log_id, bucket_at, count, created_at, updated_at)
      SELECT #{connection.quote(survivor_id)}, bucket_at, SUM(count), #{now}, #{now}
      FROM #{table}
      WHERE error_log_id IN (#{ids})
      GROUP BY bucket_at
      ON CONFLICT (error_log_id, bucket_at)
      DO UPDATE SET count = #{table}.count + EXCLUDED.count, updated_at = EXCLUDED.updated_at
    SQL
    EventCountRow.where(error_log_id: loser_ids).delete_all
  end

  # As in 20260915000001: COALESCE mirrors the index expression, so NULL rows
  # count as one group, and '' means NULL in what it returns.
  def duplicate_keys
    connection.select_rows(<<~SQL)
      SELECT application_id,
             error_hash,
             COALESCE(environment, '') AS env_key,
             COALESCE(group_window, '') AS window_key
      FROM #{connection.quote_table_name(TABLE.to_s)}
      WHERE resolved = false
      GROUP BY application_id, error_hash, COALESCE(environment, ''), COALESCE(group_window, '')
      HAVING COUNT(*) > 1
    SQL
  end

  def postgresql?
    connection.adapter_name.downcase == "postgresql"
  end

  # Bare AR classes: the gem's real models carry callbacks, default scopes and
  # a possibly separate connection. A migration must see the tables it is
  # migrating, exactly as they are on disk right now.
  class ErrorLogRow < ActiveRecord::Base
    self.table_name = "rails_error_dashboard_error_logs"
    self.inheritance_column = nil
  end

  class OccurrenceRow < ActiveRecord::Base
    self.table_name = "rails_error_dashboard_error_occurrences"
    self.inheritance_column = nil
  end

  class CommentRow < ActiveRecord::Base
    self.table_name = "rails_error_dashboard_error_comments"
    self.inheritance_column = nil
  end

  class OccurrenceContextRow < ActiveRecord::Base
    self.table_name = "rails_error_dashboard_error_occurrence_contexts"
    self.inheritance_column = nil
  end

  class EventCountRow < ActiveRecord::Base
    self.table_name = "rails_error_dashboard_event_counts"
    self.inheritance_column = nil
  end

  class CascadePatternRow < ActiveRecord::Base
    self.table_name = "rails_error_dashboard_cascade_patterns"
    self.inheritance_column = nil
  end
end
