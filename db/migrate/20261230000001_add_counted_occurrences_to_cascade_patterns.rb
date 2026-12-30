# frozen_string_literal: true

# What a cascade pattern's probability is a share of, and how far it is counted.
#
#   parent_occurrences  the parent's occurrences detection has judged, of which
#                       the child followed `frequency`
#   counted_until       when the last run that counted this pattern stopped
#                       judging; the next one goes on from there
#
# Before these, the probability was worked out from the parent's stored
# occurrences, which retention deletes, and a window scanned twice was counted
# twice.
#
# counted_until is nullable, with no default: NULL is a pattern 1.0.0-rc.2 or
# earlier wrote, or a process still running it during the deploy. Its figures
# can't be converted, so the error page hides it and detection starts it again
# when it finds the pair. No index: detection reads every counted pattern, and
# the page looks patterns up by their errors.
#
# up/down rather than `change`: the column_exists? guards that make `up` safe
# to re-run would make a reversed `change` skip the removal.
class AddCountedOccurrencesToCascadePatterns < ActiveRecord::Migration[7.0]
  TABLE = :rails_error_dashboard_cascade_patterns

  def up
    return unless table_exists?(TABLE)

    add_column TABLE, :parent_occurrences, :bigint, default: 0, null: false unless column_exists?(TABLE, :parent_occurrences)
    add_column TABLE, :counted_until, :datetime unless column_exists?(TABLE, :counted_until)
  end

  def down
    return unless table_exists?(TABLE)

    %i[parent_occurrences counted_until].each do |column|
      remove_column TABLE, column if column_exists?(TABLE, column)
    end
  end
end
