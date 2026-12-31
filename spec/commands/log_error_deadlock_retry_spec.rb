# frozen_string_literal: true

require "rails_helper"
require "support/lock_race"

# hardening-1-0-rc2/REQ-110, T108. A capture can hold two groups at once, in an
# order it can't choose: a reopen that finds an open group with the same
# identity, or a group resolved while the capture waited for it. A batch delete
# takes the same two by id. The database ends one of them, and when that was
# the capture, the error was lost. Its find-and-write now runs again, for as
# long as capture_connection_timeout from the first deadlock: once wasn't enough
# on MySQL beside deletes without a pause (hardening-1-0-rc2/REQ-155).
RSpec.describe RailsErrorDashboard::Commands::LogError, "a capture the database ends as a deadlock" do
  let(:logs) { RailsErrorDashboard::ErrorLog }
  let(:occurrences) { RailsErrorDashboard::ErrorOccurrence }
  let(:grouping) { RailsErrorDashboard::Commands::FindOrIncrementError }
  let(:application) do
    RailsErrorDashboard::Application.find_or_create_by_name(RailsErrorDashboard.resolved_application_name)
  end
  let(:announced) { [] }
  # Every example's own: see other_groups.
  let(:identity) { "deadlocked-#{SecureRandom.hex(8)}" }
  let(:others) { [] }

  before do
    RailsErrorDashboard.reset_configuration!
    RailsErrorDashboard.configuration.async_logging = false
    RailsErrorDashboard.configuration.enable_storm_protection = false
    allow(RailsErrorDashboard::Services::ErrorBroadcaster).to receive(:available?).and_return(false)
    # Every capture lands on this hash, as a custom fingerprint would put it.
    allow(RailsErrorDashboard::Services::ErrorHashGenerator).to receive(:identities)
      .and_return({ v2: nil, v1: nil, custom: identity })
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
      application_id: application.id, error_type: "ArgumentError", message: "deadlock", error_hash: identity,
      environment: RailsErrorDashboard.configuration.current_environment, occurred_at: last_seen, first_seen_at: last_seen,
      last_seen_at: last_seen, occurrence_count: 3, status: "resolved", resolved: true, resolved_at: last_seen
    ).tap { |row| row.update_columns(columns) if columns.any? }
  end

  # Groups of other errors, for the examples whose writers must both lock the
  # gap an error's group belongs in. In a table with next to no rows MySQL looks
  # the group up by another index than its hash, and there it locks rows: also
  # deleted ones, which it keeps until no open transaction on the server can
  # see them, another example's among them. So the writers met too early, or
  # never, whenever something else kept a transaction open.
  def other_groups
    now = Time.current
    logs.insert_all!(Array.new(50) { |i|
      { application_id: application.id, error_type: "ArgumentError", message: "another", platform: "API", error_hash: "another-#{i}",
        environment: "another", occurred_at: now, first_seen_at: now, last_seen_at: now, resolved: i.odd?, status: i.odd? ? "resolved" : "new",
        created_at: now, updated_at: now }
    })
    others.concat(logs.ids)
  end

  def stored_once(count)
    groups = logs.where.not(id: others)
    expect(groups.pluck(:occurrence_count)).to eq([ count ])
    expect(occurrences.pluck(:error_log_id)).to eq(groups.ids)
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

  # Makes every try, or pause, take this many seconds, by the clock the capture
  # reads.
  def each_try_takes(seconds, tries)
    allow(Process).to receive(:clock_gettime).and_call_original
    allow(Process).to receive(:clock_gettime).with(Process::CLOCK_MONOTONIC).and_wrap_original do |original, *args|
      original.call(*args) + seconds * tries.size
    end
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
      other_groups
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
      expect(logs.where.not(id: others).pluck(:occurrence_count)).to eq([ 2 ])
      expect(occurrences.count).to eq(2)
      expect(announced).to contain_exactly(:on_error_logged, :on_error_recurred)
    ensure
      ActiveSupport::Notifications.unsubscribe(gate) if gate
    end
  end

  describe "beside two writers in a row that take the same place", :non_transactional do
    self.use_transactional_tests = false

    before do
      skip "MySQL only: its gap locks are what the two wait for" unless logs.connection.adapter_name.match?(/mysql|trilogy/i)
      other_groups
    end

    # Locks the gap the capture's group belongs in, and waits to put a group
    # there. InnoDB ends the transaction that has changed fewer rows, so with
    # these applications behind it that is always the capture.
    def rival(number)
      -> do
        logs.transaction do
          RailsErrorDashboard::Application.insert_all!(Array.new(50) { |i| { name: "rival #{number} #{i}", created_at: Time.current, updated_at: Time.current } })
          logs.where(application_id: application.id, error_hash: identity).lock.to_a
          group(last_seen: Time.current, resolved: false, status: "new", resolved_at: nil)
          raise ActiveRecord::Rollback
        end
      end
    end

    it "stores the capture, once (hardening-1-0-rc2/REQ-155)" do
      # Finding out that a rival waits takes longer than the default.
      RailsErrorDashboard.configuration.capture_connection_timeout = LockRace::WAIT
      arrived = Queue.new
      go = Queue.new
      left = 2
      rivals = []
      gate = ActiveSupport::Notifications.subscribe("sql.active_record") do |*, payload|
        next unless Thread.current[:capturing] && left.positive?

        # A new try meets the next rival alone: this one has gone by then.
        rivals.each { |thread| LockRace.finish(thread) } if payload[:sql].start_with?("BEGIN")
        next unless payload[:sql].start_with?("SAVEPOINT")

        left -= 1
        arrived << true
        go.pop(timeout: LockRace::WAIT)
      end

      capturing = captured = nil
      refused = deadlocks do
        capturing = LockRace.connected { Thread.current[:capturing] = true; capture }
        [ 1, 2 ].each do |number|
          arrived.pop(timeout: LockRace::WAIT) || raise("the capture never came to its INSERT")
          rivals << LockRace.connected(&rival(number))
          LockRace.wait_until("the rival never waited") { LockRace.waiting >= 1 }
          go << true
        end
        captured = LockRace.finish(capturing)
        rivals.each { |thread| LockRace.finish(thread) }
      end

      expect(refused.size).to eq(2)
      expect(captured).to be_a(logs)
      stored_once(1)
    ensure
      ActiveSupport::Notifications.unsubscribe(gate) if gate
      [ capturing, *rivals ].compact.each(&:kill).each(&:join)
    end
  end

  it "counts on its group once after two deadlocks in a row (hardening-1-0-rc2/REQ-155)" do
    group(last_seen: 1.hour.ago, resolved: false, status: "new", resolved_at: nil)
    tries = deadlock_writes(2)

    expect(capture).to be_a(logs)
    expect(tries.size).to eq(3)
    stored_once(4)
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

  # The time runs from the first deadlock, at 4 s here: tries begin at 4, 8 and
  # 12 s, and none at 16.
  it "begins no try once capture_connection_timeout is over, without raising into the host (hardening-1-0-rc2/REQ-155)" do
    RailsErrorDashboard.configuration.capture_connection_timeout = 10
    tries = deadlock_writes(50)
    each_try_takes(4, tries)

    expect(capture).to be_nil
    expect(tries.size).to eq(4)
    expect([ logs.count, occurrences.count, announced ]).to eq([ 0, 0, [] ])
  end

  # PostgreSQL finds a deadlock only after a second, so there the time is over
  # when the second one is found.
  it "tries once more however short the time is (hardening-1-0-rc2/REQ-110, hardening-1-0-rc2/REQ-155)" do
    tries = deadlock_writes(50)
    each_try_takes(1, tries)

    expect(capture).to be_nil
    expect(tries.size).to eq(2)
  end

  # Two captures that both try again at once keep ending each other: up to
  # eleven times running, beside deletes that never pause.
  describe "between tries" do
    let(:pauses) { [] }

    before do
      allow_any_instance_of(grouping).to receive(:rand).and_return(0.5, 1.0)
      allow_any_instance_of(grouping).to receive(:sleep) { |_, seconds| pauses << seconds }
    end

    it "waits a random part of 10 ms (hardening-1-0-rc2/REQ-155)" do
      RailsErrorDashboard.configuration.capture_connection_timeout = 10
      deadlock_writes(2)

      expect(capture).to be_a(logs)
      expect(pauses).to eq([ 0.005, 0.01 ])
    end

    it "waits no longer than the time that is left (hardening-1-0-rc2/REQ-155)" do
      RailsErrorDashboard.configuration.capture_connection_timeout = 0.004
      deadlock_writes(1)

      expect(capture).to be_a(logs)
      expect(pauses).to match([ be_within(0.0001).of(0.002) ])
    end

    # A pause can take longer than it was asked to. At 6 s each, the second one
    # ends 12 s after the first deadlock.
    it "begins no try when the pause outlasted the time (hardening-1-0-rc2/REQ-172)" do
      RailsErrorDashboard.configuration.capture_connection_timeout = 10
      tries = deadlock_writes(50)
      each_try_takes(6, pauses)

      expect(capture).to be_nil
      expect([ tries.size, pauses.size ]).to eq([ 2, 2 ])
    end

    it "still tries once more when the first pause did (hardening-1-0-rc2/REQ-155)" do
      deadlock_writes(1)
      each_try_takes(6, pauses)

      expect(capture).to be_a(logs)
      stored_once(1)
    end
  end

  it "leaves a deadlock after that in the capture job to the job's own retry (hardening-1-0-rc2/REQ-110, hardening-1-0-rc2/REQ-155)" do
    RailsErrorDashboard.configuration.capture_connection_timeout = 10
    tries = deadlock_writes(50)
    each_try_takes(4, tries)

    expect { described_class.new(exception, {}, worker: true).call }.to raise_error(ActiveRecord::Deadlocked)
    expect(tries.size).to eq(4)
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

  # The occurrence is written in a transaction of its own, after the group's.
  # Losing it leaves the group counting an event that has no row.
  describe "over its occurrence" do
    before { group(last_seen: 1.hour.ago, resolved: false, status: "new", resolved_at: nil) }

    # Raises after the occurrence is written and before its transaction commits.
    # Returns how often the write was tried.
    def deadlock_occurrences(times)
      tries = []
      allow(occurrences).to receive(:create).and_wrap_original do |original, *args|
        original.call(*args).tap do
          tries << true
          raise ActiveRecord::Deadlocked, "deadlock detected" if tries.size <= times
        end
      end
      tries
    end

    it "stores it once after two deadlocks in a row (hardening-1-0-rc2/REQ-155)" do
      tries = deadlock_occurrences(2)

      expect(capture).to be_a(logs)
      expect(tries.size).to eq(3)
      stored_once(4)
    end

    it "begins no try once capture_connection_timeout is over, and keeps the count (hardening-1-0-rc2/REQ-155)" do
      RailsErrorDashboard.configuration.capture_connection_timeout = 10
      tries = deadlock_occurrences(50)
      each_try_takes(4, tries)

      expect(capture).to be_a(logs)
      expect(tries.size).to eq(4)
      expect([ logs.pluck(:occurrence_count), occurrences.count ]).to eq([ [ 4 ], 0 ])
    end

    it "tries once more however short the time is (hardening-1-0-rc2/REQ-155)" do
      tries = deadlock_occurrences(1)
      each_try_takes(1, tries)

      expect(capture).to be_a(logs)
      expect(tries.size).to eq(2)
      stored_once(4)
    end

    # One limit for the two writes, from the first refusal of either. That is at
    # 4 s here, so it is over at 14. It bounds the tries after each write's
    # second, which a first refusal always gets.
    describe "after its group's" do
      let(:tries) { [] }

      before do
        RailsErrorDashboard.configuration.capture_connection_timeout = 10
        each_try_takes(4, tries)
      end

      # Refuses the group's write this many times, and the occurrence's this
      # many: by default for as long as it is tried, up to 50. Each try of
      # either takes its time.
      def refuse_both(times, with: ActiveRecord::Deadlocked, occurrence: 50)
        allow_any_instance_of(grouping).to receive(:move_to_current_hash).and_wrap_original do |original, error|
          original.call(error).tap do
            tries << :group
            raise with, "refused" if tries.size <= times
          end
        end
        allow(occurrences).to receive(:create).and_wrap_original do |original, *args|
          original.call(*args).tap do
            tries << :occurrence
            raise ActiveRecord::Deadlocked, "deadlock detected" if tries.count(:occurrence) <= occurrence
          end
        end
      end

      it "begins no try once the time from the group's first deadlock is over (hardening-1-0-rc2/REQ-172)" do
        refuse_both(1)

        expect(capture).to be_a(logs)
        # The occurrence's are refused at 12 and 16 s.
        expect(tries).to eq([ :group ] * 2 + [ :occurrence ] * 2)
        expect([ logs.pluck(:occurrence_count), occurrences.count ]).to eq([ [ 4 ], 0 ])
      end

      # Or the group would count an event with no row. PostgreSQL finds a
      # deadlock only after a second, so there the group's one is enough.
      it "is stored after one deadlock though the group's tries took all the time (hardening-1-0-rc2/REQ-172)" do
        refuse_both(2, occurrence: 1)

        expect(capture).to be_a(logs)
        expect(tries).to eq([ :group ] * 3 + [ :occurrence ] * 2)
        stored_once(4)
      end

      it "is tried again only once when the group's tries took all the time (hardening-1-0-rc2/REQ-172)" do
        refuse_both(2)

        expect(capture).to be_a(logs)
        expect(tries).to eq([ :group ] * 3 + [ :occurrence ] * 2)
        expect([ logs.pluck(:occurrence_count), occurrences.count ]).to eq([ [ 4 ], 0 ])
      end

      it "counts the time from the unique index's refusal too (hardening-1-0-rc2/REQ-172)" do
        refuse_both(1, with: ActiveRecord::RecordNotUnique)

        expect(capture).to be_a(logs)
        expect(tries).to eq([ :group ] * 2 + [ :occurrence ] * 2)
      end

      it "gives the next capture a time of its own (hardening-1-0-rc2/REQ-172)" do
        refuse_both(1)
        capture
        tries.clear

        expect(capture).to be_a(logs)
        expect(tries).to eq([ :group ] * 2 + [ :occurrence ] * 2)
      end
    end

    # Only a deadlock of the occurrence's own write costs it its context.
    it "keeps its context when only its group's write met a deadlock (hardening-1-0-rc2/REQ-172)" do
      deadlock_writes(1)
      allow(RailsErrorDashboard::Commands::RecordOccurrenceContext).to receive(:call).and_call_original

      expect(capture).to be_a(logs)
      expect(RailsErrorDashboard::Commands::RecordOccurrenceContext).to have_received(:call).once
      stored_once(4)
    end

    it "doesn't try again inside a host's open transaction (hardening-1-0-rc2/REQ-155)" do
      RailsErrorDashboard.configuration.isolate_capture_writes = false
      tries = deadlock_occurrences(1)

      logs.transaction { capture }
      expect(tries.size).to eq(1)
    end

    # What a commit callback of the host's can do, once the row is stored.
    it "doesn't try again when the deadlock comes after the write (hardening-1-0-rc2/REQ-155)" do
      raised = 0
      allow(RailsErrorDashboard::Commands::RecordOccurrenceContext).to receive(:call) do
        occurrences.current_transaction.after_commit do
          raised += 1
          raise ActiveRecord::Deadlocked, "deadlock detected"
        end
      end

      expect(capture).to be_a(logs)
      expect(raised).to eq(1)
      stored_once(4)
    end
  end

  describe "over its occurrence, beside two deletes in a row", :non_transactional do
    self.use_transactional_tests = false

    before do
      skip "MySQL only: there a delete locks the gap the occurrence belongs in" unless logs.connection.adapter_name.match?(/mysql|trilogy/i)
    end

    # Locks the group's occurrences and the gap the new one belongs in, waits
    # for the capture to wait there, with its group locked for the foreign key,
    # and then wants the group. InnoDB ends the transaction that has changed
    # fewer rows, which is the capture.
    def rival(number, row, holding)
      -> do
        logs.transaction do
          RailsErrorDashboard::Application.insert_all!(Array.new(50) { |i| { name: "rival #{number} #{i}", created_at: Time.current, updated_at: Time.current } })
          occurrences.where(error_log_id: row.id).delete_all
          holding << true
          LockRace.wait_until("the capture never waited") { LockRace.waiting >= 1 }
          logs.where(id: row.id).lock.pick(:id)
          raise ActiveRecord::Rollback
        end
      end
    end

    it "stores the occurrence, once (hardening-1-0-rc2/REQ-155)" do
      # Finding out that the capture waits takes longer than the default.
      RailsErrorDashboard.configuration.capture_connection_timeout = LockRace::WAIT
      row = group(last_seen: 1.hour.ago, resolved: false, status: "new", resolved_at: nil)
      begun = 0
      rivals = []
      gate = ActiveSupport::Notifications.subscribe("sql.active_record") do |*, payload|
        next unless Thread.current[:capturing] && payload[:sql].start_with?("BEGIN")

        # The first is the group's; the next two are the occurrence's.
        begun += 1
        rivals.each { |thread| LockRace.finish(thread) }
        next unless begun.between?(2, 3)

        holding = Queue.new
        rivals << LockRace.connected(&rival(begun, row, holding))
        holding.pop(timeout: LockRace::WAIT)
      end

      capturing = captured = nil
      refused = deadlocks do
        capturing = LockRace.connected { Thread.current[:capturing] = true; capture }
        captured = LockRace.finish(capturing)
        rivals.each { |thread| LockRace.finish(thread) }
      end

      expect(refused).to match([ /\AINSERT INTO .*error_occurrences/ ] * 2)
      expect(captured).to eq(row)
      stored_once(4)
    ensure
      ActiveSupport::Notifications.unsubscribe(gate) if gate
      [ capturing, *rivals ].compact.each(&:kill).each(&:join)
    end
  end
end
