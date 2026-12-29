# frozen_string_literal: true

require "rails_helper"

# hardening-1-0-rc2/REQ-98. The storm flush looked every entry's group up on
# its own: a wont_fix row, then an unresolved one. It reads the open groups of
# the whole batch once now, and each entry takes its group from that read.
#
# The group an entry's counts land on must be the one the per-entry lookups
# pick. Those lookups are still in the command (an entry whose hash an earlier
# entry of the batch has written to still uses them), so every example below
# asks them first and requires the flush to have agreed.
RSpec.describe RailsErrorDashboard::Commands::FlushStormCounts, "the group an entry's counts go to" do
  let(:logs) { RailsErrorDashboard::ErrorLog }
  let(:generator) { RailsErrorDashboard::Services::ErrorHashGenerator }
  let(:application) do
    RailsErrorDashboard::Application.find_or_create_by_name(RailsErrorDashboard.resolved_application_name)
  end
  let(:environment) { RailsErrorDashboard.configuration.current_environment }

  around { |example| travel_to(Time.utc(2026, 11, 5, 17, 30, 0)) { example.run } }

  before do
    RailsErrorDashboard.reset_configuration!
    allow(RailsErrorDashboard::Services::ErrorBroadcaster).to receive(:available?).and_return(false)
  end

  after { RailsErrorDashboard.reset_configuration! }

  # A buffered entry counted under a v2 identity and, when given, a v1 one.
  def entry(identity, v1: nil, count: 5, environment: nil)
    {
      "error_class" => "StormError", "message" => "storm #{identity}", "first_app_frame" => "app/models/s.rb",
      "controller_name" => "c", "action_name" => "a", "count" => count,
      "first_seen_at" => 10.minutes.ago.iso8601, "last_seen_at" => 1.minute.ago.iso8601,
      "opaque_identity" => identity, "opaque_identity_v1" => v1, "environment" => environment
    }.compact
  end

  def hash_of(identity)
    generator.complete(identity, application.id)
  end

  def group(identity, last_seen: 1.hour.ago, environment: self.environment, **attributes)
    logs.create!({
      application_id: application.id, error_type: "StormError", message: "storm #{identity}",
      error_hash: hash_of(identity), environment: environment, occurred_at: 3.days.ago, first_seen_at: 3.days.ago,
      last_seen_at: last_seen, occurrence_count: 1
    }.merge(attributes))
  end

  # What the per-entry lookups pick for an entry, asked before the flush.
  def picked_one_at_a_time(buffered)
    command = described_class.new(entries: [])
    hashes = command.send(:canonical_hashes, buffered.with_indifferent_access, application).compact.uniq
    env = buffered["environment"].presence || environment
    (command.send(:wont_fix_target, hashes, application, env) || command.send(:unresolved_target, hashes, application, env))&.id
  end

  # { group id => how much its count grew } for the groups a flush added to.
  def growth_from
    before = logs.pluck(:id, :occurrence_count).to_h
    yield
    logs.pluck(:id, :occurrence_count).to_h.filter_map { |id, count| [ id, count - before.fetch(id, 0) ] if count != before[id] }.to_h
  end

  # Flushes the entries and returns, for each, the group the one-at-a-time
  # lookup picked beforehand beside where its count went.
  def flush_and_compare(*entries)
    expected = entries.map { |buffered| picked_one_at_a_time(buffered) }
    grown = growth_from { expect(described_class.call(entries: entries)).to include(success: true) }
    [ expected, grown ]
  end

  it "is the group seen last, of two open groups with the entry's hash" do
    group("a", last_seen: 3.hours.ago)
    recent = group("a", last_seen: 20.minutes.ago, occurred_at: 2.days.ago)

    expected, grown = flush_and_compare(entry("a"))

    expect(expected).to eq([ recent.id ])
    expect(grown).to eq(recent.id => 5)
  end

  it "is the group in the entry's environment before one with none, however recently that one was seen" do
    exact = group("a", last_seen: 5.hours.ago)
    group("a", last_seen: 10.minutes.ago, environment: nil, occurred_at: 2.days.ago)

    expected, grown = flush_and_compare(entry("a"))

    expect(expected).to eq([ exact.id ])
    expect(grown).to eq(exact.id => 5)
  end

  it "is the group under the entry's own environment when the entry carries one" do
    group("a", last_seen: 10.minutes.ago)
    staging = group("a", last_seen: 5.hours.ago, environment: "staging", occurred_at: 2.days.ago)

    expected, grown = flush_and_compare(entry("a", environment: "staging"))

    expect(expected).to eq([ staging.id ])
    expect(grown).to eq(staging.id => 5)
  end

  it "is the group under the current hash before one under the v1 hash, and a v1 group moves to the current hash" do
    current = group("v2-a", last_seen: 6.hours.ago)
    group("v1-a", last_seen: 10.minutes.ago, occurred_at: 2.days.ago)
    only_v1 = group("v1-b", last_seen: 30.minutes.ago)

    expected, grown = flush_and_compare(entry("v2-a", v1: "v1-a"), entry("v2-b", v1: "v1-b", count: 3))

    expect(expected).to eq([ current.id, only_v1.id ])
    expect(grown).to eq(current.id => 5, only_v1.id => 3)
    expect(only_v1.reload.error_hash).to eq(hash_of("v2-b"))
  end

  it "is a wont_fix group of any age before an open one, and it keeps its status" do
    ignored = group("a", last_seen: 40.days.ago, status: "wont_fix")
    group("a", last_seen: 10.minutes.ago, occurred_at: 2.days.ago)

    expected, grown = flush_and_compare(entry("a"))

    expect(expected).to eq([ ignored.id ])
    expect(grown).to eq(ignored.id => 5)
    expect(ignored.reload.status).to eq("wont_fix")
  end

  it "is a new group when the only open one was last seen outside the group window" do
    stale = group("a", last_seen: 30.hours.ago)

    expected, grown = flush_and_compare(entry("a"))

    expect(expected).to eq([ nil ])
    expect(grown.keys).not_to include(stale.id)
    expect(grown.values).to eq([ 5 ])
    expect(logs.count).to eq(2)
  end

  it "is the resolved group, reopened, when there is no open one" do
    resolved = group("a", last_seen: 2.hours.ago, status: "resolved", resolved: true, resolved_at: 1.hour.ago)

    expected, grown = flush_and_compare(entry("a"))

    expect(expected).to eq([ nil ])
    expect(grown).to eq(resolved.id => 5)
    expect(resolved.reload).to have_attributes(status: "new", resolved: false, resolved_at: nil)
  end

  it "keeps another application's group with the same hash out of it" do
    other = RailsErrorDashboard::Application.find_or_create_by_name("Another")
    theirs = logs.create!(application_id: other.id, error_type: "StormError", message: "storm a", error_hash: hash_of("a"),
                          environment: environment, occurred_at: 1.day.ago, last_seen_at: 5.minutes.ago, occurrence_count: 1)

    _expected, grown = flush_and_compare(entry("a"))

    expect(grown.keys).not_to include(theirs.id)
    expect(grown.values).to eq([ 5 ])
  end

  describe "when an earlier entry of the batch has written to the hash" do
    it "counts two entries with one identity and no group yet in one new group" do
      grown = growth_from { described_class.call(entries: [ entry("a", count: 5), entry("a", count: 3).merge("message" => "storm a again") ]) }

      expect(grown.values).to eq([ 8 ])
      expect(logs.where(error_hash: hash_of("a")).count).to eq(1)
    end

    it "counts a later entry on the group the earlier one moved from its v1 hash" do
      only_v1 = group("v1-a", last_seen: 30.minutes.ago)

      grown = growth_from do
        described_class.call(entries: [ entry("v2-a", v1: "v1-a", count: 5), entry("v2-a", count: 3).merge("message" => "again") ])
      end

      expect(grown).to eq(only_v1.id => 8)
      expect(only_v1.reload.error_hash).to eq(hash_of("v2-a"))
    end

    # The flush sorts its entries by hash (hardening-1-0-rc2/REQ-110), and the
    # two hashes can sort either way: eight identities, so both ways happen.
    it "counts entries with one hash on its v1 group, whichever hash sorts first" do
      8.times do |index|
        only_v1 = group("v1-#{index}", last_seen: 30.minutes.ago)

        grown = growth_from do
          described_class.call(entries: [ entry("v2-#{index}", v1: "v1-#{index}", count: 5), entry("v2-#{index}", count: 3).merge("message" => "again") ])
        end

        expect(grown).to eq(only_v1.id => 8)
      end
    end

    it "counts a later entry on the group the earlier one reopened" do
      resolved = group("a", last_seen: 2.hours.ago, status: "resolved", resolved: true, resolved_at: 1.hour.ago)

      grown = growth_from { described_class.call(entries: [ entry("a", count: 5), entry("a", count: 3).merge("message" => "again") ]) }

      expect(grown).to eq(resolved.id => 8)
      expect(logs.count).to eq(1)
    end
  end

  # The batch's read is as old as the flush is long, and a storm is when
  # somebody is working through the dashboard. The count is added only to a
  # group that is still what the read saw; otherwise the entry is looked up on
  # its own, as every entry was before.
  describe "when a group changes after the batch's groups were read" do
    # Runs the block straight after a statement matching (a Regexp or a
    # lambda): the first, or the first +times+ of them.
    def interleave_after(pattern, times: 1)
      inside = false
      ActiveSupport::Notifications.subscribe("sql.active_record") do |*, payload|
        next if inside || times.zero? || payload[:name] == "SCHEMA" || !(pattern === payload[:sql])

        times -= 1
        inside = true
        yield
        @interleaved = true
        inside = false
      end
    end

    # The last of the batch's three reads: the resolved groups.
    let(:batch_read) do
      reads = 0
      ->(sql) { sql.match?(/\ASELECT\b.*\berror_hash\W+(?:IN\b|=)/m) && (reads += 1) == 3 }
    end
    # An entry's own lookup of its unresolved group.
    let(:own_lookup) { /\ASELECT\b.*status IS NULL OR status <> .*LIMIT/m }

    it "reopens a group somebody resolved meanwhile, and counts the entry on it" do
      open = group("a", last_seen: 20.minutes.ago)
      subscription = interleave_after(batch_read) { open.update_columns(status: "resolved", resolved: true, resolved_at: Time.current) }

      result = described_class.call(entries: [ entry("a") ])

      expect(result).to include(success: true, reconciled: 5)
      expect(@interleaved).to be(true)
      expect(open.reload).to have_attributes(status: "new", resolved: false, resolved_at: nil, occurrence_count: 6)
      expect(logs.count).to eq(1)
    ensure
      ActiveSupport::Notifications.unsubscribe(subscription)
    end

    it "counts the entry in a new group when its group was deleted meanwhile" do
      gone = group("a", last_seen: 20.minutes.ago)
      subscription = interleave_after(batch_read) { logs.where(id: gone.id).delete_all }

      result = described_class.call(entries: [ entry("a") ])

      expect(result).to include(success: true, reconciled: 5)
      expect(@interleaved).to be(true)
      expect(logs.sole).to have_attributes(occurrence_count: 5, error_hash: hash_of("a"))
    ensure
      ActiveSupport::Notifications.unsubscribe(subscription)
    end

    it "leaves a wont_fix group somebody took back meanwhile to the rules for an open one" do
      ignored = group("a", last_seen: 40.days.ago, status: "wont_fix")
      subscription = interleave_after(batch_read) { ignored.update_columns(status: "new") }

      result = described_class.call(entries: [ entry("a") ])

      # Open again, and last seen outside the group window: a new group.
      expect(result).to include(success: true, reconciled: 5)
      expect(@interleaved).to be(true)
      expect(ignored.reload.occurrence_count).to eq(1)
      expect(logs.where.not(id: ignored.id).sole.occurrence_count).to eq(5)
    ensure
      ActiveSupport::Notifications.unsubscribe(subscription)
    end

    it "counts an entry looked up on its own in a new group when each group it finds is deleted before the count lands" do
      # A chunk starts over when a group it holds goes, all but the last time.
      stub_const("#{described_class}::CHUNK_ATTEMPTS", 1)
      group("a", last_seen: 20.minutes.ago)
      group("a", last_seen: 3.hours.ago, occurred_at: 2.days.ago)
      # The group the entry's own lookup has just found goes, twice over: the
      # one seen last, then the other, which the entry finds when it looks again.
      subscription = interleave_after(own_lookup, times: 2) { logs.order(last_seen_at: :desc).limit(1).delete_all }

      result = described_class.call(entries: [ entry("a", count: 5), entry("a", count: 3).merge("message" => "again") ])

      # The first entry's 5 went with the group that was deleted; the second's
      # 3 must not go the same way.
      expect(result).to include(success: true, reconciled: 8)
      expect(logs.sole.occurrence_count).to eq(3)
    ensure
      ActiveSupport::Notifications.unsubscribe(subscription)
    end
  end

  it "takes the locked read only for an entry with a resolved group in its environment" do
    group("a", last_seen: 2.hours.ago, status: "resolved", resolved: true, resolved_at: 1.hour.ago)
    group("b", last_seen: 2.hours.ago, status: "resolved", resolved: true, resolved_at: 1.hour.ago, environment: "staging")
    locked_reads = []
    subscription = ActiveSupport::Notifications.subscribe("sql.active_record") do |*, payload|
      locked_reads << payload[:sql] if payload[:sql].match?(/\ASELECT \W?#{logs.table_name}\W?\.\* FROM.*status/m)
    end

    described_class.call(entries: [ entry("a"), entry("b"), entry("c") ])

    expect(locked_reads.size).to eq(1)
    expect(logs.count).to eq(4)
  ensure
    ActiveSupport::Notifications.unsubscribe(subscription)
  end

  it "skips an entry it can't read and still counts the others from one read of the batch" do
    known = group("a", last_seen: 20.minutes.ago)

    result = described_class.call(entries: [ 42, entry("a") ])

    expect(result).to include(success: true, reconciled: 5, failed: 1)
    expect(known.reload.occurrence_count).to eq(6)
  end
end
