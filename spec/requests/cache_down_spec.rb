# frozen_string_literal: true

require "rails_helper"

# hardening-1-0-rc2/REQ-138. A dashboard page doesn't fail because Rails.cache
# raises: a cache error is a miss there. GET errors/analytics answered 500, and
# with rate limiting on every page did.
RSpec.describe "The dashboard with a cache store that raises", type: :request do
  let(:store) do
    ActiveSupport::Cache::MemoryStore.new.tap do |store|
      %i[read write fetch delete exist? increment read_multi].each do |operation|
        allow(store).to receive(operation).and_raise(Errno::ECONNREFUSED, "cache down")
      end
    end
  end
  let!(:error) { create(:error_log, error_type: "CacheDownError", platform: "iOS", occurred_at: 1.hour.ago) }

  before do
    RailsErrorDashboard.configuration.authenticate_with = -> { true }
    allow(Rails).to receive(:cache).and_return(store)
  end

  after { RailsErrorDashboard.reset_configuration! }

  it "answers the analytics page, with its figures" do
    get "/error_dashboard/errors/analytics"

    expect(response).to have_http_status(:ok)
    expect(response.body).to include("CacheDownError")
  end

  it "shows the overview's figures, not that they are unavailable" do
    stats = RailsErrorDashboard::Queries::DashboardStats.call

    expect(stats).to include(data_unavailable: false, unresolved: 1, top_errors: { "CacheDownError" => 1 })
  end

  it "still says the figures are unavailable when the database fails" do
    allow(RailsErrorDashboard::ErrorLog).to receive(:unresolved).and_raise(ActiveRecord::StatementInvalid, "gone")

    expect(RailsErrorDashboard::Queries::DashboardStats.call).to include(data_unavailable: true)
  end

  it "answers every page through the rate limiter" do
    RailsErrorDashboard.configuration.enable_rate_limiting = true
    limiter = RailsErrorDashboard::Middleware::RateLimiter.new(Rails.application)

    statuses = [ "", "/errors", "/errors/#{error.id}", "/errors/analytics", "/settings" ].to_h do |path|
      [ path, limiter.call(Rack::MockRequest.env_for("http://www.example.com/error_dashboard#{path}")).first ]
    end

    expect(statuses.values.uniq).to eq([ 200 ]), statuses.inspect
  end

  it "still knows which columns a live update's row has" do
    create(:error_log, platform: "Android", application: error.application)

    expect(RailsErrorDashboard::Services::ErrorBroadcaster.column_visibility(nil)).to include(platform: true)
  end
end
