# frozen_string_literal: true

require "rails_helper"
require "support/lock_race"

# hardening-1-0-rc2/REQ-110, T108. A capture can hold two groups at once, in an
# order it can't choose: a reopen that finds an open group with the same
# identity, or a group resolved while the capture waited for it. A batch delete
# takes the same two by id. The database ends one of them, and when that was
# the capture, the error was lost. Its find-and-write now runs once more.
RSpec.describe RailsErrorDashboard::Commands::LogError, "a capture the database ends as a deadlock" do
  let(:logs) { RailsErrorDashboard::ErrorLog }
  let(:occurrences) { RailsErrorDashboard::ErrorOccurrence }
  let(:grouping) { RailsErrorDashboard::Commands::FindOrIncrementError }
  let(:application) do
    RailsErrorDashboard::Application.find_or_create_by_name(RailsErrorDashboard.resolved_application_name)
  end
  let(:announced) { [] }

  before do
    RailsErrorDashboard.reset_configuration!
    RailsErrorDashboard.configuration.async_logging = false
    RailsErrorDashboard.configuration.enable_storm_protection = false
    allow(RailsErrorDashboard::Services::ErrorBroadcaster).to receive(:available?).and_return(false)
    # Every capture lands on this hash, as a custom fingerprint would put it.
    allow(RailsErrorDashboard::Services::ErrorHashGenerator).to receive(:identities)
      .and_return({ v2: nil, v1: nil, custom: "deadlocked" })
    # Not on_errors_batch_deleted, the delete's.
    allow(RailsErrorDashboard::PluginRegistry).to receive(:dispatch) do |event, *|
      announced << event if event.start_with?("on_error_")
    end
    application
  end

  after { RailsErrorDashboard.reset_configuration! }

  def exception = ArgumentError.new("deadlock").tap { |error| error.set_backtrace([ "#{Rails.root}/app/models/order.rb:3:in 'load'" ]) }

  def capture = described_class.call(exception, {})

  def group(last_seen:, **columns)
    logs.create!(
      application_id: application.id, error_type: "ArgumentError", message: "deadlock", error_hash: "deadlocked",
      environment: RailsErrorDashboard.configuration.current_environment, occurred_at: last_seen, first_seen_at: last_seen,
      last_seen_at: last_seen, occurrence_count: 3, status: "resolved", resolved: true, resolved_at: last_seen
    ).tap { |row| row.update_columns(columns) if columns.any? }
  end

  def stored_once(count)
    expect(logs.pluck(:occurrence_count)).to eq([ count ])
    expect(occurrences.pluck(:error_log_id)).to eq(logs.ids)
    expect(announced.size).to eq(1)
  end

  # Raises after the group is written and before its transaction commits, as a
  # deadlock over a second group does. Returns how often the write was tried.
  def deadlock_writes(times)
    tries = []
    allow_any_instance_of(grouping).to receive(:move_to_current_hash).and_wrap_original do |original, error|
      original.call(error).tap do
        tries << true
        raise ActiveRecord::Deadlocked, "deadlock detected" if tries.size <= times
      end
    end
    tries
  end

  # The statements the database refused as a deadlock.
  def deadlocks
    refused = []
    subscription = ActiveSupport::Notifications.subscribe("sql.active_record") do |*, payload|
      refused << payload[:sql] if payload[:exception_object].is_a?(ActiveRecord::Deadlocked)
    end
    yield
    refused
  ensure
    ActiveSupport::Notifications.unsubscribe(subscription)
  end

  describe "beside a batch delete of the same two groups", :non_transactional do
    self.use_transactional_tests = false

    before do
      unless logs.connection.adapter_name.downcase == "postgresql"
        skip "PostgreSQL only: the interleaving is read from pg_stat_activity"
      end
    end

    # PostgreSQL ends the first of the two whose deadlock_timeout runs out.
    def giving_up_after(timeout)
      logs.connection.execute("SET deadlock_timeout = '#{timeout}'")
      yield
    ensure
      logs.connection.execute("RESET deadlock_timeout")
    end

    def capturing = -> { giving_up_after("50ms") { capture } }

    def deleting(*groups)
      -> { giving_up_after("30s") { RailsErrorDashboard::Commands::BatchDeleteErrors.call(groups.map(&:id)) } }
    end

    it "stores a capture whose group was resolved while it waited for it, once (hardening-1-0-rc2/REQ-110)" do
      # The one it reopens after that, seen later than the other.
      resolved = group(last_seen: 1.minute.ago)
      waited_for = group(last_seen: 1.hour.ago, resolved: false, status: "new", resolved_at: nil)

      captured = deleted = nil
      refused = deadlocks do
        captured, deleted = LockRace.behind(waited_for, capturing, deleting(resolved, waited_for)) do
          logs.where(id: waited_for.id).update_all(resolved: true, status: "resolved")
        end
      end

      expect(refused.size).to eq(1)
      expect(captured).to be_a(logs)
      expect(deleted).to include(success: true, count: 2, errors: [])
      stored_once(1)
    end

    it "stores a capture whose reopen meets an open group with the same identity, once (hardening-1-0-rc2/REQ-110)" do
      open_group = group(last_seen: 3.days.ago, group_window: nil, resolved: false, status: "new", resolved_at: nil)
      resolved = group(last_seen: 5.days.ago, group_window: nil)

      # The reopen's savepoint: the capture holds the resolved group by then.
      captured = deleted = nil
      refused = deadlocks do
        captured, deleted = LockRace.between(capturing, deleting(open_group, resolved), pausing_after: /\ASAVEPOINT/)
      end

      expect(refused.size).to eq(1)
      expect(captured).to be_a(logs)
      expect(deleted).to include(success: true, count: 2, errors: [])
      stored_once(1)
    end
  end

  describe "beside another first capture of the same error", :non_transactional do
    self.use_transactional_tests = false

    before do
      skip "MySQL only: its gap locks are what the two wait for" unless logs.connection.adapter_name.match?(/mysql|trilogy/i)
    end

    # The lookups found nothing, and locked the gap the group belongs in. Both
    # captures hold it, and each INSERT waits for the other to let it go.
    it "stores both (hardening-1-0-rc2/REQ-110)" do
      arrived = Queue.new
      go = Queue.new
      gate = ActiveSupport::Notifications.subscribe("sql.active_record") do |*, payload|
        next unless Thread.current[:first_capture] == :running && payload[:sql].start_with?("SAVEPOINT")

        Thread.current[:first_capture] = :released
        arrived << true
        go.pop(timeout: LockRace::WAIT)
      end

      captured = nil
      refused = deadlocks do
        threads = Array.new(2) { LockRace.connected { Thread.current[:first_capture] = :running; capture } }
        2.times { arrived.pop(timeout: LockRace::WAIT) || raise("the captures never met") }
        2.times { go << true }
        captured = threads.map { |thread| LockRace.finish(thread) }
      end

      expect(refused.size).to eq(1)
      expect(captured).to all(be_a(logs))
      expect(logs.pluck(:occurrence_count)).to eq([ 2 ])
      expect(occurrences.count).to eq(2)
      expect(announced).to contain_exactly(:on_error_logged, :on_error_recurred)
    ensure
      ActiveSupport::Notifications.unsubscribe(gate) if gate
    end
  end

  it "counts on its group once (hardening-1-0-rc2/REQ-110)" do
    group(last_seen: 1.hour.ago, resolved: false, status: "new", resolved_at: nil)
    tries = deadlock_writes(1)

    expect(capture).to be_a(logs)
    expect(tries.size).to eq(2)
    stored_once(4)
  end

  it "stores a new group, and announces it, once (hardening-1-0-rc2/REQ-110)" do
    tries = deadlock_writes(1)

    expect(capture).to be_a(logs)
    expect(tries.size).to eq(2)
    stored_once(1)
    expect(announced).to eq([ :on_error_logged ])
  end

  it "gives up after a second deadlock without raising into the host (hardening-1-0-rc2/REQ-110)" do
    tries = deadlock_writes(5)

    expect(capture).to be_nil
    expect(tries.size).to eq(2)
    expect([ logs.count, occurrences.count, announced ]).to eq([ 0, 0, [] ])
  end

  it "leaves a second deadlock in the capture job to the job's own retry (hardening-1-0-rc2/REQ-110)" do
    tries = deadlock_writes(5)

    expect { described_class.new(exception, {}, worker: true).call }.to raise_error(ActiveRecord::Deadlocked)
    expect(tries.size).to eq(2)
  end

  # The deadlock ended the host's transaction too, on MySQL with all its work,
  # so there is nothing left to try again in.
  it "doesn't try again inside a host's open transaction (hardening-1-0-rc2/REQ-110)" do
    RailsErrorDashboard.configuration.isolate_capture_writes = false
    tries = deadlock_writes(1)

    expect(logs.transaction { capture }).to be_nil
    expect(tries.size).to eq(1)
  end

  # after_commit callbacks run inside the transaction call, once the count is
  # stored. A second write would count the error twice.
  it "doesn't try again when the deadlock comes after the write (hardening-1-0-rc2/REQ-110)" do
    group(last_seen: 1.hour.ago, resolved: false, status: "new", resolved_at: nil)
    raised = 0
    allow(RailsErrorDashboard::Services::ErrorBroadcaster).to receive(:broadcast_update) do
      raised += 1
      raise ActiveRecord::Deadlocked, "deadlock detected"
    end

    expect(capture).to be_nil
    expect(raised).to eq(1)
    expect(logs.pluck(:occurrence_count)).to eq([ 4 ])
  end
end
