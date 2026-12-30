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

  # <% cache %> goes to the store through Rails. Production caches fragments,
  # this suite's environment doesn't.
  describe "with fragment caching on" do
    around do |example|
      base = ActionController::Base
      caching, configured = base.perform_caching, base.cache_store
      base.perform_caching = true
      example.run
    ensure
      base.perform_caching = caching
      base.cache_store = configured
    end

    def error_page
      get "/error_dashboard/errors/#{error.id}"
      expect(response).to have_http_status(:ok)
      Nokogiri::HTML(response.body)
    end

    it "answers the error page, with its cached parts" do
      ActionController::Base.cache_store = store

      page = error_page
      expect(page.at_css("#section-error-info").text).to include("CacheDownError")
      expect(page.at_css("#section-request-context")).to be_present
    end

    it "answers the error page when only the writes fail" do
      full = ActiveSupport::Cache::MemoryStore.new
      allow(full).to receive(:write).and_raise(Errno::EPIPE)
      ActionController::Base.cache_store = full

      expect(error_page.at_css("#section-error-info").text).to include("CacheDownError")
      expect(full).to have_received(:write).at_least(:once)
    end

    it "still reads a fragment from a store that works" do
      ActionController::Base.cache_store = working = ActiveSupport::Cache::MemoryStore.new
      allow(working).to receive(:write).and_call_original

      first = error_page.at_css("#section-error-info").to_html
      writes = working.instance_variable_get(:@data).size
      expect(writes).to be_positive
      expect(error_page.at_css("#section-error-info").to_html).to eq(first)
      expect(working).to have_received(:write).exactly(writes).times
    end
  end
end
