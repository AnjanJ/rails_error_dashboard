# frozen_string_literal: true

require "rails_helper"
require "support/lock_race"

# hardening-1-0-rc2/REQ-135 and REQ-136. Occurrence retention, a delete of
# groups and a capture, on two connections, each stopped where the other could
# leave a row behind for a group or an occurrence that is gone, or count an
# event twice.
RSpec.describe "Occurrence retention, a delete and a capture at once", :non_transactional do
  self.use_transactional_tests = false

  let(:job) { RailsErrorDashboard::RetentionCleanupJob }
  let(:logs) { RailsErrorDashboard::ErrorLog }
  let(:occurrences) { RailsErrorDashboard::ErrorOccurrence }
  let(:contexts) { RailsErrorDashboard::ErrorOccurrenceContext }
  let(:buckets) { RailsErrorDashboard::EventCount }

  before do
    skip "PostgreSQL and MySQL: SQLite has one writer at a time" if logs.connection.adapter_name.match?(/sqlite/i)
    RailsErrorDashboard.reset_configuration!
    RailsErrorDashboard.configuration.async_logging = false
    RailsErrorDashboard.configuration.enable_storm_protection = false
    RailsErrorDashboard.configuration.enable_system_health = true
    allow(RailsErrorDashboard::Services::ErrorBroadcaster).to receive(:available?).and_return(false)
  end

  after { RailsErrorDashboard.reset_configuration! }

  def statement(verb, model) = /\A#{verb} .*[`"]#{model.table_name}[`"]/

  # An occurrence older than its retention, with its context.
  def old_occurrence(group, at: 40.days.ago)
    occurrences.create!(error_log_id: group.id, occurred_at: at).tap do |occurrence|
      contexts.create!(error_occurrence: occurrence, error_log_id: group.id, system_health: "{}", created_at: at)
    end
  end

  def live_group = create(:error_log, occurred_at: 41.days.ago, last_seen_at: 1.hour.ago)

  def retaining = -> { job.delete_old_occurrences(30.days.ago) }

  def deleting(group) = -> { RailsErrorDashboard::Commands::BatchDeleteErrors.call([ group.id ]) }

  def orphans = [ contexts, buckets ].sum { |model| model.where.not(error_log_id: logs.select(:id)).count }

  # The statements the database refused as a deadlock while the block ran. A
  # batch delete that loses one tries again, so its result doesn't show it.
  def deadlocks
    refused = []
    counter = ActiveSupport::Notifications.subscribe("sql.active_record") do |*, payload|
      refused << payload[:sql] if payload[:exception_object].is_a?(ActiveRecord::Deadlocked)
    end
    yield
    refused
  ensure
    ActiveSupport::Notifications.unsubscribe(counter)
  end

  # Where retention has the batch it is about to count, and where it has
  # counted it.
  {
    "the occurrences are read" => -> { /\ASELECT .*[`"]error_log_id[`"].*occurred_at.* FROM [`"]#{occurrences.table_name}[`"]/ },
    "their buckets are written" => -> { statement("INSERT INTO", buckets) }
  }.each do |moment, pausing_after|
    it "counts an event once when a second run starts after #{moment} (hardening-1-0-rc2/REQ-135)" do
      group = live_group
      3.times { old_occurrence(group) }

      runs = LockRace.between(retaining, retaining, pausing_after: instance_exec(&pausing_after))

      expect(buckets.where(error_log_id: group.id).sum(:count)).to eq(3)
      expect(runs).to eq([ 3, 0 ])
      expect([ occurrences.count, contexts.count ]).to eq([ 0, 0 ])
    end

    it "leaves no bucket for a group deleted after #{moment} (hardening-1-0-rc2/REQ-135)" do
      group = live_group
      3.times { old_occurrence(group) }

      retained, deleted = LockRace.between(retaining, deleting(group), pausing_after: instance_exec(&pausing_after))

      expect(orphans).to eq(0)
      expect(retained).to eq(3)
      expect(deleted).to include(success: true, count: 1, errors: [])
      expect(logs.exists?(group.id)).to be(false)
    end
  end

  # A lock whose condition names another column than the id, MySQL can take
  # through that column's index: the index entry first, and then the row. The
  # DELETE of one that holds the row wants the entry.
  it "takes no deadlock from a delete that has the occurrences already (hardening-1-0-rc2/REQ-135)" do
    group = live_group
    now = Time.current
    rows = [ now ] * 400 + [ 40.days.ago ] * 40
    occurrences.insert_all(rows.map { |at| { error_log_id: group.id, occurred_at: at, created_at: now, updated_at: now } })
    deleted = retained = nil

    refused = deadlocks do
      deleted, retained = LockRace.between(deleting(group), retaining, pausing_after: /\ASELECT .*error_occurrences.* FOR UPDATE/)
    end

    expect(refused).to eq([])
    expect(deleted).to include(success: true, count: 1, errors: [])
    expect(retained).to eq(0)
    expect(orphans).to eq(0)
  end

  # An event reported late: its occurrence is old already, and arrives after
  # the delete has cleared the group of the others. So the delete meets it in
  # its last transaction, which holds the group.
  it "leaves no bucket for a late occurrence it counts while a delete ends, and both finish (hardening-1-0-rc2/REQ-135)" do
    group = live_group
    counted = Queue.new
    retention = deleted = nil

    # The patterns are the last of the dependents.
    late = lambda do
      deleted = LockRace.while_paused(deleting(group), after: statement("SELECT", RailsErrorDashboard::CascadePattern)) do
        LockRace.elsewhere { old_occurrence(group) }
        retention = LockRace.connected do
          LockRace.while_paused(retaining, after: statement("INSERT INTO", buckets)) do
            counted << true
            LockRace.wait_until("the delete never met retention") { LockRace.waiting >= 1 }
          end
        end
        counted.pop(timeout: LockRace::WAIT) || raise("retention never counted the occurrence")
      end
      LockRace.finish(retention)
    end

    expect(deadlocks(&late)).to eq([])
    expect(retention.value).to eq(1)
    expect(deleted).to include(success: true, count: 1, errors: [])
    expect(orphans).to eq(0)
  end

  it "takes the occurrences in the order a delete does, wherever they lie in the table (hardening-1-0-rc2/REQ-135)" do
    skip "PostgreSQL only: MySQL keeps a table in the order of its ids" unless logs.connection.adapter_name == "PostgreSQL"
    group = live_group
    first, second, _third = Array.new(3) { old_occurrence(group) }
    [ first, second ].each { |row| occurrences.where(id: row.id).update_all("updated_at = updated_at") }
    scanning = lambda do
      settings = %w[enable_indexscan enable_bitmapscan]
      settings.each { |name| logs.connection.execute("SET #{name} = off") }
      deleting(group).call
    ensure
      settings.each { |name| logs.connection.execute("RESET #{name}") }
    end

    retained = deleted = nil
    refused = deadlocks { retained, deleted = LockRace.behind(second, retaining, scanning) }

    expect(refused).to eq([])
    expect(retained).to eq(3)
    expect(deleted).to include(success: true, count: 1, errors: [])
    expect(orphans).to eq(0)
  end

  # The capture writes the occurrence, and then its context.
  describe "a capture's context" do
    let(:error) { ArgumentError.new("context").tap { |raised| raised.set_backtrace([ "#{Rails.root}/app/models/order.rb:3:in 'load'" ]) } }

    def capture = RailsErrorDashboard::Commands::LogError.call(error, {})

    it "goes with its occurrence when the error is deleted between the two (hardening-1-0-rc2/REQ-136)" do
      group = capture
      expect(contexts.count).to eq(1)

      # The table is asked for between the two.
      allow(contexts).to receive(:table_exists?).and_wrap_original do |original|
        original.call.tap { logs.connection.select_value("SELECT 'before the context'") if Thread.current[:capturing] }
      end
      captured, deleted = LockRace.between(-> { Thread.current[:capturing] = true; capture }, deleting(group),
                                           pausing_after: /\ASELECT 'before the context'/)

      expect(captured).to have_attributes(id: group.id, occurrence_count: 2)
      expect(deleted).to include(success: true, count: 1, errors: [])
      expect([ logs.count, occurrences.count, contexts.count ]).to eq([ 0, 0, 0 ])
    end

    # MySQL ends the whole transaction, and the occurrence in it, when it ends
    # the context's INSERT as a deadlock. It ends the one that wrote less.
    it "costs the capture no occurrence when a deadlock over it ends their transaction (hardening-1-0-rc2/REQ-136)" do
      skip "MySQL only: PostgreSQL goes back to the savepoint" unless logs.connection.adapter_name.match?(/mysql|trilogy/i)
      group = capture
      seen = 1.day.ago
      written = Array.new(50) do |i|
        { application_id: group.application_id, error_type: "Other", message: "m", error_hash: "other-#{i}",
          occurred_at: seen, created_at: seen, updated_at: seen }
      end
      refused = []
      counter = ActiveSupport::Notifications.subscribe("sql.active_record") do |*, payload|
        refused << payload[:sql] if payload[:exception_object].is_a?(ActiveRecord::Deadlocked)
      end
      other = nil
      ready = Queue.new

      captured = LockRace.while_paused(-> { capture }, after: statement("INSERT INTO", occurrences)) do
        other = LockRace.connected do
          logs.transaction do
            logs.insert_all(written)
            contexts.where(error_log_id: group.id).lock.pluck(:id)
            ready << true
            LockRace.wait_until("the context never waited") { LockRace.waiting >= 1 }
            occurrences.order(id: :desc).lock.pick(:id)
          end
        end
        ready.pop(timeout: LockRace::WAIT) || raise("the other transaction never started")
      end
      LockRace.finish(other)

      expect(refused).to contain_exactly(statement("INSERT INTO", contexts))
      expect(captured).to have_attributes(id: group.id, occurrence_count: 2)
      # The first capture's, with its context, and this one's.
      expect([ occurrences.count, contexts.count ]).to eq([ 2, 1 ])
    ensure
      ActiveSupport::Notifications.unsubscribe(counter) if counter
    end
  end
end
