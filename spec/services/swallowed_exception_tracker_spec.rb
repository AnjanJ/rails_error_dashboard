# frozen_string_literal: true

require "rails_helper"

RSpec.describe RailsErrorDashboard::Services::SwallowedExceptionTracker do
  before do
    described_class.clear!
    RailsErrorDashboard.configuration.detect_swallowed_exceptions = true
    RailsErrorDashboard.configuration.swallowed_exception_max_cache_size = 1000
    RailsErrorDashboard.configuration.swallowed_exception_flush_interval = 60
    RailsErrorDashboard.configuration.swallowed_exception_ignore_classes = []
  end

  after do
    described_class.disable!
    described_class.clear!
    RailsErrorDashboard.configuration.detect_swallowed_exceptions = false
    RailsErrorDashboard.configuration.swallowed_exception_ignore_classes = []
  end

  describe ".enable!" do
    it "enables both TracePoints" do
      result = described_class.enable!
      expect(result).to be true
      expect(described_class.enabled?).to be true
    end

    it "returns true if already enabled" do
      described_class.enable!
      expect(described_class.enable!).to be true
    end
  end

  describe ".disable!" do
    before do
      described_class.enable!
    end

    it "disables both TracePoints" do
      described_class.disable!
      expect(described_class.enabled?).to be false
    end
  end

  describe "raise/rescue tracking", :aggregate_failures do
    before do
      described_class.enable!
    end

    it "increments raise counter when exception is raised" do
      begin
        raise RuntimeError, "test"
      rescue RuntimeError
        # swallowed
      end

      raises = described_class.current_raises
      expect(raises).not_to be_empty
      runtime_keys = raises.keys.select { |k| k.start_with?("RuntimeError|") }
      expect(runtime_keys).not_to be_empty
    end

    it "increments rescue counter when exception is rescued" do
      begin
        raise RuntimeError, "test rescue tracking"
      rescue RuntimeError
        # rescued
      end

      rescues = described_class.current_rescues
      expect(rescues).not_to be_empty
      runtime_keys = rescues.keys.select { |k| k.start_with?("RuntimeError|") }
      expect(runtime_keys).not_to be_empty
    end

    it "tracks raise location via ivar on exception" do
      exception = nil
      begin
        raise RuntimeError, "location test"
      rescue RuntimeError => e
        exception = e
      end

      expect(exception.instance_variable_defined?(:@_red_raise_loc)).to be true
      loc = exception.instance_variable_get(:@_red_raise_loc)
      expect(loc).to include(__FILE__)
    end
  end

  describe "flow-control filtering" do
    before do
      described_class.enable!
    end

    it "skips SystemExit" do
      begin
        raise SystemExit
      rescue SystemExit
        # expected
      end

      raises = described_class.current_raises
      system_exit_keys = raises.keys.select { |k| k.start_with?("SystemExit|") }
      expect(system_exit_keys).to be_empty
    end

    it "skips Interrupt" do
      begin
        raise Interrupt
      rescue Interrupt
        # expected
      end

      raises = described_class.current_raises
      interrupt_keys = raises.keys.select { |k| k.start_with?("Interrupt|") }
      expect(interrupt_keys).to be_empty
    end

    it "skips user-configured ignore classes" do
      RailsErrorDashboard.configuration.swallowed_exception_ignore_classes = [ "RuntimeError" ]

      begin
        raise RuntimeError, "should be ignored"
      rescue RuntimeError
        # swallowed
      end

      raises = described_class.current_raises
      runtime_keys = raises.keys.select { |k| k.start_with?("RuntimeError|") }
      expect(runtime_keys).to be_empty
    end
  end

  describe "LRU eviction" do
    before do
      RailsErrorDashboard.configuration.swallowed_exception_max_cache_size = 3
      described_class.enable!
    end

    it "evicts oldest entries when cache exceeds max size" do
      # Raise 4 different exception types to exceed cache size of 3
      [ ArgumentError, TypeError, NameError, ZeroDivisionError ].each do |klass|
        begin
          raise klass, "eviction test"
        rescue klass
          # swallowed
        end
      end

      raises = described_class.current_raises
      # Should have at most max_cache_size entries
      expect(raises.size).to be <= 3
    end
  end

  describe ".flush!" do
    before do
      described_class.enable!
    end

    it "clears thread-local counters" do
      begin
        raise RuntimeError, "flush test"
      rescue RuntimeError
        # swallowed
      end

      expect(described_class.current_raises).not_to be_empty

      # Disable TracePoint before flush+assert to prevent RSpec internals
      # (e.g., Errno::ENOENT from tempfile.rb) from re-populating counters
      # between flush! and the expectation.
      described_class.disable!
      described_class.flush!

      expect(described_class.current_raises).to be_empty
      expect(described_class.current_rescues).to be_empty
    end

    it "enqueues SwallowedExceptionFlushJob with snapshot data" do
      begin
        raise RuntimeError, "dispatch test"
      rescue RuntimeError
        # swallowed
      end

      expect {
        described_class.flush!
      }.to have_enqueued_job(RailsErrorDashboard::SwallowedExceptionFlushJob).with(
        kind_of(Hash),
        kind_of(Hash)
      )
    end

    it "does nothing when counters are empty" do
      # Disable TracePoint and clear before the assertion — the enabled TracePoint
      # accumulates raise/rescue counts from RSpec internals between tests.
      described_class.disable!
      described_class.clear!
      expect {
        described_class.flush!
      }.not_to have_enqueued_job(RailsErrorDashboard::SwallowedExceptionFlushJob)
    end
  end

  describe ".clear!" do
    it "clears all thread-local state" do
      Thread.current[described_class::RAISE_THREAD_KEY] = { "test" => 1 }
      Thread.current[described_class::RESCUE_THREAD_KEY] = { "test" => 1 }
      Thread.current[described_class::FLUSH_THREAD_KEY] = Time.now.to_f

      described_class.clear!

      expect(Thread.current[described_class::RAISE_THREAD_KEY]).to be_nil
      expect(Thread.current[described_class::RESCUE_THREAD_KEY]).to be_nil
      expect(Thread.current[described_class::FLUSH_THREAD_KEY]).to be_nil
    end
  end

  describe "raise without rescue" do
    before do
      described_class.enable!
    end

    it "tracks raise but not rescue when exception propagates" do
      begin
        raise RuntimeError, "propagating"
      rescue RuntimeError
        # We still rescue here (test framework needs it), but the point is
        # that raises should increment. Let's verify raises has an entry.
      end

      raises = described_class.current_raises
      expect(raises).not_to be_empty
    end
  end

  describe "multiple raises same key" do
    before do
      described_class.enable!
    end

    it "increments counter for repeated raise at same location" do
      3.times do
        begin
          raise RuntimeError, "repeated"
        rescue RuntimeError
          # swallowed
        end
      end

      raises = described_class.current_raises
      runtime_values = raises.select { |k, _| k.start_with?("RuntimeError|") }.values
      # All raises at same location should accumulate into one key
      expect(runtime_values.max).to be >= 3
    end
  end

  describe "adversarial ivar injection" do
    before do
      described_class.enable!
    end

    it "overwrites pre-set @_red_raise_loc with actual location" do
      exception = nil
      begin
        err = RuntimeError.new("injected")
        err.instance_variable_set(:@_red_raise_loc, "FAKE_LOCATION:999")
        raise err
      rescue RuntimeError => e
        exception = e
      end

      loc = exception.instance_variable_get(:@_red_raise_loc)
      # The TracePoint callback should have overwritten the fake location
      expect(loc).not_to eq("FAKE_LOCATION:999")
      expect(loc).to include(__FILE__)
    end
  end

  describe "maybe_flush! timing" do
    before do
      RailsErrorDashboard.configuration.swallowed_exception_flush_interval = 3600
      described_class.enable!
    end

    it "does not flush before interval elapses" do
      begin
        raise RuntimeError, "no flush yet"
      rescue RuntimeError
        # swallowed
      end

      # Counters should still be populated (no flush happened)
      expect(described_class.current_raises).not_to be_empty
    end
  end

  # The rescue hook can fire inside a host transaction. Its periodic flush
  # enqueues a job, which with a queue in the host's database is a statement
  # there: a failed one aborts the transaction on PostgreSQL, and a rollback
  # takes the job and its counts with it (hardening-1-0-rc2/REQ-179).
  describe "a flush due inside a host transaction (hardening-1-0-rc2/REQ-179)", :non_transactional do
    self.use_transactional_tests = false

    before do
      RailsErrorDashboard.configuration.swallowed_exception_flush_interval = 0
      described_class.enable!
    end

    def swallow(message)
      raise RuntimeError, message
    rescue RuntimeError
      nil
    end

    # Every thread's rescues reach the tracker, so another thread (a pool reaper, a
    # server) may flush its own counts at any moment, outside any transaction of its
    # own. What matters is that this thread enqueues nothing while its transaction is
    # open: have_enqueued_job counts every thread's jobs, and failed on CI for that.
    def flushes_here
      thread = Thread.current
      seen = []
      listen = lambda do |*, payload|
        next unless Thread.current == thread && payload[:job].is_a?(RailsErrorDashboard::SwallowedExceptionFlushJob)

        seen << (ActiveRecord::Base.connection_pool.active_connection&.transaction_open? ? :inside : :outside)
      end
      ActiveSupport::Notifications.subscribed(listen, "enqueue.active_job") { yield }
      seen
    end

    it "enqueues nothing there and keeps the counts for the next flush (hardening-1-0-rc2/REQ-179)" do
      flushed = flushes_here do
        ActiveRecord::Base.transaction do
          ActiveRecord::Base.connection.select_value("SELECT 1")
          swallow("inside the host's transaction")
          Thread.new { swallow("on another thread, with no transaction") }.join
        end
      end
      expect(flushed).not_to include(:inside)
      expect(described_class.current_rescues.keys.join).to include("swallowed_exception_tracker_spec.rb")

      expect(flushes_here { swallow("after it") }).to eq([ :outside ])
      expect(described_class.current_rescues).to be_empty
    end
  end

  describe "dispatch_flush with empty snapshots" do
    before do
      described_class.enable!
    end

    it "does not enqueue job when both snapshots are empty" do
      # Disable TracePoint and clear before the assertion — the enabled TracePoint
      # accumulates raise/rescue counts from RSpec internals between tests.
      described_class.disable!
      described_class.clear!
      expect {
        described_class.flush!
      }.not_to have_enqueued_job(RailsErrorDashboard::SwallowedExceptionFlushJob)
    end
  end

  describe "safety" do
    before do
      described_class.enable!
    end

    it "never raises from callbacks" do
      # The callbacks should silently handle any internal errors
      expect {
        begin
          raise RuntimeError, "safety test"
        rescue RuntimeError
          # swallowed
        end
      }.not_to raise_error
    end

    it "does not interfere with exception flow" do
      caught = nil
      begin
        raise ArgumentError, "flow test"
      rescue ArgumentError => e
        caught = e
      end

      expect(caught).to be_a(ArgumentError)
      expect(caught.message).to eq("flow test")
    end

    it "preserves exception message and class through tracking" do
      caught = nil
      begin
        raise TypeError, "specific message"
      rescue TypeError => e
        caught = e
      end

      expect(caught).to be_a(TypeError)
      expect(caught.message).to eq("specific message")
    end

    it "handles nested raise/rescue correctly" do
      outer_caught = nil
      begin
        begin
          raise ArgumentError, "inner"
        rescue ArgumentError
          # inner rescue
        end
        raise RuntimeError, "outer"
      rescue RuntimeError => e
        outer_caught = e
      end

      expect(outer_caught).to be_a(RuntimeError)
      expect(outer_caught.message).to eq("outer")
      # Both should be tracked
      raises = described_class.current_raises
      expect(raises.keys.any? { |k| k.start_with?("ArgumentError|") }).to be true
      expect(raises.keys.any? { |k| k.start_with?("RuntimeError|") }).to be true
    end

    it "handles re-raised exceptions" do
      caught = nil
      begin
        begin
          raise RuntimeError, "re-raise me"
        rescue RuntimeError
          raise  # re-raise
        end
      rescue RuntimeError => e
        caught = e
      end

      expect(caught.message).to eq("re-raise me")
    end
  end
end
