# frozen_string_literal: true

require "rails_helper"

# Capturing an error runs inside the HOST app's request thread (sync mode) or
# its job worker. Whatever the dashboard does as a side effect of a capture --
# cache invalidation, live updates, spike detection -- must therefore cost a
# small, bounded amount of work that does not grow with the number of distinct
# error types already stored. This spec is the guard for that budget.
RSpec.describe "Capture query budget" do
  let!(:application) { create(:application) }
  let(:cache) { ActiveSupport::Cache::MemoryStore.new }
  let(:exception) do
    raise ArgumentError, "budget probe"
  rescue => e
    e
  end

  before do
    RailsErrorDashboard.configure do |config|
      config.async_logging = false
      config.sampling_rate = 1.0
    end

    allow(Rails).to receive(:cache).and_return(cache)

    # 200 distinct error types, a handful of them with baselines: the shape
    # that made the per-(type, platform) baseline loop expensive.
    200.times do |i|
      create(:error_log, application: application, error_type: "BudgetError#{i}", platform: "API",
             occurred_at: 2.hours.ago)
    end
    5.times do |i|
      create(:error_baseline, error_type: "BudgetError#{i}", platform: "API",
             baseline_type: "hourly", period_start: 2.weeks.ago, period_end: 1.hour.ago)
    end

    # Live updates on: the row broadcasts are part of the cost being measured.
    allow(RailsErrorDashboard::Services::ErrorBroadcaster).to receive(:available?).and_return(true)
    stub_const("Turbo::StreamsChannel", Class.new) unless defined?(Turbo::StreamsChannel)
    %i[broadcast_prepend_to broadcast_replace_to].each do |name|
      allow(Turbo::StreamsChannel).to receive(name)
    end
  end

  after { RailsErrorDashboard.reset_configuration! }

  def count_queries
    statements = []
    counter = lambda do |_name, _start, _finish, _id, payload|
      next if %w[SCHEMA TRANSACTION].include?(payload[:name])
      next if payload[:sql].match?(/\A\s*(SAVEPOINT|RELEASE SAVEPOINT|ROLLBACK TO SAVEPOINT|BEGIN|COMMIT)/i)

      statements << payload[:sql]
    end
    ActiveSupport::Notifications.subscribed(counter, "sql.active_record") { yield }
    statements
  end

  it "captures a recurrence of a known error in fewer than 40 queries" do
    # First capture creates the group; the measured one takes the update path.
    RailsErrorDashboard::Commands::LogError.call(exception, {})

    # Worst case: every cache is cold, so this capture pays for spike
    # detection and the broadcast's column-visibility scans.
    cache.clear
    RailsErrorDashboard::Services::ErrorBroadcaster.forget_columns

    statements = count_queries { RailsErrorDashboard::Commands::LogError.call(exception, {}) }

    expect(statements.size).to be < 40,
      "capture issued #{statements.size} queries:\n" + statements.first(60).join("\n")
  end

  # The common case: caches warm. No column-visibility scans.
  it "captures a recurrence in fewer than 12 queries when the caches are warm" do
    2.times { RailsErrorDashboard::Commands::LogError.call(exception, {}) }

    statements = count_queries { RailsErrorDashboard::Commands::LogError.call(exception, {}) }

    expect(statements.size).to be < 12,
      "capture issued #{statements.size} queries:\n" + statements.join("\n")
    expect(statements.grep(/SELECT DISTINCT/i)).to be_empty
  end

  it "never sweeps the host's cache keyspace during a capture" do
    RailsErrorDashboard::Commands::LogError.call(exception, {})
    allow(cache).to receive(:delete_matched).and_call_original

    RailsErrorDashboard::Commands::LogError.call(exception, {})

    expect(cache).not_to have_received(:delete_matched)
  end
end

