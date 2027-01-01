# frozen_string_literal: true

require "rails_helper"

# Solid Queue is never loaded into the test process (see the Gemfile), so these
# stand in for its models: real ones, on tables the group below creates, so a
# count is a real statement on the host's connection.
module CaptureInHostTransactionSpec
  class Row < ActiveRecord::Base
    self.table_name = "red_host_transaction_rows"
  end

  class QueueRecord < ActiveRecord::Base
    self.abstract_class = true
  end

  # What a queue in the host's database writes when a job is enqueued.
  class QueuedJob < QueueRecord
    self.table_name = "red_host_transaction_jobs"
  end

  EXECUTIONS = %w[Ready Scheduled Claimed Failed Blocked].freeze

  EXECUTIONS.each do |kind|
    const_set("#{kind}Execution", Class.new(QueueRecord) { self.table_name = "red_host_transaction_#{kind.downcase}" })
    const_set("Missing#{kind}Execution", Class.new(QueueRecord) { self.table_name = "red_host_transaction_no_#{kind.downcase}" })
  end
end

# hardening-1-0-rc2/REQ-179. A capture inside a host transaction counted the
# queue's tables there, whether or not that queue was the adapter in use. On
# PostgreSQL a count that fails aborts the transaction, and the host's rows
# with it. The storm gate's flush job was enqueued there as well, and a
# rollback took the counts it carried.
#
# Committed rows (:non_transactional): a test's own transaction is an open one
# to the queue counts, so none would be taken.
RSpec.describe "A capture inside a host transaction", :non_transactional do
  self.use_transactional_tests = false

  let(:spec) { CaptureInHostTransactionSpec }
  let(:logs) { RailsErrorDashboard::ErrorLog }
  let(:config) { RailsErrorDashboard.configuration }
  let(:snapshot) { RailsErrorDashboard::Services::SystemHealthSnapshot }
  let(:gate) { RailsErrorDashboard::Services::StormProtection::Gate }
  let(:job_class) { RailsErrorDashboard::AsyncErrorLoggingJob }
  let(:counts) { { "adapter" => "solid_queue", "ready" => 2, "scheduled" => 0, "claimed" => 0, "failed" => 1, "blocked" => 0 } }

  before(:all) do
    connection = ActiveRecord::Base.lease_connection
    connection.create_table(CaptureInHostTransactionSpec::Row.table_name, if_not_exists: true) { |t| t.string :name }
    connection.create_table(CaptureInHostTransactionSpec::QueuedJob.table_name, if_not_exists: true) { |t| t.string :name }
    CaptureInHostTransactionSpec::EXECUTIONS.each do |kind|
      connection.create_table("red_host_transaction_#{kind.downcase}", if_not_exists: true) { |t| t.string :name }
    end
  end

  after(:all) do
    connection = ActiveRecord::Base.lease_connection
    [ "rows", "jobs", *CaptureInHostTransactionSpec::EXECUTIONS.map(&:downcase) ].each do |name|
      connection.drop_table("red_host_transaction_#{name}", if_exists: true)
    end
  end

  before do
    RailsErrorDashboard.reset_configuration!
    config.enable_storm_protection = false
    config.sampling_rate = 1.0
    config.enable_system_health = true
    config.async_logging = false
    allow(RailsErrorDashboard::Services::ErrorBroadcaster).to receive(:available?).and_return(false)
    snapshot.reset_queue_stats_cache!
    gate.reset!
    2.times { spec::ReadyExecution.create!(name: "job") }
    spec::FailedExecution.create!(name: "job")
  end

  after do
    Thread.current[:rails_error_dashboard_reported_errors] = nil
    snapshot.reset_queue_stats_cache!
    gate.reset!
    RailsErrorDashboard.reset_configuration!
  end

  def load_solid_queue(adapter: "solid_queue", tables: true)
    stub_const("SolidQueue", Module.new)
    stub_const("SolidQueue::Record", spec::QueueRecord)
    spec::EXECUTIONS.each do |kind|
      stub_const("SolidQueue::#{kind}Execution", spec.const_get("#{"Missing" unless tables}#{kind}Execution"))
    end
    allow(ActiveJob::Base).to receive(:queue_adapter_name).and_return(adapter)
  end

  def report(message = "host transaction probe")
    error = RuntimeError.new(message)
    error.set_backtrace([ "#{Rails.root}/app/models/order.rb:12:in 'save'" ])
    Rails.error.report(error, handled: true, severity: :error)
  end

  # Every statement this thread runs in the block. Other threads' (Rails'
  # pool reaper, for one) aren't the capture's.
  def statements
    seen = []
    thread = Thread.current
    subscriber = ActiveSupport::Notifications.subscribe("sql.active_record") do |*, payload|
      seen << payload[:sql] if Thread.current == thread
    end
    yield
    seen
  ensure
    ActiveSupport::Notifications.unsubscribe(subscriber)
  end

  # Every statement on a queue table, whatever its form: a COUNT, or on Rails 7.2 the
  # schema lookup that runs (and, for a missing table, fails) before it.
  def queue_reads(seen) = seen.grep(/red_host_transaction_(?!rows\b|jobs\b)/i)

  def stored_queue
    JSON.parse(logs.last.system_health)["job_queue"]
  end

  def postgresql? = ActiveRecord::Base.connection_db_config.adapter.to_s.match?(/postg/)

  # The host writes, RED captures, the host writes again. Returns what RED ran
  # in between.
  def host_transaction(**options)
    inside = nil
    ActiveRecord::Base.transaction(**options) do
      spec::Row.create!(name: "before")
      inside = statements { report }
      spec::Row.create!(name: "after")
    end
    inside
  end

  describe "with the queue counts of the adapter in use" do
    %i[sync async].each do |mode|
      it "runs no statement there, and stores the counts taken once it has ended, with #{mode} capture (hardening-1-0-rc2/REQ-179)" do
        load_solid_queue
        config.async_logging = mode == :async

        expect(host_transaction).to eq([])

        perform_enqueued_jobs(only: job_class) if mode == :async
        expect(spec::Row.count).to eq(2)
        expect(stored_queue).to eq(counts)
      end
    end

    it "runs no statement in a transaction the host hasn't used yet (hardening-1-0-rc2/REQ-179)" do
      load_solid_queue

      inside = nil
      ActiveRecord::Base.transaction { inside = statements { report } }

      expect(inside).to eq([])
      expect(stored_queue).to eq(counts)
    end

    it "reads Sidekiq's counts once the transaction has ended, so a slow Redis can't hold it open (hardening-1-0-rc2/REQ-179)" do
      open_at_read = []
      stub_const("Sidekiq::Stats", Class.new do
        define_method(:initialize) { open_at_read << ActiveRecord::Base.lease_connection.transaction_open? }
        %i[enqueued processed failed dead_size scheduled_size retry_size workers_size].each { |name| define_method(name) { 3 } }
      end)

      host_transaction

      expect(open_at_read).to eq([ false ])
      expect(stored_queue).to include("adapter" => "sidekiq", "enqueued" => 3)
    end

    it "takes the counts after a rollback too, and keeps the rest of the snapshot as reported (hardening-1-0-rc2/REQ-179)" do
      load_solid_queue
      reported_at = nil
      ActiveRecord::Base.transaction do
        spec::ReadyExecution.create!(name: "rolled back")
        reported_at = Time.current
        report
        travel 10.minutes
        raise ActiveRecord::Rollback
      end

      expect(stored_queue).to eq(counts)
      expect(Time.iso8601(JSON.parse(logs.last.system_health)["captured_at"])).to be_within(2.seconds).of(reported_at)
    ensure
      travel_back
    end

    it "serves counts that are still fresh, and never caches a count it skipped (hardening-1-0-rc2/REQ-179)" do
      load_solid_queue
      inside = nil
      ActiveRecord::Base.transaction do
        spec::Row.create!(name: "host")
        inside = snapshot.capture[:job_queue]
      end
      cached = snapshot.queue_stats_cache.get
      snapshot.capture
      fresh = ActiveRecord::Base.transaction { snapshot.capture[:job_queue] }

      expect(inside).to eq(adapter: "solid_queue")
      expect(cached).to be_nil
      expect(fresh).to include(ready: 2, failed: 1, cached_age_seconds: be_a(Float))
    end

    # CaptureWriteGuard.transaction_open? leaves these out, as Rails offers
    # them no callbacks: the capture is written inside, the counts aren't taken.
    it "counts nothing in a joinable: false transaction (hardening-1-0-rc2/REQ-179)" do
      load_solid_queue

      expect(queue_reads(host_transaction(joinable: false))).to eq([])
      expect(stored_queue).to eq("adapter" => "solid_queue")
    end

    it "counts nothing there with isolate_capture_writes off, when only RED's own tables are touched (hardening-1-0-rc2/REQ-179)" do
      load_solid_queue
      config.isolate_capture_writes = false
      report("warms the schema cache")
      snapshot.reset_queue_stats_cache!

      inside = host_transaction

      expect(inside.grep_v(/rails_error_dashboard_|SAVEPOINT/i)).to eq([])
      expect(inside).not_to be_empty
      expect(spec::Row.count).to eq(2)
      expect(stored_queue).to eq("adapter" => "solid_queue")
    end
  end

  describe "when a count would fail" do
    it "commits with Solid Queue loaded and not the adapter, and Job Health names the adapter in use (hardening-1-0-rc2/REQ-179)" do
      load_solid_queue(adapter: "async", tables: false)

      expect { host_transaction }.not_to raise_error

      expect(spec::Row.count).to eq(2)
      outside = statements { report("outside any transaction") }
      expect(outside.grep(/red_host_transaction_/)).to eq([])
      entries = RailsErrorDashboard::Queries::JobHealthSummary.call(30)[:entries]
      expect(entries.map { |entry| entry.except(:error_id, :occurred_at) }.uniq).to eq([ { adapter: "async" } ])
    end

    it "commits with the tables of the adapter in use missing, and stops at the first failed count (hardening-1-0-rc2/REQ-179)" do
      load_solid_queue(tables: false)
      after_commit = statements { expect { host_transaction }.not_to raise_error }

      expect(spec::Row.count).to eq(2)
      expect(queue_reads(after_commit).size).to eq(1)
      expect(stored_queue).to eq("adapter" => "solid_queue")
      expect(RailsErrorDashboard::Queries::JobHealthSummary.call(30)[:entries].sole).to include(adapter: "solid_queue", ready: nil)
    end

    # A role every PostgreSQL has, with no right to read the queue's tables.
    it "commits with the adapter in use refused permission (hardening-1-0-rc2/REQ-179)" do
      skip "PostgreSQL only: a failed statement aborts the transaction there" unless postgresql?
      load_solid_queue

      expect {
        ActiveRecord::Base.transaction do
          spec::Row.create!(name: "before")
          ActiveRecord::Base.lease_connection.execute("SET LOCAL ROLE pg_signal_backend")
          report
          ActiveRecord::Base.lease_connection.execute("RESET ROLE")
          spec::Row.create!(name: "after")
        end
      }.not_to raise_error

      expect(spec::Row.count).to eq(2)
      expect(stored_queue).to eq(counts)
    end
  end

  describe "with the queue on a connection of its own" do
    around do |example|
      primary = ActiveRecord::Base.connection_db_config
      settings = primary.configuration_hash.merge(pool: 1, checkout_timeout: 1)
      own = ActiveRecord::DatabaseConfigurations::HashConfig.new(primary.env_name, "queue", settings)
      spec::QueueRecord.connects_to(database: { writing: own, reading: own })
      example.run
    ensure
      [ ActiveRecord.writing_role, ActiveRecord.reading_role ].each do |role|
        ActiveRecord::Base.connection_handler.remove_connection_pool(spec::QueueRecord.name, role: role)
      end
      spec::QueueRecord.connection_specification_name = nil
      spec::QueueRecord.connection_class = false
    end

    it "counts nothing while that connection has a transaction open (hardening-1-0-rc2/REQ-179)" do
      load_solid_queue

      seen = nil
      spec::QueueRecord.transaction { seen = statements { report } }

      expect(queue_reads(seen)).to eq([])
      expect(stored_queue).to eq("adapter" => "solid_queue")
    end

    it "waits for that pool once, for capture_connection_timeout, when it has run dry (hardening-1-0-rc2/REQ-179)" do
      load_solid_queue
      pool = spec::QueueRecord.connection_pool
      pool.release_connection
      RailsErrorDashboard::Services::CaptureWriteGuard.lease { nil } # installs the bound before the spy
      ready = Queue.new
      release = Queue.new
      holder = Thread.new { pool.with_connection { ready << true; release.pop } }
      ready.pop
      allow(pool).to receive(:acquire_connection).and_call_original

      host_transaction

      expect(pool).to have_received(:acquire_connection).with(config.capture_connection_timeout).once
      expect(stored_queue).to eq("adapter" => "solid_queue")
    ensure
      release << true
      holder&.join
    end
  end

  # A queue in the host's database: each enqueue writes a row on the host's
  # connection, and a rollback takes it, as Solid Queue's does.
  describe "with the storm gate's jobs on a queue in the host's database" do
    let(:handed_off) { [] }

    before do
      config.enable_storm_protection = true
      config.enable_system_health = false
      allow(gate.breaker).to receive(:record!).and_return(:open)
      [ RailsErrorDashboard::StormFlushJob, RailsErrorDashboard::StormNotificationJob ].each do |storm_job|
        allow(storm_job).to receive(:perform_later) do |**arguments|
          handed_off << arguments
          spec::QueuedJob.create!(name: storm_job.name)
          instance_double(storm_job, successfully_enqueued?: true)
        end
      end
    end

    def flush_due = gate.instance_variable_set(:@last_flush, 0)

    def flushed = handed_off.sum { |arguments| arguments.fetch(:entries, []).sum { |entry| entry["count"] } }

    { "commits" => false, "rolls back" => true }.each do |ending, rollback|
      [ true, false ].each do |isolated|
        it "flushes once the transaction #{ending}, losing no count, with isolate_capture_writes #{isolated ? "on" : "off"} (hardening-1-0-rc2/REQ-179)" do
          config.isolate_capture_writes = isolated
          flush_due
          inside = nil
          ActiveRecord::Base.transaction do
            spec::Row.create!(name: "host")
            inside = statements { 3.times { report } }
            raise ActiveRecord::Rollback if rollback
          end

          expect(inside).to eq([])
          expect(spec::QueuedJob.where(name: "RailsErrorDashboard::StormFlushJob").count).to eq(1)
          expect(flushed).to eq(3)
          expect(gate.count_buffer.any?).to be(false)
        end
      end
    end

    it "keeps the counts for the next flush when a host callback raises before RED's runs (hardening-1-0-rc2/REQ-179)" do
      flush_due
      expect {
        ActiveRecord::Base.transaction do
          ActiveRecord::Base.current_transaction.after_commit { raise "host callback" }
          spec::Row.create!(name: "host")
          report
        end
      }.to raise_error("host callback")

      expect(handed_off).to eq([])
      flush_due
      gate.flush_if_due!
      expect(flushed).to eq(1)
    end

    it "sends the storm notification once the transaction has ended (hardening-1-0-rc2/REQ-179)" do
      config.storm_notification = true
      allow(gate.breaker).to receive(:episode_snapshot)
        .and_return(started_at: Time.current, ended_at: nil, peak_rate_per_minute: 600, reached_open: true)
      inside = nil
      ActiveRecord::Base.transaction do
        spec::Row.create!(name: "host")
        inside = statements { 2.times { report } }
        raise ActiveRecord::Rollback
      end

      expect(inside).to eq([])
      expect(spec::QueuedJob.where(name: "RailsErrorDashboard::StormNotificationJob").count).to eq(1)
    end
  end
end
