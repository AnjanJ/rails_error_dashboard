# frozen_string_literal: true

require "rails_helper"

# hardening-1-0-rc2/REQ-45: the error list ran five DISTINCT queries for its
# filters on every load. They are cached per application for 5 minutes and
# cleared by the dashboard's own write actions; a capture leaves them.
RSpec.describe RailsErrorDashboard::Queries::FilterOptions, "cache" do
  let(:app) { create(:application) }
  let(:other_app) { create(:application) }
  let(:store) { ActiveSupport::Cache::MemoryStore.new }

  before { allow(Rails).to receive(:cache).and_return(store) }

  # SQL statements that read the error log table while the block runs.
  def error_log_queries
    statements = []
    collect = lambda do |*, payload|
      statements << payload[:sql] if payload[:name] != "SCHEMA" && payload[:sql].include?(RailsErrorDashboard::ErrorLog.table_name)
    end
    ActiveSupport::Notifications.subscribed(collect, "sql.active_record") { yield }
    statements
  end

  it "answers a second call inside 5 minutes without a query, per application" do
    create(:error_log, application: app, error_type: "FirstError")
    described_class.call(application_id: app.id)

    expect(error_log_queries { described_class.call(application_id: app.id) }).to be_empty
    expect(error_log_queries { described_class.call(application_id: other_app.id) }).not_to be_empty
  end

  it "queries again once 5 minutes have passed" do
    described_class.call(application_id: app.id)
    create(:error_log, application: app, error_type: "LaterError")

    travel 5.minutes + 1.second

    expect(described_class.call(application_id: app.id)[:error_types]).to include("LaterError")
  end

  it "queries again after AnalyticsCacheManager.clear" do
    described_class.call(application_id: app.id)
    create(:error_log, application: app, error_type: "LaterError")

    RailsErrorDashboard::Services::AnalyticsCacheManager.clear

    expect(described_class.call(application_id: app.id)[:error_types]).to include("LaterError")
  end

  it "queries again after an error is unassigned, so the name leaves the assignee filter" do
    error = create(:error_log, application: app, assigned_to: "dana")
    expect(described_class.call(application_id: app.id)[:assignees]).to eq([ "dana" ])

    RailsErrorDashboard::Commands::UnassignError.call(error.id)

    expect(described_class.call(application_id: app.id)[:assignees]).to eq([])
  end

  it "keeps its answer through a capture, which does no cache work" do
    described_class.call
    begin
      raise ArgumentError, "captured after the filter was cached"
    rescue ArgumentError => e
      RailsErrorDashboard::Commands::LogError.call(e, {})
    end
    expect(RailsErrorDashboard::ErrorLog.where(error_type: "ArgumentError")).to exist

    expect(error_log_queries { expect(described_class.call[:error_types]).not_to include("ArgumentError") }).to be_empty
  end

  it "falls back to the queries when the cache store raises" do
    down = Class.new do
      def method_missing(*) = raise(IOError, "cache store down")
      def respond_to_missing?(*) = true
    end
    allow(Rails).to receive(:cache).and_return(down.new)
    create(:error_log, application: app, error_type: "SeenError")

    expect(described_class.call(application_id: app.id)[:error_types]).to eq([ "SeenError" ])
  end
end
