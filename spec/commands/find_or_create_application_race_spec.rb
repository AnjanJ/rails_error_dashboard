# frozen_string_literal: true

require "rails_helper"

# hardening-1-0-rc2/REQ-112. Two processes that look up an application nobody
# has stored yet both try to create it, and the unique index on its name lets
# one of them. The other must get the row that was stored.
#
# The race is forced: a lookup stops at a chosen SELECT of its own, and goes on
# once the other process has got as far, or has committed the row.
RSpec.describe RailsErrorDashboard::Commands::FindOrCreateApplication, "two processes at once", :non_transactional do
  self.use_transactional_tests = false

  let(:applications) { RailsErrorDashboard::Application }
  let(:logs) { RailsErrorDashboard::ErrorLog }

  before do
    if applications.connection.adapter_name.downcase.include?("sqlite")
      skip "PostgreSQL and MySQL: SQLite has one writer at a time, so two INSERTs never meet"
    end
    RailsErrorDashboard.reset_configuration!
    RailsErrorDashboard.configuration.async_logging = false
    RailsErrorDashboard.configuration.application_name = "Raced App"
    allow(RailsErrorDashboard::Services::ErrorBroadcaster).to receive(:available?).and_return(false)
  end

  after { RailsErrorDashboard.reset_configuration! }

  def postgresql_only
    return if applications.connection.adapter_name.downcase == "postgresql"

    skip "PostgreSQL only: MySQL's gap locks can deadlock two writers of new groups, which isn't the race here"
  end

  # The uniqueness validation's read, the last statement before the INSERT.
  def validates_the_name?(sql)
    sql.match?(/\ASELECT 1 AS one FROM .#{applications.table_name}./)
  end

  def on_another_connection(&block)
    Thread.new { applications.connection_pool.with_connection(&block) }
  end

  # MySQL refreshes innodb_trx only once nobody has read it for 0.1 seconds.
  def wait_until(what)
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 15
    until yield
      raise "never happened: #{what}" if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline

      sleep 0.15
    end
  end

  # Connections to this database that wait for another's lock.
  def blocked_connections
    sql = if applications.connection.adapter_name.downcase == "postgresql"
      "SELECT COUNT(*) FROM pg_stat_activity WHERE datname = current_database() AND wait_event_type = 'Lock'"
    else
      "SELECT COUNT(*) FROM information_schema.innodb_trx trx " \
        "JOIN information_schema.processlist process ON process.id = trx.trx_mysql_thread_id " \
        "WHERE process.db = DATABASE() AND trx.trx_state = 'LOCK WAIT'"
    end
    applications.uncached { applications.connection.select_value(sql) }.to_i
  end

  # Runs each block on a thread and a connection of its own. All of them pass
  # the lookup and the validation before any INSERT. The given block runs once
  # they are let go.
  def at_once(*blocks)
    arrived = Queue.new
    go = Queue.new
    subscription = ActiveSupport::Notifications.subscribe("sql.active_record") do |*, payload|
      next unless Thread.current[:application_race] == :running && validates_the_name?(payload[:sql])

      Thread.current[:application_race] = :released
      arrived << true
      go.pop(timeout: 20)
    end

    threads = blocks.map do |block|
      on_another_connection do
        Thread.current[:application_race] = :running
        block.call
      rescue => e
        e
      end
    end

    blocks.size.times { arrived.pop(timeout: 15) || raise("the lookups never met") }
    blocks.size.times { go << true }
    yield if block_given?
    threads.map { |thread| thread.join(20)&.value }
  ensure
    ActiveSupport::Notifications.unsubscribe(subscription) if subscription
    threads&.each(&:kill)&.each(&:join)
  end

  # Another process commits the row right after this thread's first statement
  # that matches.
  def stored_elsewhere_after(statement)
    here = Thread.current
    stored = nil
    subscription = ActiveSupport::Notifications.subscribe("sql.active_record") do |*, payload|
      next if stored || Thread.current != here || !statement.call(payload[:sql])

      stored = :storing
      stored = on_another_connection { applications.create!(name: "Raced App") }.value
    end
    result = yield
    expect(stored).to be_a(applications)
    [ result, stored ]
  ensure
    ActiveSupport::Notifications.unsubscribe(subscription) if subscription
  end

  def entry(name)
    now = Time.current.iso8601
    {
      "error_class" => "RacedError", "message" => name, "first_app_frame" => "app/models/order.rb",
      "controller_name" => "orders", "action_name" => "show", "count" => 5,
      "first_seen_at" => now, "last_seen_at" => now, "opaque_identity" => name * 64
    }
  end

  def capture(message)
    error = ArgumentError.new(message)
    error.set_backtrace([ "#{Rails.root}/app/models/#{message}.rb:3:in 'load'" ])
    RailsErrorDashboard::Commands::LogError.call(error, {})
  end

  it "gives both lookups the one stored row (hardening-1-0-rc2/REQ-112)" do
    results = at_once(*[ -> { described_class.call("Raced App") } ] * 2)

    expect(results).to eq([ applications.find_by!(name: "Raced App") ] * 2)
    expect(applications.count).to eq(1)
  end

  # A third process inserted the name first and rolls back while both INSERTs
  # wait for it. On MySQL both then share the lock on its index entry, and each
  # waits for the other: InnoDB rolls one back as a deadlock.
  it "gives both lookups the one stored row when an earlier INSERT is rolled back (hardening-1-0-rc2/REQ-112)" do
    inserted = Queue.new
    roll_back = Queue.new
    first = on_another_connection do
      applications.transaction do
        inserted << applications.create!(name: "Raced App")
        roll_back.pop(timeout: 30)
        raise ActiveRecord::Rollback
      end
    end
    inserted.pop(timeout: 15)

    results = at_once(*[ -> { described_class.call("Raced App") } ] * 2) do
      wait_until("both INSERTs wait") { blocked_connections == 2 }
      roll_back << true
    end

    expect(results).to eq([ applications.find_by!(name: "Raced App") ] * 2)
    expect(applications.count).to eq(1)
  ensure
    roll_back << true
    first&.join(20)
  end

  it "stores every count of two first storm flushes (hardening-1-0-rc2/REQ-112)" do
    postgresql_only
    flushes = %w[a b].map do |process|
      -> { RailsErrorDashboard::Commands::FlushStormCounts.call(entries: [ entry(process), entry("c") ], batch_id: process) }
    end

    expect(at_once(*flushes)).to match([ include(success: true, reconciled: 10, failed: 0) ] * 2)
    expect(logs.pluck(:message, :occurrence_count)).to contain_exactly([ "a", 5 ], [ "b", 5 ], [ "c", 10 ])
    expect(logs.distinct.pluck(:application_id)).to eq([ applications.sole.id ])
  end

  it "files two first captures under their own application, not another one (hardening-1-0-rc2/REQ-112)" do
    postgresql_only
    applications.create!(name: "Another App")

    results = at_once(-> { capture("first") }, -> { capture("second") })

    expect(results).to all(be_a(logs))
    expect(logs.joins(:application).pluck(:message, "rails_error_dashboard_applications.name"))
      .to contain_exactly([ "first", "Raced App" ], [ "second", "Raced App" ])
  end

  # No application is stored and both lookups fail, so each capture creates its
  # own, the same one.
  it "files two first captures whose lookups fail under the one stored row (hardening-1-0-rc2/REQ-112)" do
    postgresql_only
    allow(applications).to receive(:find_or_create_by_name).and_raise(IOError, "cache down")

    results = at_once(-> { capture("first") }, -> { capture("second") })

    expect(results).to all(be_a(logs))
    expect(logs.joins(:application).pluck(:message, "rails_error_dashboard_applications.name"))
      .to contain_exactly([ "first", "Raced App" ], [ "second", "Raced App" ])
    expect(applications.count).to eq(1)
  end

  # The caller's transaction has read already, so on MySQL (REPEATABLE READ) a
  # plain read inside it can't see the row. On PostgreSQL the refused INSERT
  # would end the caller's transaction, if it weren't in a savepoint.
  it "gives a caller's open transaction the row, and leaves it usable (hardening-1-0-rc2/REQ-112)" do
    result, stored = applications.transaction do
      applications.count
      found = stored_elsewhere_after(method(:validates_the_name?)) { described_class.call("Raced App") }
      applications.create!(name: "Written Afterwards")
      found
    end

    expect(result).to eq(stored)
    expect(Rails.cache.read("error_dashboard/application_id/Raced App")).to eq(stored.id)
    expect(applications.pluck(:name)).to contain_exactly("Raced App", "Written Afterwards")
  end

  # Committed a moment earlier, the row is refused by the uniqueness validation
  # (RecordInvalid) and not by the index. A request's query cache holds the
  # lookup's empty answer.
  it "returns a row stored between the lookup and the validation, with the query cache on (hardening-1-0-rc2/REQ-112)" do
    lookup = ->(sql) { sql.match?(/\ASELECT .#{applications.table_name}.\.\*/) }

    result, stored = applications.cache do
      stored_elsewhere_after(lookup) { described_class.call("Raced App") }
    end

    expect(result).to eq(stored)
    expect(applications.count).to eq(1)
  end
end
