# frozen_string_literal: true

require "rails_helper"
require "support/lock_race"

# hardening-1-0-rc2/REQ-122. A storm flush reopens a resolved group whose
# identity an open group already holds: groups from before group_window existed
# keep it NULL, and the unique index folds NULL into one bucket. The open group
# hasn't been seen for a day, so the flush doesn't count on it, and the reopen
# is refused. The refusal is a retryable store error, so it rolled back the
# whole chunk, up to 100 groups, on every attempt.
RSpec.describe RailsErrorDashboard::Commands::FlushStormCounts, "reopening a group whose identity an open group holds" do
  let(:logs) { RailsErrorDashboard::ErrorLog }
  let(:generator) { RailsErrorDashboard::Services::ErrorHashGenerator }
  let(:application) do
    RailsErrorDashboard::Application.find_or_create_by_name(RailsErrorDashboard.resolved_application_name)
  end
  let(:environment) { RailsErrorDashboard.configuration.current_environment }

  before do
    RailsErrorDashboard.reset_configuration!
    allow(RailsErrorDashboard::Services::ErrorBroadcaster).to receive(:available?).and_return(false)
    application
  end

  after { RailsErrorDashboard.reset_configuration! }

  def hash_of(identity) = generator.complete(identity, application.id)

  def entry(identity, v1: nil)
    now = Time.current.iso8601
    {
      "error_class" => "ReopenError", "message" => "reopen", "first_app_frame" => "app/models/order.rb",
      "controller_name" => "orders", "action_name" => "show", "count" => 5,
      "first_seen_at" => now, "last_seen_at" => now, "opaque_identity" => identity, "opaque_identity_v1" => v1
    }.compact
  end

  # A group from before group_window existed, last seen `days` ago.
  def legacy_group(identity, days:, **columns)
    logs.create!(
      application_id: application.id, error_type: "ReopenError", message: "reopen", error_hash: hash_of(identity),
      environment: environment, occurred_at: days.days.ago, first_seen_at: days.days.ago, last_seen_at: days.days.ago,
      occurrence_count: 1, resolved: true, status: "resolved", resolved_at: 1.day.ago
    ).tap { |group| group.update_columns(group_window: nil, **columns) }
  end

  # An open group nothing has counted on for days, and a resolved one with the
  # same identity.
  def colliding_groups(identity, **resolved_columns)
    [ legacy_group(identity, days: 3, resolved: false, status: "new", resolved_at: nil),
      legacy_group(identity, days: 5, **resolved_columns) ]
  end

  def state_of(*groups) = groups.map { |group| logs.where(id: group.id).pick(:status, :resolved, :occurrence_count) }

  def flush(*entries) = described_class.call(entries: entries, batch_id: "reopening")

  it "stores the counts on the open group, and the rest of the chunk's too (hardening-1-0-rc2/REQ-122)" do
    open_group, resolved_group = colliding_groups("a")

    result = flush(entry("a"), entry("b"), entry("c"))

    expect(result).to include(success: true, reconciled: 15, failed: 0)
    expect(state_of(open_group, resolved_group)).to eq([ [ "new", false, 6 ], [ "resolved", true, 1 ] ])
    expect(open_group.reload.last_seen_at).to be_within(5.seconds).of(Time.current)
    expect(logs.where(error_hash: [ hash_of("b"), hash_of("c") ]).pluck(:occurrence_count)).to eq([ 5, 5 ])
    # The time buckets follow the counts.
    expect(RailsErrorDashboard::EventCount.where(error_log_id: open_group.id).sum(:count)).to eq(5)
    expect(RailsErrorDashboard::EventCount.where(error_log_id: resolved_group.id)).to be_empty
  end

  it "stores them when the resolved group would take the entry's environment (hardening-1-0-rc2/REQ-122)" do
    open_group, resolved_group = colliding_groups("a", environment: nil)

    expect(flush(entry("a"))).to include(success: true, reconciled: 5, failed: 0)
    expect(state_of(open_group, resolved_group)).to eq([ [ "new", false, 6 ], [ "resolved", true, 1 ] ])
    expect(resolved_group.reload.environment).to be_nil
  end

  it "moves the open group to the current hash when both are found by the v1 hash (hardening-1-0-rc2/REQ-122)" do
    open_group, resolved_group = colliding_groups("v1")

    expect(flush(entry("v2", v1: "v1"))).to include(success: true, reconciled: 5, failed: 0)
    expect(state_of(open_group, resolved_group)).to eq([ [ "new", false, 6 ], [ "resolved", true, 1 ] ])
    expect(logs.where(id: [ open_group.id, resolved_group.id ]).order(:id).pluck(:error_hash)).to eq([ hash_of("v2"), hash_of("v1") ])
  end

  # The suite's own transaction gives every nested one a savepoint. A caller's
  # does not: a refused UPDATE outside a savepoint would end it on PostgreSQL,
  # and leave the count on the resolved group elsewhere.
  it "leaves a caller's open transaction usable (hardening-1-0-rc2/REQ-122)" do
    open_group, resolved_group = colliding_groups("a")

    result = logs.transaction { flush(entry("a")).tap { application.update!(description: "after") } }

    expect(result).to include(success: true, reconciled: 5, failed: 0)
    expect(state_of(open_group, resolved_group)).to eq([ [ "new", false, 6 ], [ "resolved", true, 1 ] ])
    expect(application.reload.description).to eq("after")
  end

  # REQ-110: a group the chunk writes to is one it locked with the others. One
  # restart finds them all, however many the chunk has.
  it "starts the chunk over once, and holds every such open group then (hardening-1-0-rc2/REQ-122)" do
    names = Array.new(described_class::CHUNK_ATTEMPTS + 2) { |index| "group-#{index}" }
    groups = names.map { |name| colliding_groups(name) }
    command = described_class.new(entries: names.map { |name| entry(name) }, batch_id: "reopening")
    held = []
    allow(command).to receive(:hold_groups).and_wrap_original do |original, *args|
      original.call(*args)
    ensure
      held << command.instance_variable_get(:@held)
    end

    expect(command.call).to include(success: true, reconciled: 5 * names.size, failed: 0)
    expect(held.size).to eq(2)
    expect(held.last).to include(*groups.flatten.map(&:id))
    expect(state_of(*groups.map(&:first)).uniq).to eq([ [ "new", false, 6 ] ])
  end

  # On MySQL, an open group committed after the chunk's first read is one its
  # snapshot can't show, though the index refuses the reopen for it.
  it "starts over when it can't see the open group yet (hardening-1-0-rc2/REQ-122)" do
    open_group, = colliding_groups("a")
    asked = 0
    allow(RailsErrorDashboard::Queries::UnresolvedTwin).to receive(:call).and_wrap_original do |original, group|
      asked += 1
      asked == 1 ? nil : original.call(group)
    end

    expect(flush(entry("a"))).to include(success: true, reconciled: 5, failed: 0)
    expect(asked).to be > 1
    expect(open_group.reload.occurrence_count).to eq(6)
  end

  describe "beside a batch delete of both groups", :non_transactional do
    self.use_transactional_tests = false

    before do
      unless logs.connection.adapter_name.downcase == "postgresql"
        skip "PostgreSQL only: the interleaving is read from pg_stat_activity"
      end
    end

    # The flush holds the resolved group when the delete takes the open one,
    # which has the lower id, and waits for the resolved one.
    it "lets both finish, and stores every count (hardening-1-0-rc2/REQ-122)" do
      groups = colliding_groups("a")
      table = Regexp.escape(logs.table_name)

      flushed, deleted = LockRace.between(
        -> { flush(entry("a"), entry("b")) },
        -> { RailsErrorDashboard::Commands::BatchDeleteErrors.call(groups.map(&:id)) },
        pausing_after: /\ASELECT .*"#{table}".* FOR NO KEY UPDATE/m
      )

      expect(flushed).to include(success: true, reconciled: 10, failed: 0)
      expect(deleted).to include(success: true, count: 2, errors: [])
      expect(logs.pluck(:occurrence_count)).to eq([ 5, 5 ])
    end
  end
end
