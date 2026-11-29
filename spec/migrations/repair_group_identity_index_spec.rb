# frozen_string_literal: true

require "rails_helper"

# hardening-1-0-rc2/REQ-48: a CREATE INDEX CONCURRENTLY that fails leaves an
# invalid index named index_error_logs_on_group_identity behind, and
# 20260915000001 skips any index with that name, so the race the index stops
# comes back. 20261121000002 rebuilds it, after merging the duplicates the
# build tripped over. An invalid index stops nothing, so by the time a host
# upgrades those duplicates may have comments, contexts and event counts.
# A build that fails before PostgreSQL registers the index (a lock timeout
# while it waits for the table) leaves none, so a missing index is built too.
#
# PostgreSQL only: SQLite has no concurrent build and MySQL has no such index.
# DDL runs outside a test transaction, as in the other migration specs.
RSpec.describe "RepairGroupIdentityIndex migration", type: :migration do
  self.use_transactional_tests = false

  let(:connection) { ActiveRecord::Base.connection }
  let(:table) { "rails_error_dashboard_error_logs" }
  let(:index_name) { "index_error_logs_on_group_identity" }
  let(:expression) { "application_id, error_hash, COALESCE(environment,''), COALESCE(group_window,'')" }
  let(:host_table) { "red_repair_spec_host_notes" }
  let(:base) { Time.utc(2026, 11, 20, 12) }
  let(:application) { RailsErrorDashboard::Application.find_or_create_by_name("Repair spec") }

  def postgresql?
    connection.adapter_name.downcase == "postgresql"
  end

  def repair
    require Dir.glob(File.join(RailsErrorDashboard::Engine.root, "db/migrate/*_repair_group_identity_index.rb")).first
    ActiveRecord::Migration.suppress_messages { RepairGroupIdentityIndex.new.migrate(:up) }
  end

  def index_state
    connection.select_one(<<~SQL)
      SELECT ix.indexrelid::bigint AS oid, ix.indisvalid AS valid, pg_get_indexdef(ix.indexrelid) AS definition
      FROM pg_index ix JOIN pg_class i ON i.oid = ix.indexrelid
      WHERE i.relname = '#{index_name}'
    SQL
  end

  def writes_during
    writes = []
    collect = ->(*, payload) { writes << payload[:sql] if payload[:sql].match?(/\A\s*(?:DROP|CREATE|ALTER|INSERT|UPDATE|DELETE|REINDEX)\b/i) }
    ActiveSupport::Notifications.subscribed(collect, "sql.active_record") { yield }
    writes
  end

  def group(environment: "production", count: 1, at: base, last_seen: at)
    RailsErrorDashboard::ErrorLog.create!(
      application_id: application.id, error_type: "StandardError", message: "repair spec",
      error_hash: "repair-spec-hash", environment: environment, resolved: false, status: "new",
      occurrence_count: count, occurred_at: at, last_seen_at: last_seen
    )
  end

  def blocked_on_a_lock_within?(seconds)
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + seconds
    loop do
      waiting = connection.select_value("SELECT count(*) FROM pg_stat_activity WHERE wait_event_type = 'Lock' AND datname = current_database()")
      return true if waiting.positive?
      return false if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline

      sleep 0.05
    end
  end

  # The first row is the survivor.
  def duplicates_without_an_index
    connection.remove_index(table, name: index_name)
    [ group(count: 2), group(count: 3, at: base - 1.hour), group(count: 4, last_seen: base + 1.hour) ]
  end

  # The state REQ-48 is about, made the way production makes it: a concurrent
  # build that trips over duplicates.
  def duplicates_behind_a_failed_build
    rows = duplicates_without_an_index
    expect {
      connection.add_index(table, expression, name: index_name, unique: true, where: "resolved = false", algorithm: :concurrently)
    }.to raise_error(ActiveRecord::RecordNotUnique)
    expect(index_state).to include("valid" => false)
    rows
  end

  before do
    next unless postgresql?

    connection.execute("SET statement_timeout = '60s'")
    @original = index_state
    expect(@original).to include("valid" => true)
  end

  after do
    next unless postgresql?

    connection.execute("DROP TABLE IF EXISTS #{host_table}")
    [ RailsErrorDashboard::CascadePattern, RailsErrorDashboard::ErrorComment, RailsErrorDashboard::ErrorOccurrenceContext,
      RailsErrorDashboard::EventCount, RailsErrorDashboard::ErrorOccurrence, RailsErrorDashboard::ErrorLog ].each(&:delete_all)
    # A valid index with another definition would become the next example's baseline.
    state = index_state
    unless state && state["valid"] && state["definition"] == @original&.fetch("definition")
      connection.execute("DROP INDEX IF EXISTS #{index_name}")
      connection.add_index(table, expression, name: index_name, unique: true, where: "resolved = false")
    end
    connection.execute("RESET statement_timeout")
    connection.execute("RESET lock_timeout")
  end

  it "rebuilds an index a failed concurrent build left invalid, merging the duplicates that failed it (hardening-1-0-rc2/REQ-48)" do
    skip "PostgreSQL only" unless postgresql?

    survivor, = duplicates_behind_a_failed_build
    elsewhere = group(environment: "staging")

    repair

    expect(index_state).to include("valid" => true, "definition" => @original["definition"])
    expect(RailsErrorDashboard::ErrorLog.where(environment: "production").pluck(:id)).to eq([ survivor.id ])
    expect(survivor.reload).to have_attributes(occurrence_count: 9, occurred_at: base - 1.hour, last_seen_at: base + 1.hour)
    expect(elsewhere.reload.occurrence_count).to eq(1)
    expect { group }.to raise_error(ActiveRecord::RecordNotUnique)
  end

  it "moves what points at the losing duplicates to the survivor (hardening-1-0-rc2/REQ-48)" do
    skip "PostgreSQL only" unless postgresql?

    survivor, first_loser, second_loser = duplicates_behind_a_failed_build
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

    repair

    expect(index_state).to include("valid" => true)
    expect(occurrence.reload.error_log_id).to eq(survivor.id)
    expect(RailsErrorDashboard::ErrorOccurrenceContext.pluck(:error_log_id)).to eq([ survivor.id ])
    expect(RailsErrorDashboard::ErrorComment.pluck(:error_log_id)).to eq([ survivor.id ])
    expect(RailsErrorDashboard::EventCount.order(:bucket_at).pluck(:error_log_id, :bucket_at, :count))
      .to eq([ [ survivor.id, bucket, 42 ], [ survivor.id, bucket + 15.minutes, 6 ] ])
    # Cascade patterns are rebuilt from the occurrences, which now belong to the survivor.
    expect(RailsErrorDashboard::CascadePattern.pluck(:id)).to eq([ kept.id ])
  end

  it "rebuilds an index marked invalid, concurrently, and changes nothing when run again (hardening-1-0-rc2/REQ-48)" do
    skip "PostgreSQL only" unless postgresql?

    connection.execute("UPDATE pg_index SET indisvalid = false WHERE indexrelid = '#{index_name}'::regclass")
    expect(index_state).to include("valid" => false)

    first_run = writes_during { repair }
    rebuilt = index_state
    second_run = writes_during { repair }

    expect(rebuilt).to include("valid" => true, "definition" => @original["definition"])
    expect(rebuilt["oid"]).not_to eq(@original["oid"])
    expect(first_run).to include(a_string_matching(/\ADROP INDEX CONCURRENTLY/), a_string_matching(/\ACREATE UNIQUE INDEX CONCURRENTLY/))
    expect(second_run).to be_empty
    expect(index_state).to eq(rebuilt)
  end

  it "stops without changing a count when a table it doesn't know points at a duplicate, and finishes once nothing does (hardening-1-0-rc2/REQ-48)" do
    skip "PostgreSQL only" unless postgresql?

    survivor, first_loser, = duplicates_behind_a_failed_build
    RailsErrorDashboard::EventCount.create!(error_log_id: first_loser.id, bucket_at: base.beginning_of_hour, count: 40)
    connection.execute("CREATE TABLE #{host_table} (id bigserial PRIMARY KEY, error_log_id bigint NOT NULL REFERENCES #{table} (id))")
    connection.execute("INSERT INTO #{host_table} (error_log_id) VALUES (#{first_loser.id})")

    expect { repair }.to raise_error(ActiveRecord::InvalidForeignKey)
    expect(survivor.reload.occurrence_count).to eq(2)
    expect(RailsErrorDashboard::ErrorLog.where(environment: "production").count).to eq(3)
    expect(RailsErrorDashboard::EventCount.pluck(:error_log_id, :count)).to eq([ [ first_loser.id, 40 ] ])
    # Still there and still invalid, so the next db:migrate tries again.
    expect(index_state).to include("valid" => false)

    connection.execute("DELETE FROM #{host_table}")
    repair

    expect(survivor.reload.occurrence_count).to eq(9)
    expect(RailsErrorDashboard::EventCount.pluck(:error_log_id, :count)).to eq([ [ survivor.id, 40 ] ])
    expect(index_state).to include("valid" => true)
  end

