# frozen_string_literal: true

require "rails_helper"

# hardening-1-0-rc2/REQ-70: before it builds the group-identity index,
# 20260915000001 merges the duplicate groups a host already holds. It used to
# move only their occurrences. A losing duplicate with a comment or a cascade
# pattern then failed the delete on a foreign key, after the survivor's count
# was summed, so each retry summed it again; event-count buckets and
# occurrence contexts were left on the deleted id. A host upgrading from
# before 20260915000001 still runs it.
#
# SQLite and PostgreSQL. MySQL builds no such index, so it merges nothing.
# DDL runs outside a test transaction, as in the other migration specs.
RSpec.describe "AddGroupIdentityUniqueIndexToErrorLogs merge", type: :migration do
  self.use_transactional_tests = false

  let(:connection) { ActiveRecord::Base.connection }
  let(:table) { "rails_error_dashboard_error_logs" }
  let(:index_name) { "index_error_logs_on_group_identity" }
  let(:expression) { "application_id, error_hash, COALESCE(environment,''), COALESCE(group_window,'')" }
  let(:host_table) { "red_merge_spec_host_notes" }
  let(:base) { Time.utc(2026, 11, 20, 12) }
  let(:application) { RailsErrorDashboard::Application.find_or_create_by_name("Merge spec") }

  def mysql?
    connection.adapter_name.downcase.match?(/mysql|trilogy/)
  end

  def postgresql?
    connection.adapter_name.downcase == "postgresql"
  end

  def migrate
    require Dir.glob(File.join(RailsErrorDashboard::Engine.root, "db/migrate/*_add_group_identity_unique_index_to_error_logs.rb")).first
    ActiveRecord::Migration.suppress_messages { AddGroupIdentityUniqueIndexToErrorLogs.new.migrate(:up) }
  end

  def index
    found = connection.indexes(table).find { |i| i.name == index_name }
    found && [ Array(found.columns).join, found.unique, found.where, !found.respond_to?(:valid?) || found.valid? ]
  end

  def group(environment: "production", count: 1, at: base, last_seen: at)
    RailsErrorDashboard::ErrorLog.create!(
      application_id: application.id, error_type: "StandardError", message: "merge spec",
      error_hash: "merge-spec-hash", environment: environment, resolved: false, status: "new",
      occurrence_count: count, occurred_at: at, last_seen_at: last_seen
    )
  end

  # A host upgrading from before 20260915000001: duplicate groups and no index.
  # The first row is the survivor.
  def duplicates_without_an_index
    connection.remove_index(table, name: index_name)
    [ group(count: 2), group(count: 3, at: base - 1.hour), group(count: 4, last_seen: base + 1.hour) ]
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

  before do
    next if mysql?

    @original = index
    expect(@original).not_to be_nil
  end

  after do
    next if mysql?

    connection.drop_table(host_table, if_exists: true)
    [ RailsErrorDashboard::CascadePattern, RailsErrorDashboard::ErrorComment, RailsErrorDashboard::ErrorOccurrenceContext,
      RailsErrorDashboard::EventCount, RailsErrorDashboard::ErrorOccurrence, RailsErrorDashboard::ErrorLog ].each(&:delete_all)
    unless index == @original
      connection.remove_index(table, name: index_name) if connection.index_name_exists?(table, index_name)
      connection.add_index(table, expression, name: index_name, unique: true, where: "resolved = false")
    end
  end

  it "moves what points at the losing duplicates to the survivor, then builds the index (hardening-1-0-rc2/REQ-70)" do
    skip "MySQL has no partial indexes" if mysql?

    survivor, first_loser, second_loser = duplicates_without_an_index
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

    migrate

    expect(index).to eq(@original)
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

  it "stops without changing a count when a table it doesn't know points at a duplicate, and finishes once nothing does (hardening-1-0-rc2/REQ-70)" do
    skip "MySQL has no partial indexes" if mysql?

    survivor, first_loser, = duplicates_without_an_index
    RailsErrorDashboard::EventCount.create!(error_log_id: first_loser.id, bucket_at: base.beginning_of_hour, count: 40)
    connection.create_table(host_table) { |t| t.references :error_log, null: false, foreign_key: { to_table: table } }
    connection.execute("INSERT INTO #{host_table} (error_log_id) VALUES (#{first_loser.id})")

    expect { migrate }.to raise_error(ActiveRecord::InvalidForeignKey)
    expect(survivor.reload.occurrence_count).to eq(2)
    expect(RailsErrorDashboard::ErrorLog.where(environment: "production").count).to eq(3)
    expect(RailsErrorDashboard::EventCount.pluck(:error_log_id, :count)).to eq([ [ first_loser.id, 40 ] ])

    connection.execute("DELETE FROM #{host_table}")
    migrate

    expect(survivor.reload.occurrence_count).to eq(9)
    expect(RailsErrorDashboard::EventCount.pluck(:error_log_id, :count)).to eq([ [ survivor.id, 40 ] ])
    expect(index).to eq(@original)
  end

  # A deploy migrates while the old processes still capture, and a capture
  # locks the group row it increments.
  it "waits for a capture incrementing a duplicate, and keeps its count (hardening-1-0-rc2/REQ-70)" do
    skip "PostgreSQL only: SQLite has one writer at a time" unless postgresql?

    survivor, first_loser, = duplicates_without_an_index
    capture = ActiveRecord::Base.connection_pool.checkout
    capture.execute("BEGIN")
    capture.execute("UPDATE #{table} SET occurrence_count = occurrence_count + 10 WHERE id = #{first_loser.id}")

    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    migrating = Thread.new { ActiveRecord::Base.connection_pool.with_connection { migrate } }
    waited = blocked_on_a_lock_within?(5)
    capture.execute("COMMIT")
    finished = migrating.join(15)
    elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started

    expect(waited).to be(true)
    expect(finished).not_to be_nil
    expect(elapsed).to be < 15
    expect(survivor.reload.occurrence_count).to eq(19)
    expect(index).to eq(@original)
  ensure
    if capture
      # A warning, not an error, when COMMIT already ran.
      capture.execute("ROLLBACK")
      ActiveRecord::Base.connection_pool.checkin(capture)
    end
    migrating&.join(15)
  end
end
