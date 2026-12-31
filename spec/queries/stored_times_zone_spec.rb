# frozen_string_literal: true

require "rails_helper"

# hardening-1-0-rc2/REQ-120. A time a query computes (MIN, MAX) or reads through
# select_all reaches Ruby as text on SQLite: "2026-11-02 02:00:00", stored in UTC
# and carrying no zone. Read as the host's local time, it moves by the zone's
# offset. PostgreSQL and MySQL return a time.
#
# Each instant falls on another day in the host's zone than in UTC, so a time
# read in the wrong zone, or left in UTC, names the wrong day.
RSpec.describe "Stored times read in the host's zone" do
  let!(:application) { create(:application) }

  around { |example| travel_to(Time.utc(2026, 11, 5, 12, 0, 0)) { example.run } }

  # The day and hour the host's clock showed.
  def clock(time)
    [ time.to_date, time.hour, time.min ]
  end

  {
    # Behind UTC: 02:00 on the 2nd is 21:00 on the 1st.
    "America/New_York" => { at: Time.utc(2026, 11, 2, 2, 0), day: Date.new(2026, 11, 1), hour: 21, min: 0 },
    # Ahead of UTC: 20:00 on the 1st is 01:30 on the 2nd.
    "Asia/Kolkata" => { at: Time.utc(2026, 11, 1, 20, 0), day: Date.new(2026, 11, 2), hour: 1, min: 30 }
  }.each do |zone, expected|
    context "in #{zone}" do
      around { |example| Time.use_zone(zone) { example.run } }

      let(:at) { expected[:at] }
      let(:later) { at + 1.day }
      let(:first_clock) { [ expected[:day], expected[:hour], expected[:min] ] }
      let(:last_clock) { [ expected[:day] + 1, expected[:hour], expected[:min] ] }

      describe "an event only its group's own count records" do
        let(:volume) do
          RailsErrorDashboard::Queries::EventVolume.new(RailsErrorDashboard::ErrorLog.all, Time.utc(2026, 10, 30))
        end

        before { create(:error_log, application: application, platform: "iOS", occurrence_count: 3, occurred_at: at) }

        it "is counted on the host's day (hardening-1-0-rc2/REQ-120)" do
          expect(volume.by_day).to eq(expected[:day] => 3)
          expect(volume.by_day_and_attribute(:platform)).to eq("iOS" => { expected[:day] => 3 })
        end

        it "is counted in the host's hour (hardening-1-0-rc2/REQ-120)" do
          expect(volume.by_hour_of_day.select { |_hour, events| events.positive? }).to eq(expected[:hour] => 3)
        end
      end

      describe "a release" do
        let(:release) { RailsErrorDashboard::Queries::ReleaseTimeline.call(30)[:releases].sole }

        before do
          [ at, later ].each { |time| create(:error_log, :with_version, application: application, occurred_at: time) }
        end

        it "is first and last seen when its occurrences happened (hardening-1-0-rc2/REQ-120)" do
          expect(release).to include(first_seen: at, last_seen: later)
          expect(clock(release[:first_seen])).to eq(first_clock)
          expect(clock(release[:last_seen])).to eq(last_clock)
        end

        it "is first and last seen when its groups happened, without a release on occurrences (hardening-1-0-rc2/REQ-120)" do
          stub_column_names(RailsErrorDashboard::ErrorOccurrence, only: %w[id error_log_id occurred_at])

          expect(release).to include(first_seen: at, last_seen: later)
          expect(clock(release[:first_seen])).to eq(first_clock)
          expect(clock(release[:last_seen])).to eq(last_clock)
        end
      end

      it "a swallowed exception is last seen when it was rescued (hardening-1-0-rc2/REQ-120)" do
        create(:swallowed_exception, application: application, raise_count: 10, rescue_count: 10,
                                     period_hour: at.beginning_of_hour, last_seen_at: at)

        last_seen = RailsErrorDashboard::Queries::SwallowedExceptionSummary.call(30)[:entries].sole[:last_seen]

        expect(last_seen).to eq(at)
        expect(clock(last_seen)).to eq(first_clock)
      end

      describe "the pages", type: :request do
        before { RailsErrorDashboard.configuration.authenticate_with = -> { true } }
        after { RailsErrorDashboard.configuration.authenticate_with = nil }

        # What the browser turns into "3 days ago".
        def shown_times
          Nokogiri::HTML(response.body).css("table [data-utc]").map { |node| Time.iso8601(node["data-utc"]) }
        end

        it "show a release's own times (hardening-1-0-rc2/REQ-120)" do
          [ at, later ].each { |time| create(:error_log, :with_version, application: application, occurred_at: time) }

          get "/error_dashboard/errors/releases"

          expect(response).to have_http_status(:ok)
          expect(shown_times).to eq([ at, later ])
        end

        it "show a swallowed exception's own time (hardening-1-0-rc2/REQ-120)" do
          allow(RailsErrorDashboard.configuration).to receive(:detect_swallowed_exceptions).and_return(true)
          create(:swallowed_exception, application: application, raise_count: 10, rescue_count: 10,
                                       period_hour: at.beginning_of_hour, last_seen_at: at)

          get "/error_dashboard/errors/swallowed_exceptions"

          expect(response).to have_http_status(:ok)
          expect(shown_times).to eq([ at ])
        end
      end
    end
  end
end