it "builds the index when there is none, merging duplicates first (hardening-1-0-rc2/REQ-48)" do
  skip "PostgreSQL only" unless postgresql?

  survivor, = duplicates_without_an_index
  expect(index_state).to be_nil

  repair

  expect(index_state).to include("valid" => true, "definition" => @original["definition"])
  expect(RailsErrorDashboard::ErrorLog.where(environment: "production").pluck(:id)).to eq([ survivor.id ])
  expect(survivor.reload.occurrence_count).to eq(9)
end

# Another session takes the table's lock just after the repair's drop, the
# way a VACUUM, an ANALYZE or another index build would, and the build gives
# up on the lock timeout before PostgreSQL has registered the index.
it "finishes on the next run when its build fails after the drop and leaves no index (hardening-1-0-rc2/REQ-48)" do
  skip "PostgreSQL only" unless postgresql?

  survivor, = duplicates_behind_a_failed_build
  blocker = ActiveRecord::Base.connection_pool.checkout
  locked = false
  take_the_table = lambda do |*, payload|
    next if locked || !payload[:sql].start_with?("DROP INDEX CONCURRENTLY")

    blocker.execute("BEGIN")
    blocker.execute("LOCK TABLE #{table} IN SHARE UPDATE EXCLUSIVE MODE")
    locked = true
  end
  connection.execute("SET lock_timeout = '300ms'")

  ActiveSupport::Notifications.subscribed(take_the_table, "sql.active_record") do
    expect { repair }.to raise_error(ActiveRecord::LockWaitTimeout)
  end
  expect(locked).to be(true)
  expect(index_state).to be_nil

  blocker.execute("ROLLBACK")
  connection.execute("RESET lock_timeout")
  repair

  expect(index_state).to include("valid" => true, "definition" => @original["definition"])
  expect(survivor.reload.occurrence_count).to eq(9)
