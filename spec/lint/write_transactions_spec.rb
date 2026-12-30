# frozen_string_literal: true

require "rails_helper"
require "prism"

# hardening-1-0-rc2/REQ-130. Every write of RED's goes through
# ErrorLogsRecord.write_transaction: on SQLite before Rails 8 any other is
# refused, or stops the process, when something else is writing. A new writer
# that forgets is found here, by reading the source, on every database.
RSpec.describe "RED's writes" do
  # Methods that write, whatever they are called on. `create`, `update` and
  # `delete` are other objects' too, so those count only on a constant or a
  # record.
  let(:writes) do
    %i[transaction with_lock create! save save! update! update_all update_column update_columns update_attribute
       delete_all destroy destroy! destroy_all insert_all insert_all! upsert_all increment! decrement! toggle! touch
       find_or_create_by find_or_create_by! create_or_find_by create_or_find_by! first_or_create first_or_create!]
  end

  # Called only inside a write_transaction, by the method named.
  let(:inside_a_callers) do
    {
      "lib/rails_error_dashboard/commands/find_or_increment_error.rb" => {
        update_or_claim: 1, # from #call
        claim_conflicting_row: 1 # from #call
      },
      "lib/rails_error_dashboard/commands/flush_storm_counts.rb" => {
        claim_batch!: 1, finalize_batch!: 1, record_timing_gap!: 1, # from #apply_entries
        add_to_refusing_group: 1, add_to_open_group: 1 # from #apply_entries, by #reconcile_entry
      },
      "lib/rails_error_dashboard/commands/upsert_cascade_pattern.rb" => { write: 1 }, # from #call
      "app/models/rails_error_dashboard/event_count.rb" => { write_rows: 2, insert_with_row_alias: 1 } # from .accumulate_all
    }
  end

  # Not a write of RED's.
  let(:others) do
    {
      "app/models/rails_error_dashboard/error_logs_record.rb" => {
        write_transaction: 1, write_without_waiting_in_sqlite: 1 # what this is about
      },
      # Counts the host's users, for a statement_timeout on PostgreSQL.
      "lib/rails_error_dashboard/helpers/user_model_detector.rb" => { postgresql_count: 1 }
    }
  end

  # { method name => writes outside a write_transaction } for one file.
  def bare_writes(source)
    found = Hash.new(0)
    visit = lambda do |node, method|
      return if node.nil?

      method = node.name if node.is_a?(Prism::DefNode)
      if node.is_a?(Prism::CallNode)
        return if node.name == :write_transaction

        found[method] += 1 if write?(node)
      end
      node.compact_child_nodes.each { |child| visit.call(child, method) }
    end
    visit.call(Prism.parse(source).value, nil)
    found
  end

  def write?(node)
    # Without a receiver it is a method of the class it is in: the swallowed
    # exception tracker has an increment! that counts in memory.
    return true if writes.include?(node.name) && (node.receiver || node.name != :increment!)

    %i[create update upsert insert delete].include?(node.name) && node.receiver.is_a?(Prism::ConstantReadNode) &&
      node.receiver.name.to_s.match?(/\A(Error|Application|Storm|Event|Cascade|Diagnostic|Missing|Swallowed|RackAttackEvent)/) ||
      (node.name == :insert && node.receiver.is_a?(Prism::CallNode) && node.receiver.name == :connection)
  end

  it "all run in a write_transaction (hardening-1-0-rc2/REQ-130)" do
    root = RailsErrorDashboard::Engine.root
    files = Dir[root.join("{app,lib}/**/*.{rb,rake}")].reject { |file| file.include?("/lib/generators/") }
    found = files.to_h { |file| [ Pathname(file).relative_path_from(root).to_s, bare_writes(File.read(file)) ] }
                 .reject { |_file, methods| methods.empty? }

    expect(found).to eq(inside_a_callers.merge(others))
  end

  it "are recognised when they don't (hardening-1-0-rc2/REQ-130)" do
    source = <<~RUBY
      def bare = ErrorLog.where(id: 1).update_all(muted: true)
      def created = ErrorOccurrence.create(attrs)
      def plain = ErrorLog.transaction { error.update!(muted: true) }
      def right = ErrorLog.write_transaction { error.update!(muted: true) }
    RUBY

    expect(bare_writes(source)).to eq(bare: 1, created: 1, plain: 2)
  end
end
