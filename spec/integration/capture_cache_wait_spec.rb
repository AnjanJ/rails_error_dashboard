# frozen_string_literal: true

require "rails_helper"

# hardening-1-0-rc2/REQ-163. A sync capture runs in the host's request, and
# with live updates on it asked Rails.cache which columns the error list shows:
# four calls to a store that may hang for as long as its own timeouts let it (1 s
# a call in Rails' Redis store). With a store that took 1 s to fail, each capture
# waited 4 s. It asks the store nothing now, so it waits for none of it.
RSpec.describe "A capture while the cache store hangs" do
  let(:broadcaster) { RailsErrorDashboard::Services::ErrorBroadcaster }
  let(:hang) { 2 } # seconds; one such call is more than a whole capture may take
  let(:calls) { [] }
  let(:rows) { [] }
  let(:store) do
    ActiveSupport::Cache::MemoryStore.new.tap do |store|
      %i[read write fetch delete exist? increment read_multi write_multi fetch_multi].each do |operation|
        allow(store).to receive(operation) do |key, *|
          calls << [ operation, key ]
          sleep hang
          raise Errno::ETIMEDOUT, "cache hung"
        end
      end
    end
  end

  before do
    RailsErrorDashboard.configuration.sampling_rate = 1.0
    capture("warm up") # loads what a process loads once, with live updates off
    RailsErrorDashboard.configuration.enable_live_updates = true
    allow(broadcaster).to receive(:available?).and_return(true)
    allow(Turbo::StreamsChannel).to receive(:broadcast_prepend_to) { |_stream, html:, **| rows << html }
    allow(Turbo::StreamsChannel).to receive(:broadcast_replace_to) { |_stream, html:, **| rows << html }
    broadcaster.broadcast_new(RailsErrorDashboard::ErrorLog.last) # and what a first broadcast loads
    rows.clear
    broadcaster.forget_columns
    allow(Rails).to receive(:cache).and_return(store)
  end

  after { RailsErrorDashboard.reset_configuration! }

  def capture(message)
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    RailsErrorDashboard::Commands::LogError.call(StandardError.new(message), {})
    Process.clock_gettime(Process::CLOCK_MONOTONIC) - started
  end

  it "adds no wait to a new error or a recurrence, and both are broadcast (hardening-1-0-rc2/REQ-163)" do
    waits = Array.new(2) { capture("cache hung") }

    expect(calls).to eq([])
    expect(waits).to all(be < hang)
    expect(rows.size).to eq(4) # each on the global stream and its application's
    expect(RailsErrorDashboard::ErrorLog.find_by!(message: "cache hung").occurrence_count).to eq(2)
  end

  describe "what the columns are read from instead (hardening-1-0-rc2/REQ-163)" do
    # On the platform of the captures above. Creating it broadcasts, and so
    # reads the columns: each example starts from none kept.
    let!(:error) { create(:error_log, platform: RailsErrorDashboard::ErrorLog.last.platform) }

    before { broadcaster.forget_columns }

    def distinct_scans
      statements = []
      listen = ->(*, payload) { statements << payload[:sql] }
      ActiveSupport::Notifications.subscribed(listen, "sql.active_record") { yield }
      statements.grep(/SELECT DISTINCT/i).size
    end

    it "is the database, once a minute for each table" do
      expect(distinct_scans { broadcaster.column_visibility(nil) }).to eq(2)
      expect(distinct_scans { 3.times { broadcaster.column_visibility(nil) } }).to eq(0)
      expect(distinct_scans { broadcaster.column_visibility(error.application_id) }).to eq(2)

      now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      allow(Process).to receive(:clock_gettime).and_call_original
      allow(Process).to receive(:clock_gettime).with(Process::CLOCK_MONOTONIC).and_return(now + 61)
      expect(distinct_scans { broadcaster.column_visibility(nil) }).to eq(2)
    end

    it "is read again at once after a user action, whether or not the store takes the clear" do
      expect(broadcaster.column_visibility(nil)).to include(platform: false)
      create(:error_log, platform: "Android", application: error.application)
      expect(broadcaster.column_visibility(nil)).to include(platform: false)

      RailsErrorDashboard::Services::AnalyticsCacheManager.clear

      expect(broadcaster.column_visibility(nil)).to include(platform: true)
    end

    it "is not kept when a user action came while it was being read" do
      allow(RailsErrorDashboard::Application).to receive(:count).and_wrap_original do |original|
        broadcaster.forget_columns
        original.call
      end
      broadcaster.column_visibility(nil)

      expect(distinct_scans { broadcaster.column_visibility(nil) }).to eq(2)
    end
  end
end
