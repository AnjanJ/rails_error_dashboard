# frozen_string_literal: true

require "rails_helper"

# hardening-1-0-rc2/REQ-108. Since rspec-rails 8.1.1 (rspec/rspec-rails#2935)
# an app that sets config.active_support.executor_around_test_case, as
# load_defaults does, has every example wrapped in Rails.application.executor.
# The query cache then lasts the whole example, and a request's own executor
# does nothing: two requests in one example share a query cache, which no two
# requests in a host ever do. On #372 that hid the statements of six
# query-count examples on every row, and on PostgreSQL two lock-wait examples
# stopped seeing their capture wait. The dummy app turns the wrap off.
RSpec.describe "An example and the Rails executor", type: :request do
  before { RailsErrorDashboard.configuration.authenticate_with = -> { true } }
  after { RailsErrorDashboard.reset_configuration! }

  it "runs with no executor running and the query cache off, as a host's code between requests does" do
    expect(Rails.application.executor.active?).to be(false)
    expect(ActiveRecord::Base.connection.query_cache_enabled).to be(false)
  end

  # The first time a request runs a statement, the answer comes from the
  # database; only a repeat within the same request may come from the cache.
  it "gives each request a query cache of its own" do
    create(:error_log)
    get "/error_dashboard/errors"
    expect(response).to have_http_status(:ok)

    first_runs = {}
    recorder = lambda do |*, payload|
      next if payload[:name] == "SCHEMA" || payload[:name] == "TRANSACTION"

      first_runs[payload[:sql]] = payload[:cached] unless first_runs.key?(payload[:sql])
    end
    ActiveSupport::Notifications.subscribed(recorder, "sql.active_record") { get "/error_dashboard/errors" }

    expect(response).to have_http_status(:ok)
    expect(first_runs).not_to be_empty
    expect(first_runs.select { |_sql, cached| cached }.keys).to eq([])
  end
end
