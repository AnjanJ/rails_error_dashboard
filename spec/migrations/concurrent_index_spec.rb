# frozen_string_literal: true

require "rails_helper"
require "prism"

# hardening-1-0-rc2/REQ-49: a migration added after 1.0.0-rc.1 that indexes an
# existing RED table builds the index concurrently on PostgreSQL. A plain
# CREATE INDEX holds a lock that blocks every write to the table, captures
# included, for as long as the build takes on a host's biggest table.
#
# Concurrently means `disable_ddl_transaction!` and either an `algorithm:`
# whose value has `:concurrently` in it, or raw SQL saying CONCURRENTLY. SQLite
# and MySQL raise on `algorithm: :concurrently`, so a migration for all three
# writes `algorithm: (:concurrently if postgresql?)`. A plain add_index in the
# other branch of an if fails here on purpose: that form can't be told apart
# from a forgotten one.
RSpec.describe "Index migrations after 1.0.0-rc.1" do
  def self.last_in_rc1 = 20261015000002

  def nodes(node)
    [ node, *node.compact_child_nodes.flat_map { |child| nodes(child) } ]
  end

  # A literal table name, a constant assigned one in the file, or nil.
  def table_name(node, constants)
    case node
    when Prism::SymbolNode, Prism::StringNode then node.unescaped
    when Prism::ConstantReadNode then constants[node.name]
    end
  end

  def keyword(call, key)
    hashes = call.arguments&.arguments&.grep(Prism::KeywordHashNode) || []
    hashes.flat_map(&:elements).find { |pair| pair.key.is_a?(Prism::SymbolNode) && pair.key.unescaped == key }&.value
  end

  def text(node)
    case node
    when Prism::StringNode then node.unescaped
    when Prism::InterpolatedStringNode then node.parts.map { |part| text(part) || "?" }.join
    end
  end

  # What stops the migration in `source` from building its indexes concurrently.
  def problems(source)
    all = nodes(Prism.parse(source).value)
    calls = all.grep(Prism::CallNode)
    constants = all.grep(Prism::ConstantWriteNode).to_h { |write| [ write.name, table_name(write.value, {}) ] }
    created = calls.select { |call| call.name == :create_table }.map { |call| table_name(call.arguments&.arguments&.first, constants) }

    found = []
    calls.select { |call| call.name == :add_index }.each do |call|
      table = table_name(call.arguments&.arguments&.first, constants)
      next if table && created.include?(table)

      concurrent = keyword(call, "algorithm").then { |value| value && nodes(value).grep(Prism::SymbolNode).any? { |symbol| symbol.unescaped == "concurrently" } }
      found << (concurrent ? :concurrent : "add_index on #{table || 'a table'} without algorithm: :concurrently")
    end

    # A part of an interpolated string is read with the whole string.
    parts = all.grep(Prism::InterpolatedStringNode).flat_map(&:parts)
    strings = all.reject { |node| parts.any? { |part| part.equal?(node) } }
    strings.filter_map { |node| text(node) }.each do |sql|
      next unless (index = sql.match(/\bCREATE\s+(?:UNIQUE\s+)?INDEX\b(?<rest>.*)/im))

      table = index[:rest][/\bON\s+"?(\w+)"?/i, 1]
      next if table && created.include?(table)

      found << (index[:rest].match?(/\A\s*CONCURRENTLY\b/i) ? :concurrent : "CREATE INDEX on #{table || 'a table'} without CONCURRENTLY")
    end

    if found.include?(:concurrent) && calls.none? { |call| call.name == :disable_ddl_transaction! }
      found << "a concurrent index without disable_ddl_transaction!"
    end
    found - [ :concurrent ]
  end

  it "finds nothing in the migrations added since rc.1 (hardening-1-0-rc2/REQ-49)" do
    newer = Dir[RailsErrorDashboard::Engine.root.join("db/migrate/*.rb")].select do |file|
      File.basename(file)[/\A\d+/].to_i > self.class.last_in_rc1
    end

    expect(newer.map { |file| File.basename(file)[/\A\d+/] }).to include("20261121000002")
    expect(newer.to_h { |file| [ File.basename(file), problems(File.read(file)) ] }.reject { |_, found| found.empty? }).to be_empty
  end

  it "catches a plain add_index on an existing table (hardening-1-0-rc2/REQ-49)" do
    expect(problems(<<~RUBY)).to eq([ "add_index on rails_error_dashboard_error_logs without algorithm: :concurrently" ])
      class AddThingIndex < ActiveRecord::Migration[7.0]
        disable_ddl_transaction!

        def up
          add_index :rails_error_dashboard_error_logs, :thing
        end
      end
    RUBY
  end

  it "catches a concurrent add_index inside the migration's transaction (hardening-1-0-rc2/REQ-49)" do
    expect(problems(<<~RUBY)).to eq([ "a concurrent index without disable_ddl_transaction!" ])
      class AddThingIndex < ActiveRecord::Migration[7.0]
        def up
          add_index :rails_error_dashboard_error_logs, :thing, algorithm: :concurrently
        end
      end
    RUBY
  end

  it "catches raw SQL that builds an index without CONCURRENTLY (hardening-1-0-rc2/REQ-49)" do
    expect(problems(<<~RUBY)).to eq([ "CREATE INDEX on rails_error_dashboard_error_logs without CONCURRENTLY" ])
      class AddThingIndex < ActiveRecord::Migration[7.0]
        disable_ddl_transaction!

        def up
          execute <<~SQL
            CREATE INDEX IF NOT EXISTS index_error_logs_on_thing
            ON rails_error_dashboard_error_logs (thing)
          SQL
        end
      end
    RUBY
  end

  it "catches a plain add_index in the other branch of an if (hardening-1-0-rc2/REQ-49)" do
    expect(problems(<<~RUBY)).to eq([ "add_index on rails_error_dashboard_error_logs without algorithm: :concurrently" ])
      class AddThingIndex < ActiveRecord::Migration[7.0]
        disable_ddl_transaction!
        TABLE = :rails_error_dashboard_error_logs

        def up
          if postgresql?
            add_index TABLE, :thing, algorithm: :concurrently
          else
            add_index TABLE, :thing
          end
        end
      end
    RUBY
  end

  it "accepts concurrent builds, including one chosen per database (hardening-1-0-rc2/REQ-49)" do
    expect(problems(<<~RUBY)).to be_empty
      class AddThingIndexes < ActiveRecord::Migration[7.0]
        disable_ddl_transaction!
        TABLE = :rails_error_dashboard_error_logs

        def up
          add_index TABLE, :thing, algorithm: :concurrently
          add_index TABLE, :other, algorithm: (:concurrently if postgresql?)
          execute "CREATE UNIQUE INDEX CONCURRENTLY index_error_logs_on_third ON rails_error_dashboard_error_logs (third)"
        end
      end
    RUBY
  end

  it "leaves an index on a table the same migration creates alone (hardening-1-0-rc2/REQ-49)" do
    expect(problems(<<~RUBY)).to be_empty
      class CreateThings < ActiveRecord::Migration[7.0]
        TABLE = :rails_error_dashboard_things

        def up
          create_table TABLE do |t|
            t.string :name
          end
          add_index TABLE, :name
          execute "CREATE INDEX index_things_on_lower_name ON rails_error_dashboard_things (lower(name))"
        end
      end
    RUBY
  end
end
