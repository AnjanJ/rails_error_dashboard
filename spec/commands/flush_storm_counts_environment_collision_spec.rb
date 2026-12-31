# frozen_string_literal: true

require "rails_helper"
require "support/lock_race"

# hardening-1-0-rc2/REQ-125. A storm flush counts on an open group that has no
# environment, and gives it the entry's. Another open group may hold the
# identity that makes: groups from before group_window existed keep it NULL,
# and the unique index folds NULL into one bucket. That one hasn't been seen
# for a day, so the flush didn't pick it, and the index refuses the UPDATE. The
# refusal is a retryable store error, so it rolled back the whole chunk, up to
# 100 groups, on every attempt.
RSpec.describe RailsErrorDashboard::Commands::FlushStormCounts, "giving a group an environment whose identity an open group holds" do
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
      "error_class" => "AdoptError", "message" => "adopt", "first_app_frame" => "app/models/order.rb",
      "controller_name" => "orders", "action_name" => "show", "count" => 5,
      "first_seen_at" => now, "last_seen_at" => now, "opaque_identity" => identity, "opaque_identity_v1" => v1
    }.compact
  end

  # An open group from before group_window existed.
  def legacy_group(identity, seen:, **columns)
    logs.create!(
      application_id: application.id, error_type: "AdoptError", message: "adopt", error_hash: hash_of(identity),
      environment: environment, occurred_at: 5.days.ago, first_seen_at: 5.days.ago, last_seen_at: seen,
      occurrence_count: 1, resolved: false, status: "new"
    ).tap { |group| group.update_columns(group_window: nil, **columns) }
  end

  # The open group holding the identity, which nothing has counted on for days,
  # and the one with no environment, which the flush picks.
  def colliding_groups(identity, **columns)
    [ legacy_group(identity, seen: 3.days.ago),
      legacy_group(identity, seen: 1.hour.ago, environment: nil, **columns) ]
  end

  def state_of(*groups) = groups.map { |group| logs.where(id: group.id).pick(:status, :environment, :occurrence_count) }

  def flush(*entries) = described_class.call(entries: entries, batch_id: "adopting")

  def expect_counted_on_holder(holder, without, status: "new")
    expect(state_of(holder, without)).to eq([ [ "new", environment, 6 ], [ status, nil, 1 ] ])
  end

  it "stores the counts on the group holding it, and the rest of the chunk's too (hardening-1-0-rc2/REQ-125)" do
    holder, without = colliding_groups("a")

    result = flush(entry("a"), entry("b"), entry("c"))

    expect(result).to include(success: true, reconciled: 15, failed: 0)
    expect_counted_on_holder(holder, without)
    expect(holder.reload.last_seen_at).to be_within(5.seconds).of(Time.current)
    expect(without.reload.last_seen_at).to be_within(5.seconds).of(1.hour.ago)
    expect(logs.where(error_hash: [ hash_of("b"), hash_of("c") ]).pluck(:occurrence_count)).to eq([ 5, 5 ])
    # The time buckets follow the counts.
    expect(RailsErrorDashboard::EventCount.where(error_log_id: holder.id).sum(:count)).to eq(5)
    expect(RailsErrorDashboard::EventCount.where(error_log_id: without.id)).to be_empty
  end

  it "still gives the group the environment when no group holds the identity (hardening-1-0-rc2/REQ-125)" do
    without = legacy_group("a", seen: 1.hour.ago, environment: nil)

    expect(flush(entry("a"))).to include(success: true, reconciled: 5, failed: 0)
    expect(state_of(without)).to eq([ [ "new", environment, 6 ] ])
  end

  # The same day's group_window instead of two NULLs.
  it "stores them when both groups were opened on one day (hardening-1-0-rc2/REQ-125)" do
    groups = colliding_groups("a")
    logs.where(id: groups.map(&:id)).update_all(group_window: 5.days.ago.utc.strftime("%Y-%m-%d"))

    expect(flush(entry("a"))).to include(success: true, reconciled: 5, failed: 0)
    expect_counted_on_holder(*groups)
  end

  # A capture does the same with these two groups (REQ-80).
  it "stores them when the group with no environment is won't fix (hardening-1-0-rc2/REQ-125)" do
    groups = colliding_groups("a", status: "wont_fix")

    expect(flush(entry("a"))).to include(success: true, reconciled: 5, failed: 0)
    expect_counted_on_holder(*groups, status: "wont_fix")
  end

  it "moves the group holding it to the current hash when both are found by the v1 hash (hardening-1-0-rc2/REQ-125)" do
    holder, without = colliding_groups("v1")

    expect(flush(entry("v2", v1: "v1"))).to include(success: true, reconciled: 5, failed: 0)
    expect_counted_on_holder(holder, without)
    expect([ holder, without ].map { |group| group.reload.error_hash }).to eq([ hash_of("v2"), hash_of("v1") ])
  end

  # The suite's own transaction gives every nested one a savepoint. A caller's
  # does not: a refused UPDATE outside a savepoint would end it on PostgreSQL.
  it "leaves a caller's open transaction usable (hardening-1-0-rc2/REQ-125)" do
    groups = colliding_groups("a")

    result = logs.transaction { flush(entry("a")).tap { application.update!(description: "after") } }

    expect(result).to include(success: true, reconciled: 5, failed: 0)
    expect_counted_on_holder(*groups)
    expect(application.reload.description).to eq("after")
  end

  # REQ-110: a group the chunk writes to is one it locked with the others. One
  # restart finds them all, however many the chunk has.
  it "starts the chunk over once, and holds every such group then (hardening-1-0-rc2/REQ-125)" do
    names = Array.new(described_class::CHUNK_ATTEMPTS + 2) { |index| "group-#{index}" }
    groups = names.map { |name| colliding_groups(name) }
    command = described_class.new(entries: names.map { |name| entry(name) }, batch_id: "adopting")
    held = []
    allow(command).to receive(:hold_groups).and_wrap_original do |original, *args|
      original.call(*args)
    ensure
      held << command.instance_variable_get(:@held)
    end

    expect(command.call).to include(success: true, reconciled: 5 * names.size, failed: 0)
    expect(held.size).to eq(2)
    expect(held.last).to include(*groups.flatten.map(&:id))
    groups.each { |pair| expect_counted_on_holder(*pair) }
  end

  # On MySQL, a group committed after the chunk's first read is one its
  # snapshot can't show, though the index refuses the UPDATE for it.
  it "starts over when it can't see the group holding it yet (hardening-1-0-rc2/REQ-125)" do
    groups = colliding_groups("a")
    asked = 0
    allow(RailsErrorDashboard::Queries::UnresolvedTwin).to receive(:call).and_wrap_original do |original, group|
      asked += 1
      asked == 1 ? nil : original.call(group)
    end

    expect(flush(entry("a"))).to include(success: true, reconciled: 5, failed: 0)
    expect(asked).to be > 1
    expect_counted_on_holder(*groups)
  end

  describe "beside a batch delete of both groups", :non_transactional do
    self.use_transactional_tests = false

    before do
      unless logs.connection.adapter_name.downcase == "postgresql"
        skip "PostgreSQL only: the interleaving is read from pg_stat_activity"
      end
    end

    # The flush holds the group with no environment when the delete takes the
    # other, which has the lower id, and waits for the first.
    it "lets both finish, and stores every count (hardening-1-0-rc2/REQ-125)" do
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
