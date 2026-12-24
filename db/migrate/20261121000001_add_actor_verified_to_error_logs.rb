# frozen_string_literal: true

# Whether the name in resolved_by_name and in muted_by came from
# config.dashboard_actor, the host's own login (true), or was typed into a
# form (false).
#
# Nullable, no default: NULL is a name from before this migration. Those were
# all typed, so NULL reads as unverified, and the error page marks it so. No
# index: nothing queries by them. The assignee gets no mark: assigned_to is
# who should investigate, typed on purpose, not who acted.
#
# up/down rather than `change`: the column_exists? guards that make `up` safe
# to re-run would make a reversed `change` skip the removal.
class AddActorVerifiedToErrorLogs < ActiveRecord::Migration[7.0]
  TABLE = :rails_error_dashboard_error_logs
  COLUMNS = %i[resolved_by_verified muted_by_verified].freeze

  def up
    return unless table_exists?(TABLE)

    COLUMNS.each do |column|
      add_column TABLE, column, :boolean unless column_exists?(TABLE, column)
    end
  end

  def down
    return unless table_exists?(TABLE)

    COLUMNS.each do |column|
      remove_column TABLE, column if column_exists?(TABLE, column)
    end
  end
end
