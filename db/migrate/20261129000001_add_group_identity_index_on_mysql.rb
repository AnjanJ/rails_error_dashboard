# frozen_string_literal: true

# The group-identity unique index on MySQL: at most one unresolved group per
# application, error hash, environment and group window.
#
# 20260915000001 builds index_error_logs_on_group_identity as a partial index
# (WHERE resolved = false) on PostgreSQL and SQLite. MySQL has no partial
# indexes, so it skipped the index there: two captures racing on a new error
# could open two groups, and FindOrIncrementError's RecordNotUnique retries
# never fired. A MySQL host may hold such duplicates already.
#
# On MySQL and MariaDB this adds a VIRTUAL generated column, group_identity,
# holding an open group's identity and NULL for every other row, and a unique
# index on it under the same name. NULL is never a duplicate, so resolved rows
# and rows without a hash are not constrained, as with the partial index. Each
# field is length-prefixed so none can run into the next, and a NULL
# environment or window counts as an empty one, as in 20260915000001's
# COALESCE. The column follows the table's default collation, which on MySQL
# is usually case-insensitive, as RED's own lookups there are.
#
# Three steps, each skipped when already done, so a re-run after a failure
# finishes the job:
#   1. add the column;
#   2. merge the duplicates, found by the column itself so that they compare
#      the way the index will: the column takes the table's default collation,
#      which can differ from the collations of the columns it reads;
#   3. add the index.
# Both ALTERs say ALGORITHM=INPLACE, LOCK=NONE, so MySQL refuses rather than
# copy the table or block writes. A capture that opens a duplicate between
# steps 2 and 3 makes the index build fail on 1062; the next db:migrate merges
# it.
#
# Rails never writes a generated column, so captures, updates and resolves
# work as before. On SQLite and PostgreSQL this migration does nothing.
class AddGroupIdentityIndexOnMysql < ActiveRecord::Migration[7.0]
  TABLE = :rails_error_dashboard_error_logs
  COLUMN = "group_identity"
  INDEX = "index_error_logs_on_group_identity"

  # The columns the identity reads besides application_id and resolved.
  IDENTITY_COLUMNS = %w[error_hash environment group_window].freeze

  def up
    return unless mysql?
    return unless table_exists?(TABLE)

    add_identity_column unless column_exists?(TABLE, COLUMN)
    deduplicate_existing_groups!
    add_identity_index unless index_name_exists?(TABLE, INDEX)
  end

  # Merged groups stay merged, as after 20260915000001: the losing rows are
  # gone. The column and the index can go.
  def down
    return unless mysql?
    return unless table_exists?(TABLE)

    execute "ALTER TABLE #{table} DROP INDEX #{connection.quote_column_name(INDEX)}, ALGORITHM=INPLACE, LOCK=NONE" if index_name_exists?(TABLE, INDEX)
    execute "ALTER TABLE #{table} DROP COLUMN #{column}, ALGORITHM=INPLACE, LOCK=NONE" if column_exists?(TABLE, COLUMN)
    ErrorLogRow.reset_column_information
  end

  private

  def add_identity_column
    execute <<~SQL.squish
      ALTER TABLE #{table}
      ADD COLUMN #{column} varchar(#{identity_width}) AS (#{identity_expression}) VIRTUAL,
      ALGORITHM=INPLACE, LOCK=NONE
    SQL
    ErrorLogRow.reset_column_information
  end

  def add_identity_index
    execute "ALTER TABLE #{table} ADD UNIQUE INDEX #{connection.quote_column_name(INDEX)} (#{column}), ALGORITHM=INPLACE, LOCK=NONE"
  end

  def identity_expression
    hash, environment, window = IDENTITY_COLUMNS.map { |name| connection.quote_column_name(name) }
    "CASE WHEN resolved = 0 AND #{hash} IS NOT NULL THEN CONCAT_WS(':', application_id, " \
      "CHAR_LENGTH(#{hash}), #{hash}, CHAR_LENGTH(COALESCE(#{environment}, '')), COALESCE(#{environment}, ''), " \
      "COALESCE(#{window}, '')) END"
  end

  # Wide enough for the widest identity the table's columns can make, so the
  # value is never too long for its column: their widths, plus 40 for the
  # application id (at most 20 characters), two lengths and five separators.
  def identity_width
    limits = connection.columns(TABLE).select { |c| IDENTITY_COLUMNS.include?(c.name) }.map(&:limit)
    raise ActiveRecord::MigrationError, "#{TABLE} lacks one of #{IDENTITY_COLUMNS.join(', ')}" unless limits.size == IDENTITY_COLUMNS.size && limits.all?

    limits.sum + 40
  end

  def deduplicate_existing_groups!
    duplicate_groups.each do |identity, ids|
      # Read again under the lock: a row resolved meanwhile has left the group.
      scope = ErrorLogRow.where(id: ids).where(COLUMN => identity)

      # One transaction per group, so a failure changes no count and a re-run
      # starts again.
      merged = ErrorLogRow.transaction(requires_new: true) { merge_group!(scope) }
      say "merged #{merged[:losers]} duplicate group(s) into error log #{merged[:survivor]}", true if merged
    end
  end

  # The rows of every identity that more than one row holds, matched by the
  # column's own comparison: "Production" and "production" are one identity
  # under a case-insensitive collation.
  def duplicate_groups
    connection.select_rows(<<~SQL).group_by(&:first).transform_values { |pairs| pairs.map(&:last) }
      SELECT duplicates.identity, logs.id
      FROM #{table} logs
      JOIN (
        SELECT #{column} AS identity
        FROM #{table}
        WHERE #{column} IS NOT NULL
        GROUP BY #{column}
        HAVING COUNT(*) > 1
      ) duplicates ON logs.#{column} = duplicates.identity
    SQL
  end

  # From here to merge_event_counts!, as in 20260915000001 (REQ-70): a
  # migration can't rely on another migration's class.

  # The rows are locked: a capture that increments one of them during a deploy
  # finishes first, and its count is in the sum.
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

  # Comments, occurrences and cascade patterns have foreign keys to the losers.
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

  # One bucket per group and time (a unique index), so a loser's count is added
  # to the survivor's bucket for the same time instead of moved.
  def merge_event_counts!(survivor_id, loser_ids)
    count = connection.quote_column_name("count")
    EventCountRow.where(error_log_id: loser_ids).order(:id).each do |bucket|
      kept = EventCountRow.where(error_log_id: survivor_id, bucket_at: bucket.bucket_at).pick(:id)
      if kept
        EventCountRow.where(id: kept).update_all("#{count} = #{count} + #{bucket.read_attribute('count').to_i}")
        EventCountRow.where(id: bucket.id).delete_all
      else
        EventCountRow.where(id: bucket.id).update_all(error_log_id: survivor_id)
      end
    end
  end

  def table
    connection.quote_table_name(TABLE.to_s)
  end

  def column
    connection.quote_column_name(COLUMN)
  end

  def mysql?
    connection.adapter_name.downcase.match?(/mysql|trilogy/)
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
