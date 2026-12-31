# frozen_string_literal: true

require "rails_helper"

# hardening-1-0-rc2/REQ-170. Solid Cable 4.1 writes on a thread of its own, in
# the Rails executor, which reports a failed write as unhandled. RED stored
# that error and published its row, that write failed too, and so on: one host
# error became 601 stored occurrences in 5 s.
RSpec.describe "A failure inside the cable adapter", non_transactional: true do
  self.use_transactional_tests = false

  # Solid Cable is not in this bundle. This is the shape of its writer, under
  # its writer's path, which is what a backtrace shows.
  let(:adapter) do
    Class.new.tap do |writer|
      writer.class_eval(<<~RUBY, "/bundle/gems/solid_cable-4.1.0/lib/solid_cable/batched_broadcaster.rb", 1)
        attr_reader :tried

        def initialize
          @tried = Queue.new
          @queue = Queue.new
          @thread = Thread.new { while (message = @queue.pop) do flush(message) end }
        end

        def broadcast(channel, _payload) = @queue << channel

        def flush(channel)
          Rails.application.executor.wrap do
            @tried << channel
            raise ActiveRecord::ConnectionNotEstablished, "cable database down"
          end
        rescue StandardError => error
          Rails.error.report(error)
        end

        def shutdown
          @queue.close
          @thread.join(10)
        end
      RUBY
    end.new
  end
  let(:logs) { RailsErrorDashboard::ErrorLog }
  let(:cable_errors) { logs.where(error_type: "ActiveRecord::ConnectionNotEstablished") }

  before do
    RailsErrorDashboard.configuration.sampling_rate = 1.0
    RailsErrorDashboard.configuration.enable_storm_protection = false
    ActionCable.server.instance_variable_set(:@pubsub, adapter)
    RailsErrorDashboard.configuration.enable_live_updates = true
  end

  after do
    adapter.shutdown
    ActionCable.server.instance_variable_set(:@pubsub, nil)
    RailsErrorDashboard.reset_configuration!
  end

  def capture(message)
    RailsErrorDashboard::Commands::LogError.call(StandardError.new(message), {})
  end

  # Long enough for a loop to show: it made about 100 rounds a second.
  def settle
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 10
    sleep 0.05 until cable_errors.exists? || Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
    sleep 1
  end

  it "is stored, and not published in a loop (hardening-1-0-rc2/REQ-170)" do
    capture("the host's error")
    settle

    expect(cable_errors.sum(:occurrence_count)).to be_between(1, 2) # one for each stream
    expect(adapter.tried.size).to be_between(1, 2)
  end

  it "is not published in a loop by the job of an async capture (hardening-1-0-rc2/REQ-170)" do
    RailsErrorDashboard.configuration.async_logging = true
    queue_adapter = ActiveJob::Base.queue_adapter
    ActiveJob::Base.queue_adapter = :inline
    capture("the host's error")
    settle

    expect(cable_errors.sum(:occurrence_count)).to be_between(1, 2)
    expect(adapter.tried.size).to be_between(1, 2)
  ensure
    ActiveJob::Base.queue_adapter = queue_adapter
  end

  it "pauses live updates, as a failed publish does (hardening-1-0-rc2/REQ-169, REQ-170)" do
    capture("the host's error")
    settle
    tried = adapter.tried.size
    3.times { capture("another") }
    sleep 0.3

    expect(adapter.tried.size).to eq(tried)
    expect(cable_errors.sum(:occurrence_count)).to be_between(1, 2)
  end

  it "does not pause them when it is an old one that somebody resolves (hardening-1-0-rc2/REQ-170)" do
    error = create(:error_log, error_type: "ActiveRecord::ConnectionNotEstablished",
      backtrace: "gems/solid_cable-4.1.0/lib/solid_cable/batched_broadcaster.rb:65:in 'flush'")
    RailsErrorDashboard::Services::ErrorBroadcaster.resume_publishing
    error.reload.update!(status: "resolved", resolved: true, resolved_at: Time.current)
    expect(adapter.tried.size).to eq(0)

    capture("the host's error")
    settle
    expect(adapter.tried.size).to be_between(1, 2)
  end
end
