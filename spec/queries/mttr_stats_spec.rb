# frozen_string_literal: true

require "rails_helper"

# hardening-1-0-rc2/REQ-44: the MTTR figures are computed in the database.
# rc.1 loaded every resolved row of the window into Ruby, and each week's rows
# again for the trend. Durations here are whole hours, so rc.1's rounding of
# each row changes nothing, and these are the values rc.1's code gives.
RSpec.describe RailsErrorDashboard::Queries::MttrStats do
  let(:app) { create(:application) }
  let(:other_app) { create(:application) }
  let(:start) { 30.days.ago }

  def resolved(hours, at:, error_type:, platform:, application: app)
    create(:error_log, application: application, error_type: error_type, platform: platform,
                       occurred_at: at, resolved: true, status: "resolved", resolved_at: at + hours.hours)
  end

  def week(index)
    (start + index.weeks).to_date.to_s
  end

  before { freeze_time }

  context "with resolved errors in four of the window's five weeks" do
    before do
      resolved(2, at: start + 1.day, error_type: "SecurityError", platform: "Web")          # critical, week 0
      resolved(4, at: start + 2.days, error_type: "NoMethodError", platform: "Web")         # high, week 0
      resolved(10, at: start + 8.days, error_type: "NoMethodError", platform: "iOS")        # high, week 1
      resolved(6, at: start + 9.days, error_type: "Timeout::Error", platform: "iOS")        # medium, week 1
      resolved(1, at: start + 15.days, error_type: "StandardError", platform: "Android")    # low, week 2
      resolved(3, at: start + 16.days, error_type: "ArgumentError", platform: "crash_capture") # high, week 2, not a listed platform
      resolved(8, at: start + 29.days, error_type: "KeyError", platform: "API")             # high, week 4
      # Not counted: unresolved, resolved before the window, another application's.
      create(:error_log, application: app, error_type: "NoMethodError", platform: "Web", occurred_at: start + 3.days)
      resolved(5, at: start - 1.day, error_type: "NoMethodError", platform: "Web")
      resolved(100, at: start + 4.days, error_type: "SecurityError", platform: "Web", application: other_app)
    end

    let(:stats) { described_class.call(30, application_id: app.id) }

    it "gives the overall figures" do
      expect(stats).to include(overall_mttr: 4.86, total_resolved: 7, fastest_resolution: 60, slowest_resolution: 10.0)
    end

    it "gives the figures by listed platform" do
      expect(stats[:mttr_by_platform]).to eq("Web" => 3.0, "iOS" => 8.0, "Android" => 1.0, "API" => 8.0)
    end

    it "gives the figures by severity, in severity order" do
      expect(stats[:mttr_by_severity]).to eq(critical: 2.0, high: 6.25, medium: 6.0, low: 1.0)
      expect(stats[:mttr_by_severity].keys).to eq(%i[critical high medium low])
    end

    it "gives the weekly trend, leaving out a week with nothing resolved" do
      expect(stats[:mttr_trend]).to eq(week(0) => 3.0, week(1) => 8.0, week(2) => 2.0, week(4) => 8.0)
    end

    it "loads no error row" do
      instantiated = []
      count = ->(*, payload) { instantiated << payload[:class_name] }
      ActiveSupport::Notifications.subscribed(count, "instantiation.active_record") do
        described_class.call(30, application_id: app.id)
      end

      expect(instantiated).not_to include("RailsErrorDashboard::ErrorLog")
    end
  end

  it "gives a one-week window's trend" do
    resolved(2, at: 3.days.ago, error_type: "NoMethodError", platform: "Web")

    expect(described_class.call(7, application_id: app.id)[:mttr_trend]).to eq(7.days.ago.to_date.to_s => 2.0)
  end

  it "gives empty figures when nothing was resolved" do
    expect(described_class.call(30, application_id: app.id)).to eq(
      overall_mttr: 0, mttr_by_platform: {}, mttr_by_severity: {}, mttr_trend: {},
      fastest_resolution: nil, slowest_resolution: nil, total_resolved: 0
    )
  end
end
