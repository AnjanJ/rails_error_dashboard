# frozen_string_literal: true

require "rails_helper"
require "prism"

# hardening-1-0-rc2/REQ-49: a migration added after 1.0.0-rc.1 that indexes an
# existing RED table builds the index concurrently on PostgreSQL, and with
# ALGORITHM=INPLACE, LOCK=NONE on MySQL. A plain CREATE INDEX holds a lock that
# blocks every write to the table, captures included, for as long as the build
# takes on a host's biggest table; MySQL, left to choose, may copy the table or
# take a shared lock instead, which blocks writes the same way.
#
# Concurrently means `disable_ddl_transaction!` and either an `algorithm:`
# whose value has `:concurrently` in it, or raw SQL saying CONCURRENTLY.
#
# Rails' add_index on MySQL can say ALGORITHM but not LOCK, so an add_index on
# an existing table must be out of MySQL's reach: inside `if postgresql?` or
# `unless mysql?` (sqlite? counts as not MySQL), or after `return if mysql?`
# or `return unless postgresql?` in the same method. `algorithm: (:concurrently
# if postgresql?)` on its own runs on MySQL, without either clause, and fails
# here. On MySQL the index goes in raw SQL, `ALTER TABLE ... ADD INDEX ...,
# ALGORITHM=INPLACE, LOCK=NONE`, which MySQL refuses rather than build any
# other way. A plain add_index in the other branch of an if fails here on
# purpose: that form can't be told apart from a forgotten one.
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

  # A bare call to one of the adapter predicates.
  def adapter_check?(node, *names)
    node.is_a?(Prism::CallNode) && node.receiver.nil? && node.arguments.nil? && names.include?(node.name)
  end

  def not_mysql = %i[postgresql? sqlite?]

  # `return if mysql?` or `return unless postgresql?` (or sqlite?).
  def leaves_mysql?(statement)
    return false unless statement.is_a?(Prism::IfNode) || statement.is_a?(Prism::UnlessNode)

    body = statement.statements&.body
    return false unless body&.size == 1 && body.first.is_a?(Prism::ReturnNode)

    statement.is_a?(Prism::IfNode) ? adapter_check?(statement.predicate, :mysql?) : adapter_check?(statement.predicate, *not_mysql)
  end

  # Every add_index call, each with whether MySQL can't reach it.
  def add_index_reach(node, out_of_reach = false, found = [])
    case node
    when Prism::CallNode
      found << [ node, out_of_reach ] if node.name == :add_index
      node.compact_child_nodes.each { |child| add_index_reach(child, out_of_reach, found) }
    when Prism::StatementsNode
      node.body.each do |statement|
        add_index_reach(statement, out_of_reach, found)
        out_of_reach ||= leaves_mysql?(statement)
      end
    when Prism::IfNode
      add_index_reach(node.predicate, out_of_reach, found)
      add_index_reach(node.statements, out_of_reach || adapter_check?(node.predicate, *not_mysql), found) if node.statements
      add_index_reach(node.subsequent, out_of_reach || adapter_check?(node.predicate, :mysql?), found) if node.subsequent
    when Prism::UnlessNode
      add_index_reach(node.predicate, out_of_reach, found)
      add_index_reach(node.statements, out_of_reach || adapter_check?(node.predicate, :mysql?), found) if node.statements
      add_index_reach(node.else_clause, out_of_reach || adapter_check?(node.predicate, *not_mysql), found) if node.else_clause
    else
      node.compact_child_nodes.each { |child| add_index_reach(child, out_of_reach, found) }
    end
    found
  end

  # What stops the migration in `source` from building its indexes concurrently
  # on PostgreSQL and online on MySQL.
  def problems(source)
    root = Prism.parse(source).value
    all = nodes(root)
    calls = all.grep(Prism::CallNode)
    constants = all.grep(Prism::ConstantWriteNode).to_h { |write| [ write.name, table_name(write.value, {}) ] }
    created = calls.select { |call| call.name == :create_table }.map { |call| table_name(call.arguments&.arguments&.first, constants) }

    found = []
    add_index_reach(root).each do |call, out_of_reach|
      table = table_name(call.arguments&.arguments&.first, constants)
      next if table && created.include?(table)

      concurrent = keyword(call, "algorithm").then { |value| value && nodes(value).grep(Prism::SymbolNode).any? { |symbol| symbol.unescaped == "concurrently" } }
      found << (concurrent ? :concurrent : "add_index on #{table || 'a table'} without algorithm: :concurrently")
      found << "add_index on #{table || 'a table'} that MySQL can run" unless out_of_reach
    end

    # A part of an interpolated string is read with the whole string.
    parts = all.grep(Prism::InterpolatedStringNode).flat_map(&:parts)
    strings = all.reject { |node| parts.any? { |part| part.equal?(node) } }
    strings.filter_map { |node| text(node) }.each do |sql|
      if (index = sql.match(/\bCREATE\s+(?:UNIQUE\s+)?INDEX\b(?<rest>.*)/im))
        table = index[:rest][/\bON\s+"?(\w+)"?/i, 1]
        unless table && created.include?(table)
          found << (index[:rest].match?(/\A\s*CONCURRENTLY\b/i) ? :concurrent : "CREATE INDEX on #{table || 'a table'} without CONCURRENTLY")
        end
      end

      # MySQL's online build. An interpolated table name reads as "?".
      next unless (alter = sql.match(/\bALTER\s+TABLE\s+`?(?<table>[\w?]+)`?(?<rest>.*)/im))
      next unless alter[:rest].match?(/\bADD\s+(?:UNIQUE\s+)?(?:INDEX|KEY)\b/i)
      next if created.include?(alter[:table])

      online = alter[:rest].match?(/\bALGORITHM\s*=\s*INPLACE\b/i) && alter[:rest].match?(/\bLOCK\s*=\s*NONE\b/i)
      found << "ALTER TABLE ... ADD INDEX on #{alter[:table] == '?' ? 'a table' : alter[:table]} without ALGORITHM=INPLACE, LOCK=NONE" unless online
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
          return if mysql?

          add_index :rails_error_dashboard_error_logs, :thing
        end
      end
    RUBY
  end

  it "catches a concurrent add_index inside the migration's transaction (hardening-1-0-rc2/REQ-49)" do
    expect(problems(<<~RUBY)).to eq([ "a concurrent index without disable_ddl_transaction!" ])
      class AddThingIndex < ActiveRecord::Migration[7.0]
        def up
          return unless postgresql?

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

  it "catches a plain add_index in the other branch of an if, which MySQL runs (hardening-1-0-rc2/REQ-49)" do
    expected = [ "add_index on rails_error_dashboard_error_logs without algorithm: :concurrently",
                 "add_index on rails_error_dashboard_error_logs that MySQL can run" ]
    expect(problems(<<~RUBY)).to eq(expected)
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

  it "accepts concurrent builds MySQL can't reach, including one chosen per database (hardening-1-0-rc2/REQ-49)" do
    expect(problems(<<~RUBY)).to be_empty
      class AddThingIndexes < ActiveRecord::Migration[7.0]
        disable_ddl_transaction!
        TABLE = :rails_error_dashboard_error_logs

        def up
          return if mysql?

          add_index TABLE, :thing, algorithm: :concurrently
          add_index TABLE, :other, algorithm: (:concurrently if postgresql?)
          execute "CREATE UNIQUE INDEX CONCURRENTLY index_error_logs_on_third ON rails_error_dashboard_error_logs (third)"
        end
      end
    RUBY
  end

  it "catches an add_index that MySQL can run, because Rails can't say LOCK=NONE there (hardening-1-0-rc2/REQ-49)" do
    expect(problems(<<~RUBY)).to eq([ "add_index on rails_error_dashboard_error_logs that MySQL can run" ])
      class AddThingIndex < ActiveRecord::Migration[7.0]
        disable_ddl_transaction!

        def up
          add_index :rails_error_dashboard_error_logs, :thing, algorithm: (:concurrently if postgresql?)
        end
      end
    RUBY
  end

  it "accepts an add_index behind each of the four guards (hardening-1-0-rc2/REQ-49)" do
    expect(problems(<<~RUBY)).to be_empty
      class AddThingIndexes < ActiveRecord::Migration[7.0]
        disable_ddl_transaction!
        TABLE = :rails_error_dashboard_error_logs

        def up
          if postgresql?
            add_index TABLE, :one, algorithm: :concurrently
          end
          unless mysql?
            add_index TABLE, :two, algorithm: (:concurrently if postgresql?)
          end
        end

        def change_three
          return unless postgresql?

          add_index TABLE, :three, algorithm: :concurrently
        end

        def change_four
          return if mysql?

          add_index TABLE, :four, algorithm: (:concurrently if postgresql?)
        end
      end
    RUBY
  end

  it "doesn't count a guard in another method (hardening-1-0-rc2/REQ-49)" do
    expect(problems(<<~RUBY)).to eq([ "add_index on rails_error_dashboard_error_logs that MySQL can run" ])
      class AddThingIndex < ActiveRecord::Migration[7.0]
        disable_ddl_transaction!

        def up
          return unless postgresql?

          build
        end

        def build
          add_index :rails_error_dashboard_error_logs, :thing, algorithm: :concurrently
        end
      end
    RUBY
  end

  it "doesn't take any other early return for a guard (hardening-1-0-rc2/REQ-49)" do
    expect(problems(<<~RUBY)).to eq([ "add_index on rails_error_dashboard_error_logs that MySQL can run" ])
      class AddThingIndex < ActiveRecord::Migration[7.0]
        disable_ddl_transaction!

        def up
          return if index_exists?(:rails_error_dashboard_error_logs, :thing)

          add_index :rails_error_dashboard_error_logs, :thing, algorithm: (:concurrently if postgresql?)
        end
      end
    RUBY
  end

  it "catches a MySQL ALTER TABLE ... ADD INDEX without ALGORITHM=INPLACE, LOCK=NONE (hardening-1-0-rc2/REQ-49)" do
    message = "ALTER TABLE ... ADD INDEX on rails_error_dashboard_error_logs without ALGORITHM=INPLACE, LOCK=NONE"
    alter = ->(clauses) { <<~RUBY }
      class AddThingIndex < ActiveRecord::Migration[7.0]
        def up
          return unless mysql?

          execute "ALTER TABLE rails_error_dashboard_error_logs ADD UNIQUE INDEX index_error_logs_on_thing (thing)#{clauses}"
        end
      end
    RUBY

    expect(problems(alter.call(""))).to eq([ message ])
    expect(problems(alter.call(", ALGORITHM=INPLACE"))).to eq([ message ])
    expect(problems(alter.call(", LOCK=NONE"))).to eq([ message ])
    expect(problems(alter.call(", ALGORITHM=INPLACE, LOCK=NONE"))).to be_empty
  end

  it "catches 20261129000001 with either clause taken out of its index build (hardening-1-0-rc2/REQ-49)" do
    source = File.read(Dir.glob(RailsErrorDashboard::Engine.root.join("db/migrate/20261129000001_*.rb").to_s).first)
    build = '(#{column}), ALGORITHM=INPLACE, LOCK=NONE"'
    expect(source.scan(build).size).to eq(1)

    [ '(#{column}), LOCK=NONE"', '(#{column}), ALGORITHM=INPLACE"' ].each do |broken|
      expect(problems(source.sub(build) { broken })).to eq([ "ALTER TABLE ... ADD INDEX on a table without ALGORITHM=INPLACE, LOCK=NONE" ])
    end
  end

  it "catches 20261121000002 without the postgresql? guard that keeps its add_index off MySQL (hardening-1-0-rc2/REQ-49)" do
    source = File.read(Dir.glob(RailsErrorDashboard::Engine.root.join("db/migrate/20261121000002_*.rb").to_s).first)
    guard = "    return unless postgresql?\n"
    expect(source.scan(guard).size).to eq(1)

    expect(problems(source.sub(guard) { "" })).to eq([ "add_index on rails_error_dashboard_error_logs that MySQL can run" ])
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
