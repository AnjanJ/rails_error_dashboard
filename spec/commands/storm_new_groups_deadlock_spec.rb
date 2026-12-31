# frozen_string_literal: true

require "rails_helper"
require "support/lock_race"

# hardening-1-0-rc2/REQ-153. A flush adds its events to a bucket of each group.
# A new group has none, so the UPDATE that came first matched nothing, which on
# MySQL locks the gap the row would go in. Two flushes can hold one gap, and then
# each one's INSERT waits for the other: with 4 connections flushing 10 new groups
# at a time, MySQL refused 133 flushes of 200.
RSpec.describe "Storm flushes that open new groups at the same time" do
  let(:logs) { RailsErrorDashboard::ErrorLog }
  let(:buckets) { RailsErrorDashboard::EventCount }

  before do
    RailsErrorDashboard.reset_configuration!
    allow(RailsErrorDashboard::Services::ErrorBroadcaster).to receive(:available?).and_return(false)
    RailsErrorDashboard::Commands::FindOrCreateApplication.call
  end

  after { RailsErrorDashboard.reset_configuration! }

  def flush(*names)
    now = Time.current.iso8601
    entries = names.map do |name|
      { "error_class" => "#{name}Error", "message" => "m", "first_app_frame" => "app/#{name}.rb:1:in 'x'", "count" => 5,
        "first_seen_at" => now, "last_seen_at" => now }
    end
    RailsErrorDashboard::Commands::FlushStormCounts.call(batch_id: SecureRandom.hex, entries: entries)
  end

  describe "on 4 connections", :non_transactional do
    self.use_transactional_tests = false

    # Half of each flush's groups are its own and new, half are shared and known.
    it "deadlock with none of the others, and lose nothing (hardening-1-0-rc2/REQ-153)" do
      shared = Array.new(20) { |n| "Shared#{n}" }
      flush(*shared)
      deadlocks = Queue.new
      heard = ->(*, payload) { deadlocks << payload[:sql] if payload[:exception_object].is_a?(ActiveRecord::Deadlocked) }

      results = ActiveSupport::Notifications.subscribed(heard, "sql.active_record") do
        threads = 4.times.map do |t|
          LockRace.connected do
            Array.new(25) { |n| flush(*Array.new(5) { |k| "T#{t}n#{n}k#{k}" }, *shared.rotate(t * 5 + n).first(5)) }
          end
        end
        threads.flat_map { |thread| LockRace.finish(thread) }
      end

      expect(results.map { |result| result[:success] }.tally).to eq(true => 100)
      expect(deadlocks.size).to eq(0)
      expect(logs.sum(:occurrence_count)).to eq(5 * (20 + 100 * 10))
      expect(buckets.sum(:count)).to eq(5 * (20 + 100 * 10))
    end
  end

  # One read for the chunk, not one for each bucket (hardening-1-0-rc2/REQ-98),
  # and only where the answer changes what is written.
  it "looks for the buckets once a flush on MySQL, and never elsewhere (hardening-1-0-rc2/REQ-153)" do
    mysql = buckets.connection.adapter_name.match?(/mysql|trilogy/i)
    reads = [ %w[A B], %w[A B C D E F] ].map do |names|
      QueryGrowth.measure { flush(*names) }.lookups.grep(/FROM .#{buckets.table_name}/).size
    end

    expect(reads).to eq(mysql ? [ 1, 1 ] : [ 0, 0 ])
    expect(buckets.order(:id).pluck(:count)).to eq([ 10, 10, 5, 5, 5, 5 ])
  end

  # Whatever it was that deadlocked with it. A drain at exit has no job to try
  # again for it, and StormFlushJob gives up after three.
  describe "when the database still ends one as deadlocked" do
    def refuse_buckets(times)
      tries = 0
      allow(buckets).to receive(:create!).and_wrap_original do |original, **attributes|
        raise ActiveRecord::Deadlocked, "deadlock" if (tries += 1) <= times

        original.call(**attributes)
      end
      allow(RailsErrorDashboard::Services::CaptureFailureLog).to receive(:report)
      -> { tries }
    end

    let(:failure_log) { RailsErrorDashboard::Services::CaptureFailureLog }

    it "applies the chunk again, once, and reports nothing (hardening-1-0-rc2/REQ-153)" do
      tries = refuse_buckets(3)

      expect(flush("New")).to include(success: true, reconciled: 5)
      expect(tries.call).to eq(4)
      expect([ logs.pluck(:occurrence_count), buckets.pluck(:count) ]).to eq([ [ 5 ], [ 5 ] ])
      expect(failure_log).not_to have_received(:report)
    end

    it "gives it back to be retried when that doesn't help, and says so once (hardening-1-0-rc2/REQ-153)" do
      tries = refuse_buckets(Float::INFINITY)

      expect(flush("New")).to include(success: false, retryable: true)
      expect(tries.call).to eq(RailsErrorDashboard::Commands::FlushStormCounts::CHUNK_ATTEMPTS)
      expect(logs.count).to eq(0)
      expect(failure_log).to have_received(:report).with(/transient store failure/, anything).once
    end

    # On MySQL the deadlock ended the caller's transaction with the chunk.
    it "doesn't apply it again inside a caller's transaction (hardening-1-0-rc2/REQ-153)" do
      tries = refuse_buckets(1)

      logs.transaction { expect(flush("New")).to include(success: false, retryable: true) }
      expect(tries.call).to eq(1)
    end
  end
end