ensure
  if blocker
    # A warning, not an error, when ROLLBACK already ran.
    blocker.execute("ROLLBACK")
    ActiveRecord::Base.connection_pool.checkin(blocker)
  end
end

  # A deploy migrates while the old processes still capture, and a capture
  # locks the group row it increments.
  it "waits for a capture incrementing a duplicate, and keeps its count (hardening-1-0-rc2/REQ-48)" do
    skip "PostgreSQL only" unless postgresql?

    survivor, first_loser, = duplicates_behind_a_failed_build
    capture = ActiveRecord::Base.connection_pool.checkout
    capture.execute("BEGIN")
    capture.execute("UPDATE #{table} SET occurrence_count = occurrence_count + 10 WHERE id = #{first_loser.id}")

    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    migrating = Thread.new { ActiveRecord::Base.connection_pool.with_connection { repair } }
    waited = blocked_on_a_lock_within?(5)
    capture.execute("COMMIT")
    finished = migrating.join(15)
    elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started

    expect(waited).to be(true)
    expect(finished).not_to be_nil
    expect(elapsed).to be < 15
    expect(survivor.reload.occurrence_count).to eq(19)
    expect(index_state).to include("valid" => true)
  ensure
    if capture
      # A warning, not an error, when COMMIT already ran.
      capture.execute("ROLLBACK")
      ActiveRecord::Base.connection_pool.checkin(capture)
    end
    migrating&.join(15)
  end

  it "does nothing on SQLite and MySQL (hardening-1-0-rc2/REQ-48)" do
    skip "PostgreSQL repairs the index" if postgresql?

    indexes = connection.indexes(table).map(&:name)

    expect(writes_during { repair }).to be_empty
    expect(connection.indexes(table).map(&:name)).to eq(indexes)
  end
end
