# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Job Health Summary page", type: :request do
  let!(:application) { create(:application) }

  before do
    RailsErrorDashboard.configuration.authenticate_with = -> { true }
  end

  after do
    RailsErrorDashboard.configuration.authenticate_with = nil
    RailsErrorDashboard.configuration.enable_system_health = false
  end

  describe "GET /error_dashboard/errors/job_health_summary" do
    context "when system_health is disabled" do
      before do
        RailsErrorDashboard.configuration.enable_system_health = false
      end

      it "redirects to errors index with alert" do
        get "/error_dashboard/errors/job_health_summary"
        expect(response).to redirect_to("/error_dashboard/errors")
        follow_redirect!
        expect(response.body).to include("System health is not enabled")
      end
    end

    context "when system_health is enabled" do
      before do
        RailsErrorDashboard.configuration.enable_system_health = true
      end

      it "returns 200" do
        get "/error_dashboard/errors/job_health_summary"
        expect(response).to have_http_status(:ok)
      end

      it "shows empty state when no job data exists" do
        get "/error_dashboard/errors/job_health_summary"
        expect(response.body).to include("No Job Queue Data Found")
      end

      it "shows job stats from system_health" do
        create(:error_log,
          application: application,
          system_health: {
            "job_queue" => {
              "adapter" => "sidekiq",
              "enqueued" => 42,
              "failed" => 5,
              "dead" => 2,
              "retry" => 1,
              "workers" => 10
            }
          }.to_json,
          occurred_at: 1.day.ago)

        get "/error_dashboard/errors/job_health_summary"
        expect(response.body).to include("sidekiq")
        expect(response.body).to include("42 enqueued")
      end

      it "displays summary cards" do
        create(:error_log,
          application: application,
          system_health: {
            "job_queue" => {
              "adapter" => "sidekiq",
              "enqueued" => 10,
              "failed" => 3
            }
          }.to_json,
          occurred_at: 1.day.ago)

        get "/error_dashboard/errors/job_health_summary"
        expect(response.body).to include("Errors with Job Data")
        expect(response.body).to include("Total Failed Jobs")
        expect(response.body).to include("Adapters Detected")
      end

      it "accepts days parameter" do
        get "/error_dashboard/errors/job_health_summary", params: { days: 7 }
        expect(response).to have_http_status(:ok)
        expect(response.body).to include("7 Days")
      end

      it "links to error detail pages" do
        error = create(:error_log,
          application: application,
          system_health: {
            "job_queue" => {
              "adapter" => "sidekiq",
              "enqueued" => 1,
              "failed" => 0
            }
          }.to_json,
          occurred_at: 1.day.ago)

        get "/error_dashboard/errors/job_health_summary"
        expect(response.body).to include("/error_dashboard/errors/#{error.id}")
      end

      it "includes Active Job Guide link" do
        create(:error_log,
          application: application,
          system_health: {
            "job_queue" => {
              "adapter" => "sidekiq",
              "enqueued" => 1,
              "failed" => 0
            }
          }.to_json,
          occurred_at: 1.day.ago)

        get "/error_dashboard/errors/job_health_summary"
        expect(response.body).to include("guides.rubyonrails.org/active_job_basics.html")
      end

      it "color-codes failed jobs with red badge" do
        create(:error_log,
          application: application,
          system_health: {
            "job_queue" => {
              "adapter" => "sidekiq",
              "enqueued" => 10,
              "failed" => 5
            }
          }.to_json,
          occurred_at: 1.day.ago)

        get "/error_dashboard/errors/job_health_summary"
        expect(response.body).to include("bg-danger")
      end

      # A capture inside a host transaction stores the adapter's name and no
      # counts (hardening-1-0-rc2/REQ-179), as does a count that failed. A
      # missing count is unknown, not zero.
      def job_row_cells
        Nokogiri::HTML(response.body).css("table tbody tr").map { |row| row.css("td").map { |cell| cell.text.squish } }
      end

      it "shows N/A, not 0, for counts it doesn't have (hardening-1-0-rc2/REQ-179)" do
        %w[async solid_queue].each do |adapter|
          create(:error_log, application: application, system_health: { "job_queue" => { "adapter" => adapter } }.to_json, occurred_at: 1.day.ago)
        end

        get "/error_dashboard/errors/job_health_summary"

        not_available = I18n.t("red.common.not_available")
        rows = job_row_cells
        expect(rows.size).to eq(2)
        rows.each do |cells|
          expect(cells[2]).to eq(not_available)
          expect(cells[3]).to eq(not_available)
          expect(cells[4]).to eq(not_available)
        end
        expect(response.body).not_to include(%(<span class="text-success">0</span>))
      end

      it "still shows the counts it has, a zero included (hardening-1-0-rc2/REQ-179)" do
        create(:error_log, application: application, occurred_at: 1.day.ago, system_health: {
          "job_queue" => { "adapter" => "solid_queue", "ready" => 3, "failed" => 0, "claimed" => 1, "blocked" => 0, "scheduled" => 2 }
        }.to_json)

        get "/error_dashboard/errors/job_health_summary"

        cells = job_row_cells.first
        expect(cells[2]).to eq("0")
        expect(cells[3]).to include("3")
        expect(cells[4]).not_to include(I18n.t("red.common.not_available"))
      end
    end
  end
end