# hardening-1-0-rc2/REQ-99. A capture reads no row it already holds. What it
# does read is counted exactly here, so a SELECT added to the capture path
# fails an example, whichever way it comes in (a validation that loads a
# parent is the usual one).
#
# The reads that stay, and why:
#   - the application, by its name: an id kept from an earlier capture would be
#     wrong once the row had gone or been renamed (REQ-112);
#   - the group, three times: a wont_fix row, an open one, a resolved one.
#     Three exclusive states, each read under a lock, in priority order
#     (FindOrIncrementError says why beside each);
#   - for a capture with a user id, how many users the error type has reached,
#     which its severity depends on;
#   - with a context feature on, the ids of the stored contexts past the
#     newest few, to trim them.
RSpec.describe "Capture query budget: what one capture reads" do
  let(:config) { RailsErrorDashboard.configuration }
  let(:log_error) { RailsErrorDashboard::Commands::LogError }
  let(:applications) { RailsErrorDashboard::Application.table_name }
  let(:error_logs) { RailsErrorDashboard::ErrorLog.table_name }
  let(:contexts) { RailsErrorDashboard::ErrorOccurrenceContext.table_name }

  before do
    config.async_logging = false
    config.sampling_rate = 1.0
    allow(Rails).to receive(:cache).and_return(ActiveSupport::Cache::MemoryStore.new)
    # The application is stored, as after a host's first capture.
    log_error.call(boom("warm_up"), {})
  end

  after { RailsErrorDashboard.reset_configuration! }

  def boom(name)
    raise ArgumentError, "budget #{name}"
  rescue => e
    e.set_backtrace([ "#{Rails.root}/app/models/#{name}.rb:1:in 'call'" ])
    e
  end

  # { what was read => times } for the SELECTs and catalog queries of a block.
  def reads
    run = QueryGrowth.measure { yield }
    run.lookups.map do |sql|
      case sql
      when /FROM \W?#{applications}\W? WHERE \W?#{applications}\W?\.\W?name\W? = / then :application_by_name
      when /\ASELECT \W?#{error_logs}\W?\.\* FROM \W?#{error_logs}\W? WHERE .*error_hash/m then :group
      when /COUNT\(DISTINCT \W?#{error_logs}\W?\.\W?user_id/ then :users_reached
      when /\ASELECT \W?#{contexts}\W?\.\W?id\W? FROM/ then :contexts_to_trim
      else QueryGrowth.shape(sql)
      end
    end.tally
  end

  it "reads the application once and the group three times for a new error: 4 SELECTs" do
    expect(reads { log_error.call(boom("fresh"), {}) }).to eq(application_by_name: 1, group: 3)
    expect(RailsErrorDashboard::ErrorLog.where(message: "budget fresh").count).to eq(1)
  end

  it "reads one thing more for a new error with a user id: 5 SELECTs" do
    expect(reads { log_error.call(boom("with_user"), { user_id: 42 }) })
      .to eq(application_by_name: 1, group: 3, users_reached: 1)
  end

  it "reads the application once and the group twice for a recurrence: 3 SELECTs" do
    log_error.call(boom("again"), {})

    expect(reads { log_error.call(boom("again"), {}) }).to eq(application_by_name: 1, group: 2)
    expect(RailsErrorDashboard::ErrorLog.find_by!(message: "budget again").occurrence_count).to eq(2)
  end

  describe "with a context feature on" do
    before { config.enable_system_health = true }

    it "stores a new error's context without reading its occurrence or its error again" do
      expect(reads { log_error.call(boom("context"), {}) }).to eq(application_by_name: 1, group: 3, contexts_to_trim: 1)
      expect(RailsErrorDashboard::ErrorOccurrenceContext.count).to eq(1)
    end

    it "stores a recurrence's context without reading its occurrence or its error again" do
      log_error.call(boom("context_again"), {})

      expect(reads { log_error.call(boom("context_again"), {}) }).to eq(application_by_name: 1, group: 2, contexts_to_trim: 1)
      expect(RailsErrorDashboard::ErrorOccurrenceContext.count).to eq(2)
    end

    it "still stores the context of an occurrence that was built from an id" do
      error = create(:error_log)
      occurrence = RailsErrorDashboard::ErrorOccurrence.create!(error_log_id: error.id, occurred_at: Time.current)

      occurrence = RailsErrorDashboard::ErrorOccurrence.find(occurrence.id)

      read = reads { RailsErrorDashboard::Commands::RecordOccurrenceContext.call(occurrence, { system_health: { gc: 1 }.to_json }) }

      expect(RailsErrorDashboard::ErrorOccurrenceContext.sole).to have_attributes(error_occurrence_id: occurrence.id, error_log_id: error.id)
      # Its error, once, and the ids to trim.
      expect(read.values).to eq([ 1, 1 ])
    end
  end

  # The group is still validated: a capture whose application row is gone
  # must not be stored against nothing.
  it "does not store a new group for an application that isn't there" do
    gone = RailsErrorDashboard::Application.maximum(:id) + 1_000

    expect do
      RailsErrorDashboard::Commands::FindOrIncrementError.call("budget-no-application", {
        application_id: gone, error_type: "ArgumentError", message: "budget orphan", occurred_at: Time.current
      })
    end.to raise_error(ActiveRecord::RecordInvalid, /Application/)
    expect(RailsErrorDashboard::ErrorLog.where(message: "budget orphan")).to be_empty
  end

  it "does not take a carried application that is not the row's own" do
    other = create(:application, name: "Another application")
    mine = RailsErrorDashboard::Application.find_or_create_by_name(RailsErrorDashboard.resolved_application_name)

    created = RailsErrorDashboard::Commands::FindOrIncrementError.call("budget-carried", {
      application_id: mine.id, _application: other, error_type: "ArgumentError", message: "budget carried", occurred_at: Time.current
    })

    expect(created.reload.application_id).to eq(mine.id)
  end
end
