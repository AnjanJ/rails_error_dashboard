# frozen_string_literal: true

require "rails_helper"

# hardening-1-0-rc2/REQ-71: MySQL has no partial indexes, so 20260915000001
# skips the group-identity index there. Two captures racing on a new error can
# then open two groups, and FindOrIncrementError's RecordNotUnique retries
# never fire. 20261129000001 merges the duplicates a MySQL host already holds,
# then adds a VIRTUAL generated column holding an open group's identity (NULL
# for every other row) and a unique index on it, both online. See design.md,
# the decision for REQ-71.
#
# MySQL and MariaDB. On SQLite and PostgreSQL the migration does nothing. The
# suite migrates MySQL at boot, so each example takes the migration down first
# and leaves the schema as it found it. DDL runs outside a test transaction, as
# in the other migration specs.
RSpec.describe "AddGroupIdentityIndexOnMysql migration", type: :migration do
  self.use_transactional_tests = false

  let(:connection) { ActiveRecord::Base.connection }
  let(:table) { "rails_error_dashboard_error_logs" }
  let(:index_name) { "index_error_logs_on_group_identity" }
  let(:host_table) { "red_mysql_identity_spec_host_notes" }
  let(:base) { Time.utc(2026, 11, 20, 12) }
  let(:application) { RailsErrorDashboard::Application.find_or_create_by_name("MySQL identity spec") }

  def mysql?
    connection.adapter_name.downcase.match?(/mysql|trilogy/)
  end

  def migrate(direction)
    require Dir.glob(File.join(RailsErrorDashboard::Engine.root, "db/migrate/*_add_group_identity_index_on_mysql.rb")).first
    ActiveRecord::Migration.suppress_messages { AddGroupIdentityIndexOnMysql.new.migrate(direction) }
  ensure
    connection.schema_cache.clear!
    RailsErrorDashboard::ErrorLog.reset_column_information
  end

  # The table's columns and indexes, as the database reports them.
  def schema
    [ connection.columns(table).map { |c| [ c.name, c.sql_type ] }.sort,
      connection.indexes(table).map { |i| [ i.name, Array(i.columns), i.unique ] }.sort_by(&:first) ]
  end

  # index_name_exists? answers nil, not false, on MySQL.
  def index_names
    connection.indexes(table).map(&:name)
  end

  def applied?
    connection.column_exists?(table, :group_identity)
  end

  # Every statement that writes or changes the schema while the block runs.
  def writes_during
    writes = []
    collect = ->(*, payload) { writes << payload[:sql] if payload[:sql].match?(/\A\s*(?:DROP|CREATE|ALTER|INSERT|UPDATE|DELETE)\b/i) }
    ActiveSupport::Notifications.subscribed(collect, "sql.active_record") { yield }
    writes
  end

  def group(error_hash: "mysql-identity-hash", environment: "production", resolved: false, count: 1, at: base, last_seen: at)
    RailsErrorDashboard::ErrorLog.create!(
      application_id: application.id, error_type: "StandardError", message: "mysql identity spec",
      error_hash: error_hash, environment: environment, resolved: resolved, status: resolved ? "resolved" : "new",
      occurrence_count: count, occurred_at: at, last_seen_at: last_seen
    )
  end

  # A row exactly as given, NULLs included: create! fills in error_hash and
  # group_window.
  def raw_group(error_hash:, environment:, group_window:, resolved: false)
    RailsErrorDashboard::ErrorLog.insert_all!([ {
      application_id: application.id, error_type: "StandardError", message: "mysql identity spec",
      error_hash: error_hash, environment: environment, group_window: group_window, resolved: resolved,
      status: resolved ? "resolved" : "new", occurrence_count: 1, occurred_at: base,
      created_at: base, updated_at: base
    } ])
  end

  def clean_rows
    [ RailsErrorDashboard::CascadePattern, RailsErrorDashboard::ErrorComment, RailsErrorDashboard::ErrorOccurrenceContext,
      RailsErrorDashboard::EventCount, RailsErrorDashboard::ErrorOccurrence, RailsErrorDashboard::ErrorLog ].each(&:delete_all)
  end

  before do
    @started = schema
    migrate(:down) if mysql? && applied?
  end

  # Back to the schema the example started with, whatever the example left.
  after do
    clean_rows
    next if schema == @started

    migrate(:down) if applied?
    migrate(:up) if @started.first.any? { |name, _| name == "group_identity" }
    expect(schema).to eq(@started)
  end

  context "on MySQL" do
    before { skip "MySQL and MariaDB only" unless mysql? }

    it "refuses a second unresolved group with one identity, and allows resolved rows and rows without a hash (hardening-1-0-rc2/REQ-71)" do
      migrate(:up)

      group
      expect { group }.to raise_error(ActiveRecord::RecordNotUnique)
      expect { 2.times { group(resolved: true) } }.not_to raise_error
      expect { 2.times { raw_group(error_hash: nil, environment: "production", group_window: "2026-11-20") } }.not_to raise_error
      expect { group(environment: "staging") }.not_to raise_error
    end

    it "takes a NULL environment or window for an empty one, and keeps fields from running into each other (hardening-1-0-rc2/REQ-71)" do
      migrate(:up)

      raw_group(error_hash: "h1", environment: nil, group_window: nil)
      expect { raw_group(error_hash: "h1", environment: "", group_window: "") }.to raise_error(ActiveRecord::RecordNotUnique)

      expect {
        # Without the hash's length both are h:5:p:1:e, without the
        # environment's both are x::y.
        raw_group(error_hash: "h", environment: "p:1:e", group_window: "w")
        raw_group(error_hash: "h:5:p", environment: "e", group_window: "w")
        raw_group(error_hash: "h3", environment: "x:", group_window: "y")
        raw_group(error_hash: "h3", environment: "x", group_window: ":y")
      }.not_to raise_error
    end

    it "merges the duplicates a host already holds, with what points at them, before it adds the index (hardening-1-0-rc2/REQ-71)" do
      survivor = group(count: 2)
      first_loser = group(count: 3, at: base - 1.hour)
      second_loser = group(count: 4, last_seen: base + 1.hour)
      other = group(environment: "staging")
      bucket = base.beginning_of_hour
      occurrence = RailsErrorDashboard::ErrorOccurrence.create!(error_log_id: first_loser.id, occurred_at: base)
      RailsErrorDashboard::ErrorOccurrenceContext.create!(error_occurrence_id: occurrence.id, error_log_id: first_loser.id, created_at: base)
      RailsErrorDashboard::ErrorComment.create!(error_log_id: second_loser.id, author_name: "Ada", body: "on a duplicate")
      RailsErrorDashboard::EventCount.create!(error_log_id: first_loser.id, bucket_at: bucket, count: 40)
      RailsErrorDashboard::EventCount.create!(error_log_id: second_loser.id, bucket_at: bucket, count: 2)
      RailsErrorDashboard::EventCount.create!(error_log_id: second_loser.id, bucket_at: bucket + 15.minutes, count: 5)
      RailsErrorDashboard::EventCount.create!(error_log_id: survivor.id, bucket_at: bucket + 15.minutes, count: 1)
      RailsErrorDashboard::CascadePattern.create!(parent_error_id: first_loser.id, child_error_id: other.id)
      kept = RailsErrorDashboard::CascadePattern.create!(parent_error_id: survivor.id, child_error_id: other.id)

      migrate(:up)

      expect(index_names).to include(index_name)
      expect(RailsErrorDashboard::ErrorLog.where(environment: "production").pluck(:id)).to eq([ survivor.id ])
      expect(survivor.reload).to have_attributes(occurrence_count: 9, occurred_at: base - 1.hour, last_seen_at: base + 1.hour)
      expect(occurrence.reload.error_log_id).to eq(survivor.id)
      expect(RailsErrorDashboard::ErrorOccurrenceContext.pluck(:error_log_id)).to eq([ survivor.id ])
      expect(RailsErrorDashboard::ErrorComment.pluck(:error_log_id)).to eq([ survivor.id ])
      expect(RailsErrorDashboard::EventCount.order(:bucket_at).pluck(:error_log_id, :bucket_at, :count))
        .to eq([ [ survivor.id, bucket, 42 ], [ survivor.id, bucket + 15.minutes, 6 ] ])
      expect(RailsErrorDashboard::CascadePattern.pluck(:id)).to eq([ kept.id ])
      expect(other.reload.occurrence_count).to eq(1)
    end

    it "stops without changing a count when a table it doesn't know points at a duplicate, and finishes once nothing does (hardening-1-0-rc2/REQ-71)" do
      survivor = group(count: 2)
      first_loser = group(count: 3, at: base - 1.hour)
      group(count: 4, last_seen: base + 1.hour)
      RailsErrorDashboard::EventCount.create!(error_log_id: first_loser.id, bucket_at: base.beginning_of_hour, count: 40)
      connection.create_table(host_table) { |t| t.references :error_log, null: false, foreign_key: { to_table: table } }
      connection.execute("INSERT INTO #{host_table} (error_log_id) VALUES (#{first_loser.id})")

      expect { migrate(:up) }.to raise_error(ActiveRecord::InvalidForeignKey)
      expect(survivor.reload.occurrence_count).to eq(2)
      expect(RailsErrorDashboard::ErrorLog.where(application_id: application.id).count).to eq(3)
      expect(RailsErrorDashboard::EventCount.pluck(:error_log_id, :count)).to eq([ [ first_loser.id, 40 ] ])
      expect(index_names).not_to include(index_name)

      connection.execute("DELETE FROM #{host_table}")
      migrate(:up)

      expect(survivor.reload.occurrence_count).to eq(9)
      expect(RailsErrorDashboard::EventCount.pluck(:error_log_id, :count)).to eq([ [ survivor.id, 40 ] ])
      expect(index_names).to include(index_name)
    ensure
      connection.drop_table(host_table, if_exists: true)
    end

    it "merges the way the index compares when the columns' collation differs from the table's (hardening-1-0-rc2/REQ-71)" do
      # Case-sensitive columns under a case-insensitive table default: the
      # generated column takes the default, so the index holds "production"
      # and "Production" as one identity, which a merge by the columns misses.
      original = connection.select_one(<<~SQL)
        SELECT COLLATION_NAME AS collation, CHARACTER_MAXIMUM_LENGTH AS width FROM information_schema.COLUMNS
        WHERE TABLE_SCHEMA = DATABASE() AND TABLE_NAME = '#{table}' AND COLUMN_NAME = 'environment'
      SQL
      table_default = connection.select_value("SELECT TABLE_COLLATION FROM information_schema.TABLES WHERE TABLE_SCHEMA = DATABASE() AND TABLE_NAME = '#{table}'")
      expect(table_default).to match(/_ci\z/)
      connection.execute("ALTER TABLE #{table} MODIFY environment varchar(64) CHARACTER SET utf8mb4 COLLATE utf8mb4_bin")
      begin
        survivor = group(environment: "production", count: 2)
        group(environment: "Production", count: 3)

        migrate(:up)

        expect(index_names).to include(index_name)
        expect(RailsErrorDashboard::ErrorLog.where(application_id: application.id).pluck(:id, :occurrence_count)).to eq([ [ survivor.id, 5 ] ])
      ensure
        clean_rows
        migrate(:down) if applied?
        connection.execute("ALTER TABLE #{table} MODIFY environment varchar(#{original['width']}) COLLATE #{original['collation']}")
      end
    end

    # A deploy migrates while the old processes still capture, and a capture
    # locks the group row it increments. As in group_identity_merge_spec.rb.
    it "waits for a capture incrementing a duplicate, and keeps its count (hardening-1-0-rc2/REQ-71)" do
      survivor = group(count: 2)
      loser = group(count: 3)
      require Dir.glob(File.join(RailsErrorDashboard::Engine.root, "db/migrate/*_add_group_identity_index_on_mysql.rb")).first
      # The column first, as up adds it, so that the capture's lock is met by
      # the merge and not by the ALTER, which waits for the table instead.
      ActiveRecord::Migration.suppress_messages { AddGroupIdentityIndexOnMysql.new.send(:add_identity_column) }
      capture = ActiveRecord::Base.connection_pool.checkout
      capture.execute("BEGIN")
      capture.execute("UPDATE #{table} SET occurrence_count = occurrence_count + 10 WHERE id = #{loser.id}")

      migrating = Thread.new { ActiveRecord::Base.connection_pool.with_connection { migrate(:up) } }
      # Still running a second later: it met the capture's lock. A locking read
      # waiting on it isn't always listed in information_schema.INNODB_TRX, so
      # the thread is asked instead.
      waited = migrating.join(1).nil?
      capture.execute("COMMIT")
      finished = migrating.join(15)

      expect(waited).to be(true)
      expect(finished).not_to be_nil
      expect(RailsErrorDashboard::ErrorLog.where(application_id: application.id).pluck(:id, :occurrence_count)).to eq([ [ survivor.id, 15 ] ])
    ensure
      if capture
        # A warning, not an error, when COMMIT already ran.
        capture.execute("ROLLBACK")
        ActiveRecord::Base.connection_pool.checkin(capture)
      end
      migrating&.join(15)
    end

    it "adds the column and the index online, and Rails never writes the column (hardening-1-0-rc2/REQ-71)" do
      ddl = writes_during { migrate(:up) }.grep(/\AALTER TABLE/i)

      expect(ddl.size).to eq(2)
      expect(ddl.first).to match(/ADD COLUMN `?group_identity`?.+\bVIRTUAL\b/im)
      expect(ddl.last).to match(/ADD UNIQUE INDEX `?#{index_name}`?\s*\(`?group_identity`?\)/i)
      expect(ddl).to all(match(/ALGORITHM\s*=\s*INPLACE\s*,\s*LOCK\s*=\s*NONE/i))
      expect(RailsErrorDashboard::ErrorLog.columns_hash.fetch("group_identity")).to be_virtual

      writes = writes_during do
        error = group
        error.update!(occurrence_count: 2, last_seen_at: base + 1.minute)
        error.update!(resolved: true, status: "resolved", resolved_at: base + 2.minutes)
      end
      expect(writes.grep(/\A\s*(?:INSERT|UPDATE)\b/i).size).to be >= 3
      expect(writes.grep(/group_identity/i)).to be_empty
    end

    it "joins the existing group when FindOrIncrementError's create races one in (hardening-1-0-rc2/REQ-71)" do
      migrate(:up)
      now = Time.current
      # The same group_window as the capture's, which is stamped from now.
      existing = group(at: now)
      command = RailsErrorDashboard::Commands::FindOrIncrementError
      lookups = 0
      # The first lookup misses, as it does when another process creates the
      # group between this one's lookup and its insert.
      allow_any_instance_of(command).to receive(:find_unresolved).and_wrap_original do |original, *args|
        (lookups += 1) == 1 ? nil : original.call(*args)
      end

      found = command.call(existing.error_hash, application_id: application.id, error_type: "StandardError",
        message: "mysql identity spec", backtrace: "app/x.rb:1", occurred_at: now, environment: "production",
        error_hash: existing.error_hash)

      expect(lookups).to eq(2)
      expect(found.id).to eq(existing.id)
      expect(RailsErrorDashboard::ErrorLog.where(application_id: application.id).count).to eq(1)
      expect(existing.reload.occurrence_count).to eq(2)
    end

    it "makes the down of each migration whose column the identity reads refuse on MySQL too (hardening-1-0-rc2/REQ-71)" do
      migrate(:up)
      before_downs = schema
      # A down that got past its guard stops here instead of changing the
      # suite's database.
      %i[execute remove_column remove_columns remove_index remove_reference remove_foreign_key change_column].each do |name|
        allow(connection).to receive(name).and_raise(RuntimeError, "#{name}: the guard let the down through")
      end

      {
        "add_better_tracking_to_error_logs" => [ "AddBetterTrackingToErrorLogs", "error_hash" ],
        "add_application_to_error_logs" => [ "AddApplicationToErrorLogs", "application_id" ],
        "add_environment_to_error_logs" => [ "AddEnvironmentToErrorLogs", "environment" ]
      }.each do |file, (name, column)|
        require Dir.glob(File.join(RailsErrorDashboard::Engine.root, "db/migrate/*_#{file}.rb")).first
        expect { ActiveRecord::Migration.suppress_messages { name.constantize.new.migrate(:down) } }
          .to raise_error(ActiveRecord::MigrationError, /\A\s*#{index_name} needs #{column}, and nothing would put it back\s*\z/)
      end
      expect(schema).to eq(before_downs)
    ensure
      # The after hook may need execute to put the schema back.
      RSpec::Mocks.space.proxy_for(connection).reset
    end

    it "drops the index and the column on the way down, and keeps merged groups merged (hardening-1-0-rc2/REQ-71)" do
      survivor = group(count: 2)
      group(count: 3)
      migrate(:up)

      migrate(:down)

      expect(applied?).to be(false)
      expect(index_names).not_to include(index_name)
      expect(RailsErrorDashboard::ErrorLog.pluck(:id, :occurrence_count)).to eq([ [ survivor.id, 5 ] ])
    end
  end

  context "on SQLite and PostgreSQL" do
    before { skip "SQLite and PostgreSQL only" if mysql? }

    it "changes nothing, up or down (hardening-1-0-rc2/REQ-71)" do
      group
      group(environment: "staging")
      before_up = schema

      writes = writes_during do
        migrate(:up)
        migrate(:down)
      end

      expect(writes).to be_empty
      expect(schema).to eq(before_up)
      expect(RailsErrorDashboard::ErrorLog.count).to eq(2)
    end
  end
end
