# frozen_string_literal: true

require "rails_helper"

# A live update is published on the thread that commits the row: in the host's
# request, for a sync capture. With a Redis that hung, every capture waited 2 s
# (Rails' defaults), and five at once waited 2, 4, 6, 8 and 10 s, because a
# Redis client sends one command at a time.
RSpec.describe "Live updates when a publish fails or is slow", non_transactional: true do
  self.use_transactional_tests = false

  let(:broadcaster) { RailsErrorDashboard::Services::ErrorBroadcaster }
  let(:logs) { RailsErrorDashboard::ErrorLog }
  let(:published) { Queue.new }
  let(:pubsub) { ActionCable.server.pubsub }

  before do
    RailsErrorDashboard.configuration.sampling_rate = 1.0
    @original_cable = ActionCable.server.config.cable
    ActionCable.server.config.cable = { "adapter" => "async" }
    ActionCable.server.instance_variable_set(:@pubsub, nil)
    RailsErrorDashboard.configuration.enable_live_updates = true
    capture("warm up")
  end

  after do
    ActionCable.server.config.cable = @original_cable
    ActionCable.server.instance_variable_set(:@pubsub, nil)
    RailsErrorDashboard.reset_configuration!
  end

  def capture(message)
    RailsErrorDashboard::Commands::LogError.call(StandardError.new(message), {})
  end

  def elapsed
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    yield
    Process.clock_gettime(Process::CLOCK_MONOTONIC) - started
  end

  # Each publish is noted, then does what the block does.
  def publishing
    allow(pubsub).to receive(:broadcast) do |stream, _payload|
      published << stream
      yield if block_given?
    end
  end

  def seconds_later(seconds)
    now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    allow(Process).to receive(:clock_gettime).and_call_original
    allow(Process).to receive(:clock_gettime).with(Process::CLOCK_MONOTONIC).and_return(now + seconds)
  end

  it "pause for 60 s after a refused publish, and the captures are stored (hardening-1-0-rc2/REQ-169)" do
    publishing { raise Errno::ECONNREFUSED }
    3.times { capture("refused") }

    expect(published.size).to eq(1)
    expect(logs.find_by!(message: "refused").occurrence_count).to eq(3)

    publishing
    seconds_later(59)
    capture("refused")
    expect(published.size).to eq(1)

    seconds_later(2)
    capture("refused")
    expect(published.size).to eq(3) # the global stream and the application's
  end

  it "pause after a slow publish that succeeded (hardening-1-0-rc2/REQ-169)" do
    stub_const("#{broadcaster}::SLOW_PUBLISH", 0.05)
    publishing { sleep 0.1 }
    3.times { capture("slow") }

    expect(published.size).to eq(1)
  end

  it "do not pause while publishes are quick (hardening-1-0-rc2/REQ-169)" do
    publishing
    3.times { capture("quick") }

    expect(published.size).to eq(6)
  end

  it "pause with one publish tried when five threads meet a cable that hangs (hardening-1-0-rc2/REQ-169)" do
    row = logs.last
    client = Mutex.new # a Redis client's
    publishing { client.synchronize { sleep 1.5 } && raise(Errno::ETIMEDOUT) }

    waits = Array.new(5) do
      Thread.new do
        ActiveRecord::Base.connection_pool.with_connection { elapsed { broadcaster.broadcast_update(logs.find(row.id)) } }
      end
    end.map(&:value).sort

    expect(published.size).to eq(1)
    expect(waits.first(4)).to all(be < 1.5) # SLOW_PUBLISH, not a turn each
    expect(waits.last).to be < 3
  end

  # A fork copies who is publishing, and not the thread.
  it "do not pause for a publisher that a fork left behind (hardening-1-0-rc2/REQ-169)" do
    broadcaster.instance_variable_set(:@publisher, [ Thread.new { }.tap(&:join), nil ])
    publishing
    capture("after a fork")

    expect(published.size).to eq(2)
  end

  it "do not wait for themselves when a capture comes from inside a publish (hardening-1-0-rc2/REQ-169)" do
    publishing { capture("inside") if published.size == 1 }

    expect(elapsed { capture("outside") }).to be < 0.5
    expect(published.size).to eq(2) # the outer row's
    expect(logs.where(message: "inside").count).to eq(1)
  end

  it "keep the page's subscriptions while they pause (hardening-1-0-rc2/REQ-169)" do
    publishing { raise Errno::ECONNREFUSED }
    capture("refused")

    expect(broadcaster.available?).to be(true)
  end

  it "do not pause for a row that failed to render (hardening-1-0-rc2/REQ-169)" do
    publishing
    allow(broadcaster).to receive(:render_partial).and_raise(ActionView::MissingTemplate.new([], "row", [], false, ""))
    capture("unrendered")
    allow(broadcaster).to receive(:render_partial).and_call_original
    capture("rendered")

    expect(published.size).to eq(2)
  end

  # PostgreSQL takes at most 8,000 bytes in a NOTIFY: that row is too long, and
  # nothing is wrong with the cable.
  it "do not pause for a row too long for the PostgreSQL adapter (hardening-1-0-rc2/REQ-169)" do
    stub_const("PG::InvalidParameterValue", Class.new(StandardError))
    publishing { raise PG::InvalidParameterValue, "payload string too long" if published.size == 1 }
    capture("too long")
    capture("short")

    expect(published.size).to eq(3)
  end

  if ActiveRecord::Base.connection_db_config.adapter == "postgresql"
    it "do not pause for a row the real PostgreSQL adapter finds too long (hardening-1-0-rc2/REQ-169)" do
      ActionCable.server.config.cable = { "adapter" => "postgresql" }
      ActionCable.server.instance_variable_set(:@pubsub, nil)
      sent = []
      allow(pubsub).to receive(:broadcast).and_wrap_original do |original, *args|
        original.call(*args)
        sent << args.first
      end
      capture("long " * 2_000)
      expect(sent).to eq([])
      capture("short")

      expect(sent.size).to eq(2)
    end
  end
end
