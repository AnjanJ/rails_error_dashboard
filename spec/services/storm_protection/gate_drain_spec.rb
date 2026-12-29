# frozen_string_literal: true

require "rails_helper"

# Counted-only storm events live in THIS process's memory until something
# writes them out. That something used to be a later admit! reaching the flush
# interval -- which makes the drain conditional on the flood continuing. When
# the errors stop (exactly when an operator starts looking), the tail of the
# burst stayed buffered indefinitely, and a deploy dropped it.
#
# The engine now wires two drains, mirroring the Rack::Attack precedent:
#
#   Rails.application.executor.to_complete { Gate.flush_if_due! }
#   at_exit                                { Gate.drain! }
#
# The wiring itself is guarded on enable_storm_protection at boot, and the
# dummy app disables storm protection, so these examples exercise the two
# entry points the engine calls rather than the registration.
RSpec.describe "storm count drain" do
  let(:gate) { RailsErrorDashboard::Services::StormProtection::Gate }
  let(:logs) { RailsErrorDashboard::ErrorLog }

  # StormFlushJob's OWN queue, which is what the gate enqueues onto. Reading
  # ActiveJob::Base's queue instead makes these assertions depend on whether
  # another spec has detached this job class from it.
  def storm_flush_jobs
    RailsErrorDashboard::StormFlushJob.queue_adapter.enqueued_jobs
      .select { |job| job[:job] == RailsErrorDashboard::StormFlushJob }
  rescue StandardError
    []
  end

  def boom(message = "drain boom")
    StandardError.new(message).tap do |error|
      error.set_backtrace([ "#{Rails.root}/app/models/audit.rb:12:in 'run'" ])
    end
  end

  before do
    RailsErrorDashboard.reset_configuration!
    config = RailsErrorDashboard.configuration
    config.enable_storm_protection = true
    config.storm_notification = false
    config.async_logging = false
    gate.reset!
    allow(gate.breaker).to receive(:record!).and_return(:open)
    allow(gate.breaker).to receive(:episode_snapshot).and_return(nil)
    allow(RailsErrorDashboard::Services::ErrorBroadcaster).to receive(:available?).and_return(false)
  end

  after do
    gate.reset!
    RailsErrorDashboard.reset_configuration!
  end

  describe ".flush_if_due! (end of every request and job)" do
    it "drains the buffer once the interval has elapsed" do
      # Pin the interval: another spec leaves it at 3600 and only restores it
      # in its own after-hook, so this example was order-dependent.
      RailsErrorDashboard.configuration.storm_flush_interval_seconds = 30
      allow(gate).to receive(:monotonic_now).and_return(100.0)
      3.times { gate.admit!(boom) }
      expect(gate.count_buffer.any?).to be true

      allow(gate).to receive(:monotonic_now).and_return(131.0)

      # Assert on the JOB CLASS's own adapter, not the global matcher.
      #
      # have_enqueued_job reads ActiveJob::Base.queue_adapter, but gate_spec
      # calls disable_test_adapter on StormFlushJob to install a fake, which
      # detaches that class from the queue the matcher watches. The job really
      # is enqueued (verified directly); the matcher simply looks elsewhere.
      expect { gate.flush_if_due! }
        .to change { storm_flush_jobs.size }.by(1)
      expect(gate.count_buffer.any?).to be false
    end

    # The whole point of the interval gate: a flood must not become one
    # enqueue per request.
    it "does nothing before the interval has elapsed" do
      RailsErrorDashboard.configuration.storm_flush_interval_seconds = 3600
      3.times { gate.admit!(boom) }

      expect { gate.flush_if_due! }
        .not_to change { storm_flush_jobs.size }
      expect(gate.count_buffer.any?).to be true
    end

    it "is a no-op when storm protection is disabled" do
      RailsErrorDashboard.configuration.enable_storm_protection = false

      expect { gate.flush_if_due! }.not_to raise_error
    end
  end

  describe ".drain! (process exit)" do
    # A shutdown drain that respected the interval would drop the very tail it
    # exists to save.
    it "writes everything buffered even though the interval has not elapsed" do
      RailsErrorDashboard.configuration.storm_flush_interval_seconds = 3600
      4.times { gate.admit!(boom) }

      expect { gate.drain! }.to change(logs, :count).by(1)

      expect(logs.sole.occurrence_count).to eq(4)
      expect(gate.count_buffer.any?).to be false
    end

    # At process exit a job handed to the queue may never be picked up, so the
    # drain writes through the command rather than enqueueing.
    it "writes synchronously rather than enqueueing a job" do
      4.times { gate.admit!(boom) }

      expect { gate.drain! }
        .not_to change { storm_flush_jobs.size }
      expect(logs.sum(:occurrence_count)).to eq(4)
    end

    it "does nothing when there is nothing buffered" do
      expect { gate.drain! }.not_to change(logs, :count)
    end

    # at_exit runs while the process is tearing down; a raise there would
    # surface as a confusing crash in whatever is exiting.
    it "never raises, even when the write fails" do
      3.times { gate.admit!(boom) }
      allow(RailsErrorDashboard::Commands::FlushStormCounts)
        .to receive(:call).and_raise(ActiveRecord::ConnectionNotEstablished, "gone")

      expect { gate.drain! }.not_to raise_error
    end

    # hardening-1-0-rc2/REQ-110. The command reports a failure in its result
    # and raises nothing, and the buffer is empty by then: without this line
    # the counts are gone and nothing says so.
    describe "a flush that stores less than it was given" do
      let(:errors) { [] }

      before { allow(RailsErrorDashboard::Logger).to receive(:error) { |line| errors << line } }

      def drain_lines = errors.grep(/Gate\.drain!/)

      it "logs how many counts it lost when nothing was stored, without the store's message" do
        3.times { gate.admit!(boom) }
        2.times { gate.admit!(TypeError.new("another")) }
        allow(RailsErrorDashboard::ErrorLog).to receive(:transaction)
          .and_raise(ActiveRecord::Deadlocked, "Failing row contains (secret)")

        expect { gate.drain! }.not_to change(logs, :count)

        expect(drain_lines).to contain_exactly(a_string_including("5 of 5 counted events", "2 groups"))
        expect(drain_lines.join).not_to include("secret")
      end

      it "counts the events that overflowed the buffer as lost too" do
        3.times { gate.admit!(boom) }
        snapshot = gate.count_buffer.snapshot!.merge(overflow: 4)
        allow(gate.count_buffer).to receive_messages(any?: true, snapshot!: snapshot)
        allow(RailsErrorDashboard::ErrorLog).to receive(:transaction).and_raise(ActiveRecord::Deadlocked)

        gate.drain!

        expect(drain_lines).to contain_exactly(a_string_including("7 of 7 counted events"))
      end

      it "logs the counts of the entries that failed when the others were stored" do
        3.times { gate.admit!(boom) }
        2.times { gate.admit!(TypeError.new("another")) }
        allow(RailsErrorDashboard::ErrorLog).to receive(:create!).and_wrap_original do |original, **attributes, &block|
          raise ArgumentError, "bad entry" if attributes[:error_type] == "TypeError"

          original.call(**attributes, &block)
        end

        gate.drain!

        expect(logs.sole.occurrence_count).to eq(3)
        expect(drain_lines).to contain_exactly(a_string_including("2 of 5 counted events"))
      end

      it "logs nothing when every count was stored" do
        3.times { gate.admit!(boom) }

        gate.drain!

        expect(logs.sole.occurrence_count).to eq(3)
        expect(errors).to eq([])
      end
    end

    it "is a no-op when storm protection is disabled" do
      RailsErrorDashboard.configuration.enable_storm_protection = false

      expect { gate.drain! }.not_to raise_error
    end
  end
end
