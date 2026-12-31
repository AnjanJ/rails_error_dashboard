# frozen_string_literal: true

require "rails_helper"
require "support/lock_race"

# hardening-1-0-rc2/REQ-134. The unique group-identity index refused a capture's
# new group because of a group that a delete then took away. The capture looked
# for the group that refused it, found none, and lost the error. Its
# find-and-write now runs once more, as after a deadlock.
RSpec.describe RailsErrorDashboard::Commands::LogError, "a capture refused by a group that then goes" do
  let(:logs) { RailsErrorDashboard::ErrorLog }
  let(:occurrences) { RailsErrorDashboard::ErrorOccurrence }
  let(:grouping) { RailsErrorDashboard::Commands::FindOrIncrementError }
  let(:error) { ArgumentError.new("refused").tap { |raised| raised.set_backtrace([ "#{Rails.root}/app/models/order.rb:3:in 'load'" ]) } }
  let(:announced) { [] }

  before do
    RailsErrorDashboard.reset_configuration!
    RailsErrorDashboard.configuration.async_logging = false
    RailsErrorDashboard.configuration.enable_storm_protection = false
    allow(RailsErrorDashboard::Services::ErrorBroadcaster).to receive(:available?).and_return(false)
    allow(RailsErrorDashboard::PluginRegistry).to receive(:dispatch) do |event, *|
      announced << event if event.start_with?("on_error_")
    end
  end

  after { RailsErrorDashboard.reset_configuration! }

  def capture = described_class.call(error, {})

  # An open group no lookup finds, because it was last seen too long ago, that
  # still holds the identity a new group of today would take.
  def group_in_the_way
    capture.tap do |group|
      group.update_columns(last_seen_at: 2.days.ago)
      announced.clear
    end
  end

  # The group that refuses the INSERT can't be found by the time the capture
  # looks for it, the first `times` times. When only once, it is gone before
  # the second try. Returns how often the write was tried.
  def holder_goes(times)
    tries = []
    allow_any_instance_of(grouping).to receive(:find_or_create).and_wrap_original do |original|
      tries << true
      [ occurrences, logs ].each(&:delete_all) if tries.size > times
      original.call
    end
    allow_any_instance_of(grouping).to receive(:claim_conflicting_row).and_return(nil)
    tries
  end

  it "stores the capture on a new group, and announces it, once (hardening-1-0-rc2/REQ-134)" do
    group = group_in_the_way
    tries = holder_goes(1)

    captured = capture

    expect(tries.size).to eq(2)
    expect(captured).to have_attributes(occurrence_count: 1)
    expect(logs.ids).to eq([ captured.id ])
    expect(captured.id).not_to eq(group.id)
    expect(occurrences.pluck(:error_log_id)).to eq([ captured.id ])
    expect(announced).to eq([ :on_error_logged ])
  end

  it "gives up after a second refusal without raising into the host (hardening-1-0-rc2/REQ-134)" do
    group_in_the_way
    tries = holder_goes(5)

    expect(capture).to be_nil
    expect(tries.size).to eq(2)
    expect([ logs.pluck(:occurrence_count), announced ]).to eq([ [ 1 ], [] ])
  end

  # A refusal is tried again once, and deadlocks for as long as the time lasts:
  # neither uses up the other's.
  it "stores a capture that meets a deadlock and then a refusal (hardening-1-0-rc2/REQ-134, hardening-1-0-rc2/REQ-155)" do
    group_in_the_way
    tries = holder_goes(2)
    deadlocked = false
    allow_any_instance_of(grouping).to receive(:claim_conflicting_row) do
      next if deadlocked

      deadlocked = true
      raise ActiveRecord::Deadlocked, "deadlock detected"
    end

    expect(capture).to have_attributes(occurrence_count: 1)
    expect(tries.size).to eq(3)
    expect([ logs.count, occurrences.count, announced ]).to eq([ 1, 1, [ :on_error_logged ] ])
  end

  it "doesn't try again inside a host's open transaction (hardening-1-0-rc2/REQ-134)" do
    RailsErrorDashboard.configuration.isolate_capture_writes = false
    group_in_the_way
    tries = holder_goes(5)

    expect(logs.transaction { capture }).to be_nil
    expect(tries.size).to eq(1)
  end

  # A commit callback of the host's can raise it too, once the count is stored.
  it "doesn't try again when the refusal comes after the write (hardening-1-0-rc2/REQ-134)" do
    group = capture
    raised = 0
    allow(RailsErrorDashboard::Services::ErrorBroadcaster).to receive(:broadcast_update) do
      raised += 1
      raise ActiveRecord::RecordNotUnique, "not RED's"
    end

    expect(capture).to be_nil
    expect(raised).to eq(1)
    expect(group.reload.occurrence_count).to eq(2)
  end

  describe "beside a delete that has just locked it", :non_transactional do
    self.use_transactional_tests = false

    it "stores the capture on a new group (hardening-1-0-rc2/REQ-134)" do
      skip "PostgreSQL and MySQL: SQLite has one writer at a time" if logs.connection.adapter_name.match?(/sqlite/i)
      group = group_in_the_way

      deleted, captured = LockRace.between(
        -> { RailsErrorDashboard::Commands::BatchDeleteErrors.call([ group.id ]) }, -> { capture },
        pausing_after: /\ASELECT .*[`"]#{logs.table_name}[`"].* FOR UPDATE/
      )

      expect(deleted).to include(success: true, count: 1, errors: [])
      expect(captured).to have_attributes(occurrence_count: 1)
      expect(logs.ids).to eq([ captured.id ])
      expect(occurrences.pluck(:error_log_id)).to eq([ captured.id ])
    end
  end
end
