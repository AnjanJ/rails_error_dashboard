# frozen_string_literal: true

require "rails_helper"
require "support/lock_race"

# hardening-1-0-rc2/REQ-152 (and REQ-110: the episode's row is locked by id, in a
# transaction of its own). Every process flushes its own storm counts into the
# episode's one row. A flush reads that row, adds to it in Ruby and saves it, so
# two at once both read N, and the later save took the other's events, overflow
# and top fingerprints out again: 40 flushes of 5 events on 4 connections left 105
# to 150 of the 200 on PostgreSQL and MySQL.
RSpec.describe "Storm flushes of one episode, at once", :non_transactional do
  self.use_transactional_tests = false

  let(:events) { RailsErrorDashboard::StormEvent }
  let(:started_at) { 5.minutes.ago.change(usec: 0) }

  before do
    RailsErrorDashboard.reset_configuration!
    allow(RailsErrorDashboard::Services::ErrorBroadcaster).to receive(:available?).and_return(false)
    RailsErrorDashboard::Commands::FindOrCreateApplication.call
  end

  after { RailsErrorDashboard.reset_configuration! }

  # One flush of 5 events of `name`'s group, at the same moment each time.
  def flush(name, count: 5, overflow: 1, episode: true, **changes)
    given = { "started_at" => started_at.iso8601, "peak_rate_per_minute" => 100 }.merge(changes.stringify_keys) if episode
    result = RailsErrorDashboard::Commands::FlushStormCounts.call(
      batch_id: SecureRandom.hex, overflow: overflow, episode: given,
      entries: [ { "error_class" => "#{name}Error", "message" => name, "first_app_frame" => "app/#{name}.rb:1:in 'x'",
                   "count" => count, "first_seen_at" => started_at.iso8601, "last_seen_at" => started_at.iso8601 } ]
    )
    raise result.inspect unless result[:success]
  end

  # Runs `first` until it has read the episode and is about to save it, starts
  # `second` there, and lets `first` go on once `second` waits or has finished.
  # Returns whether it had finished. Before Rails 8, SQLite has no lock to wait for
  # there: `second` finishes, and `first` is refused and reads the episode again.
  def with_a_flush_between_read_and_save(first, second)
    read = Queue.new
    go = Queue.new
    leader = nil
    allow_any_instance_of(RailsErrorDashboard::Commands::FlushStormCounts)
      .to receive(:top_fingerprints_json).and_wrap_original do |original, event|
        if Thread.current == leader && !leader[:paused]
          leader[:paused] = true
          read << true
          go.pop(timeout: LockRace::WAIT)
        end
        original.call(event)
      end
    leader = LockRace.connected { Thread.pass until leader; first.call }
    read.pop(timeout: LockRace::WAIT) || raise("the first flush never read the episode")
    follower = LockRace.connected(&second)
    finished = !follower.join(0.5).nil?
    go << true
    [ leader, follower ].each { |thread| LockRace.finish(thread) }
    finished
  ensure
    [ leader, follower ].compact.each(&:kill).each(&:join)
  end

  it "keeps what both counted (hardening-1-0-rc2/REQ-152)" do
    events.create!(started_at: started_at)

    with_a_flush_between_read_and_save(
      -> { flush("First", peak_rate_per_minute: 300) }, -> { flush("Second", count: 7, overflow: 2, reached_open: true) }
    )

    expect(events.count).to eq(1)
    expect(events.first).to have_attributes(
      events_counted_only: 12, events_overflow: 3, events_total: 15, peak_rate_per_minute: 300, reached_open: true
    )
    expect(events.first.top_fingerprints_list.to_h { |top| top.values_at("class", "count") })
      .to eq("FirstError" => 5, "SecondError" => 7)
  end

  # The one after an ended episode starts another, as it does when they follow
  # each other.
  it "doesn't add to an episode that ended while it waited (hardening-1-0-rc2/REQ-152)" do
    events.create!(started_at: started_at)

    second_was_first = with_a_flush_between_read_and_save(
      -> { flush("First", ended_at: Time.current.iso8601) }, -> { flush("Second", count: 7) }
    )

    expect(events.order(:id).map { |event| [ event.active?, event.events_counted_only ] })
      .to eq(second_was_first ? [ [ false, 12 ] ] : [ [ false, 5 ], [ true, 7 ] ])
  end

  it "adds to the other active episode when the one it waited for ended (hardening-1-0-rc2/REQ-152)" do
    other = events.create!(started_at: started_at - 60)
    ending = events.create!(started_at: started_at)

    second_was_first = with_a_flush_between_read_and_save(
      -> { flush("First", ended_at: Time.current.iso8601) }, -> { flush("Second", count: 7) }
    )

    expect([ ending, other ].map { |event| event.reload.events_counted_only }).to eq(second_was_first ? [ 12, 0 ] : [ 5, 7 ])
    expect(events.count).to eq(2)
  end

  # A new episode's row goes where both looked and found nothing.
  it "stores what two flushes counted that both found no episode (hardening-1-0-rc2/REQ-152)" do
    arrived = Queue.new
    allow(events).to receive(:create!).and_wrap_original do |original, **attributes|
      arrived << true
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 0.5
      sleep 0.01 until arrived.size == 2 || Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
      original.call(**attributes)
    end
    %w[First Second].each { |name| flush(name, episode: false) } # their groups

    %w[First Second].map { |name| LockRace.connected { flush(name) } }.each { |thread| LockRace.finish(thread) }

    expect(events.sum(:events_counted_only)).to eq(10)
  end

  { "an episode that is stored" => true, "one that no flush has stored yet" => false }.each do |name, stored|
    it "loses nothing of 40 flushes on 4 connections, of #{name} (hardening-1-0-rc2/REQ-152)" do
      events.create!(started_at: started_at) if stored

      names = %w[A B C D]
      names.each { |name| flush(name, episode: false) } # their groups, so only the episode is contended

      threads = names.map { |name| LockRace.connected { 10.times { flush(name) } } }
      threads.each { |thread| LockRace.finish(thread) }

      expect([ events.sum(:events_counted_only), events.sum(:events_overflow), events.sum(:events_total) ]).to eq([ 200, 40, 240 ])
      expect(events.count).to eq(1) if stored
    end
  end
end
