# frozen_string_literal: true

require "rails_helper"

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
    sql.match?(/\A(?:UPDATE|INSERT INTO) "#{table}"/) || sql.match?(/\ASELECT .*"#{table}".* FOR UPDATE/m)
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
end
