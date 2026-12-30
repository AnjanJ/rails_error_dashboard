# frozen_string_literal: true

require "rails_helper"
require "support/lock_race"

# hardening-1-0-rc2/REQ-110. Every process flushes its own buffer, in one
# transaction that holds each group's row until it commits. Two flushes that
# take the same groups in opposite order each wait for the other, until
# PostgreSQL kills one, and captures of those groups wait with them.
#
# The interleaving is forced: each flush stops once it holds its first group,
# and goes on only when the other holds one too, or is waiting for a lock.
RSpec.describe RailsErrorDashboard::Commands::FlushStormCounts, "lock order", :non_transactional do
  self.use_transactional_tests = false

  let(:logs) { RailsErrorDashboard::ErrorLog }
  let(:generator) { RailsErrorDashboard::Services::ErrorHashGenerator }
  let(:application) do
    RailsErrorDashboard::Application.find_or_create_by_name(RailsErrorDashboard.resolved_application_name)
  end
  # Opaque identities, in the order of the hash each one's group is stored under.
  let(:identities) { %w[a b c d e f].map { |name| name * 64 }.sort_by { |identity| hash_of(identity) } }

  before do
    unless logs.connection.adapter_name.downcase == "postgresql"
      skip "PostgreSQL only: SQLite has one writer at a time, so two flushes never hold a row each"
    end
    RailsErrorDashboard.reset_configuration!
    allow(RailsErrorDashboard::Services::ErrorBroadcaster).to receive(:available?).and_return(false)
    application
  end

  after { RailsErrorDashboard.reset_configuration! }

  def hash_of(identity) = generator.complete(identity, application.id)

  def entry(identity, v1: nil)
    now = Time.current.iso8601
    {
      "error_class" => "LockOrderError", "message" => "lock order", "first_app_frame" => "app/models/order.rb",
      "controller_name" => "orders", "action_name" => "show", "count" => 5,
      "first_seen_at" => now, "last_seen_at" => now,
      "opaque_identity" => identity, "opaque_identity_v1" => v1
    }.compact
  end

  # Waiting for a lock, in this database.
  def a_flush_is_blocked?
    logs.connection.select_value(<<~SQL).to_i.positive?
      SELECT COUNT(*) FROM pg_stat_activity WHERE datname = current_database() AND wait_event_type = 'Lock'
    SQL
  end

  def takes_a_group?(sql)
    table = Regexp.escape(logs.table_name)
    sql.match?(/\A(?:UPDATE|INSERT INTO) "#{table}"/) || sql.match?(/\ASELECT .*"#{table}".* FOR (?:NO KEY )?UPDATE/m)
  end

  def flush(entries, batch_id) = described_class.new(entries: entries, batch_id: batch_id)

  # Runs one flush a thread, each on its own connection, and returns the
  # results. Each is given as its entries, or as a command already built.
  def flush_at_once(*flushes)
    commands = flushes.each_with_index.map do |given, index|
      given.is_a?(Array) ? flush(given, "lock-order-#{index}") : given
    end
    holding = Queue.new
    go = Queue.new
    subscription = ActiveSupport::Notifications.subscribe("sql.active_record") do |*, payload|
      # A refused INSERT holds nothing.
      next if payload[:exception]
      next unless Thread.current[:lock_order_flush] == :running && takes_a_group?(payload[:sql])

      Thread.current[:lock_order_flush] = :holding
      holding << true
      go.pop(timeout: 20)
    end

    threads = commands.map do |command|
      Thread.new do
        logs.connection_pool.with_connection do
          Thread.current[:lock_order_flush] = :running
          command.call
        end
      end
    end

    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 15
    until holding.size == commands.size || (holding.size == 1 && a_flush_is_blocked?)
      raise "the flushes never met" if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline

      sleep 0.01
    end
    commands.size.times { go << true }
    threads.map { |thread| thread.join(20)&.value }
  ensure
    ActiveSupport::Notifications.unsubscribe(subscription) if subscription
    threads&.each(&:kill)&.each(&:join)
  end

  def both_stored(count)
    [ include(success: true, reconciled: count, failed: 0) ] * 2
  end

  it "stores every count of two flushes that hold the same open groups in opposite order" do
    entries = identities.map { |identity| entry(identity) }
    described_class.call(entries: entries, batch_id: "seed")

    expect(flush_at_once(entries, entries.reverse)).to match(both_stored(30))
    expect(logs.pluck(:occurrence_count)).to eq([ 15 ] * 6)
  end

  it "stores every count of two flushes that reopen the same resolved groups in opposite order" do
    entries = identities.map { |identity| entry(identity) }
    described_class.call(entries: entries, batch_id: "seed")
    logs.update_all(status: "resolved", resolved: true, resolved_at: Time.current)

    expect(flush_at_once(entries, entries.reverse)).to match(both_stored(30))
    expect(logs.pluck(:status, :occurrence_count)).to eq([ [ "new", 15 ] ] * 6)
  end

  it "stores every count of two flushes that create the same groups in opposite order" do
    entries = identities.map { |identity| entry(identity) }

    expect(flush_at_once(entries, entries.reverse)).to match(both_stored(30))
    expect(logs.pluck(:occurrence_count)).to eq([ 10 ] * 6)
  end

  # One group known by its v1 hash, reached by an entry that carries v2 beside
  # v1 and by one from rc.1 that carries v1 alone. The hashes sort on either
  # side of the other group's, so only the row itself gives both one order.
  it "stores every count when the flushes know a group by different hashes" do
    v2, other, v1 = identities.first(3)
    described_class.call(entries: [ entry(v1), entry(other) ], batch_id: "seed")

    expect(flush_at_once([ entry(v2, v1: v1), entry(other) ], [ entry(other), entry(v1) ])).to match(both_stored(10))
    expect(logs.sum(:occurrence_count)).to eq(30)
  end

  # A flush that read its groups before other flushes created them comes to
  # each through a refused INSERT, and one that read them later through its
  # read. The ids run against the hashes, so an order by id would differ.
  it "stores every count when one flush does not know yet that the groups exist" do
    entries = identities.map { |identity| entry(identity) }
    entries.reverse_each { |new_group| described_class.call(entries: [ new_group ]) }
    stale = flush(entries, "stale")
    allow(stale).to receive(:known_groups).and_return({ wont_fix: {}, unresolved: {}, resolved: {} })

    expect(flush_at_once(stale, entries.reverse)).to match(both_stored(30))
    expect(logs.pluck(:occurrence_count)).to eq([ 15 ] * 6)
  end

  # A buffer that mixes the three kinds: open, resolved and new.
  it "stores every count when the groups are open, resolved and new" do
    entries = identities.map { |identity| entry(identity) }
    described_class.call(entries: entries.values_at(5, 0, 3, 2), batch_id: "seed")
    logs.where(error_hash: [ hash_of(identities[5]), hash_of(identities[2]) ])
        .update_all(status: "resolved", resolved: true, resolved_at: Time.current)

    expect(flush_at_once(entries, entries.reverse)).to match(both_stored(30))
    expect(logs.order(:error_hash).pluck(:occurrence_count)).to eq([ 15, 10, 15, 15, 10, 15 ])
  end

  # A statement that takes a group's row: the flush's UPDATEs, and the reads
  # that lock.
  let(:taking_a_group) do
    table = Regexp.escape(logs.table_name)
    /\AUPDATE "#{table}"|\ASELECT .*"#{table}".* FOR (?:NO KEY )?UPDATE/m
  end

  def counts_by_hash = logs.pluck(:error_hash, :occurrence_count).to_h

  # The v1 fallback changes the hash a group is stored under, once, in the
  # flush or the capture that finds it (REQ-5). One flush read its groups
  # before the move and the other after, so an order by the stored hash is two
  # orders, with another group between them.
  it "stores every count when a group moves to its v2 hash after one flush read it" do
    v1, other, v2 = identities.first(3)
    described_class.call(entries: [ entry(v1), entry(other) ], batch_id: "seed")
    stale = flush([ entry(v2, v1: v1), entry(other) ], "read-before-the-move")
    moved = false
    allow(stale).to receive(:known_groups).and_wrap_original do |original, *args|
      original.call(*args).tap do
        next if moved

        moved = true
        LockRace.elsewhere { described_class.call(entries: [ entry(v2, v1: v1) ], batch_id: "the-move") }
      end
    end
    fresh = -> { described_class.call(entries: [ entry(v2, v1: v1), entry(other) ], batch_id: "read-after-the-move") }

    expect(LockRace.between(-> { stale.call }, fresh, pausing_after: taking_a_group)).to match(both_stored(10))
    expect(counts_by_hash).to eq(hash_of(v2) => 20, hash_of(other) => 15)
  end

  # Two servers that run the app from different directories: one v2 identity,
  # two v1 ones, each with its own group from rc.1. The second move to v2 waits
  # for the first one's transaction, which waits for a group the second holds.
  it "stores every count when two groups move to one v2 hash" do
    v1, other, v1_elsewhere, v2 = identities.first(4)
    described_class.call(entries: [ entry(v1), entry(other), entry(v1_elsewhere) ], batch_id: "seed")
    here = -> { described_class.call(entries: [ entry(v2, v1: v1), entry(other) ], batch_id: "here") }
    there = -> { described_class.call(entries: [ entry(v2, v1: v1_elsewhere), entry(other) ], batch_id: "there") }

    results = LockRace.between(here, there, pausing_after: /\AUPDATE "#{logs.table_name}" SET "error_hash"/)

    expect(results).to match(both_stored(10))
    expect(logs.sum(:occurrence_count)).to eq(35)
  end

  # Deleted or resolved on the dashboard after the read, and before the locks.
  { "deletes" => ->(group) { group.destroy! },
    "resolves" => ->(group) { group.update!(status: "resolved", resolved: true, resolved_at: Time.current) } }.each do |action, change|
    it "stores every count when the dashboard #{action} a group the flush has read" do
      entries = identities.first(3).map { |identity| entry(identity) }
      described_class.call(entries: entries, batch_id: "seed")
      reading = flush(entries, "reading")
      attempts = 0
      allow(reading).to receive(:hold_groups).and_wrap_original do |original, *args|
        attempts += 1
        LockRace.elsewhere { change.call(logs.find_by!(error_hash: hash_of(identities[1]))) } if attempts == 1
        original.call(*args)
      end

      expect(reading.call).to include(success: true, reconciled: 15, failed: 0)
      expect(attempts).to eq(2)
      expect(logs.unresolved.pluck(:error_hash)).to match_array(identities.first(3).map { |identity| hash_of(identity) })
      expect(counts_by_hash.values.sum).to eq(action == "deletes" ? 25 : 30)
    end
  end

  # Groups that change under every attempt: the last one stores what it can
  # rather than start over for ever.
  it "stores every count when its groups never hold still" do
    entries = identities.first(2).map { |identity| entry(identity) }
    described_class.call(entries: entries, batch_id: "seed")
    gone = logs.find_by!(error_hash: hash_of(identities[0]))
    LockRace.elsewhere { logs.find(gone.id).destroy! }
    unsettled = flush(entries, "unsettled")
    allow(unsettled).to receive(:known_groups)
      .and_return({ wont_fix: {}, unresolved: { gone.error_hash => [ [ gone, 0 ] ] }, resolved: {} })

    allow(unsettled).to receive(:hold_groups).and_call_original

    expect(unsettled.call).to include(success: true, reconciled: 10, failed: 0)
    expect(unsettled).to have_received(:hold_groups).exactly(described_class::CHUNK_ATTEMPTS).times
    expect(counts_by_hash).to eq(hash_of(identities[0]) => 5, hash_of(identities[1]) => 10)
  end

  # The same flush, brought to its first group while the other holds the rest:
  # it must let go of that group rather than wait with it.
  it "stores every count when a flush meets groups another one holds, after its read" do
    entries = identities.first(3).map { |identity| entry(identity) }
    entries.reverse_each { |new_group| described_class.call(entries: [ new_group ]) }
    stale = flush(entries, "stale")
    allow(stale).to receive(:known_groups).and_return({ wont_fix: {}, unresolved: {}, resolved: {} })
    fresh = -> { described_class.call(entries: entries, batch_id: "fresh") }

    expect(LockRace.between(-> { stale.call }, fresh, pausing_after: /\AUPDATE "#{logs.table_name}"/)).to match(both_stored(15))
    expect(logs.pluck(:occurrence_count)).to eq([ 15 ] * 3)
  end

  # Cascade detection stores a pair of groups: PostgreSQL checks both foreign
  # keys, parent then child, with a KEY SHARE lock on each group. The flush
  # reopens three, and is brought to where it holds only the first.
  it "stores every count, and the pattern, when cascade detection pairs two groups it reopens" do
    entries = identities.first(3).map { |identity| entry(identity) }
    described_class.call(entries: entries, batch_id: "seed")

    [ :itself, :reverse ].each_with_index do |direction, index|
      logs.update_all(status: "resolved", resolved: true, resolved_at: Time.current)
      first, middle, last = logs.order(:id).to_a
      parent, child = [ last, first ].public_send(direction)
      flushing = -> { described_class.call(entries: entries, batch_id: "reopening-#{index}") }
      pairing = lambda do
        RailsErrorDashboard::Commands::UpsertCascadePattern.call(
          [ { parent_error_id: parent.id, child_error_id: child.id, frequency: 3, parent_occurrences: 3,
              total_delay_seconds: 3.0, counted_from: nil } ], counted_until: 5.minutes.ago
        )
      end

      flushed, paired = LockRace.behind(middle, flushing, pairing)

      expect(flushed).to include(success: true, reconciled: 15)
      expect(paired).to eq(created: 1, updated: 0)
      expect(RailsErrorDashboard::CascadePattern.where(parent_error: parent, child_error: child).count).to eq(1)
    end
  end
end
