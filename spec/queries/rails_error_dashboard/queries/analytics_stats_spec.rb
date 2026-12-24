# frozen_string_literal: true

require "rails_helper"

RSpec.describe RailsErrorDashboard::Queries::AnalyticsStats do
  describe ".call" do
    let!(:error1) { create(:error_log, occurred_at: 1.day.ago, resolved: false, platform: "iOS") }
    let!(:error2) { create(:error_log, occurred_at: 2.days.ago, resolved: true, platform: "Android") }
    let!(:error3) { create(:error_log, occurred_at: 5.days.ago, resolved: false, platform: "API") }
    let!(:old_error) { create(:error_log, occurred_at: 45.days.ago, resolved: false) }

    it "returns hash with all analytics data" do
      result = described_class.call

      expect(result).to be_a(Hash)
      expect(result.keys).to include(
        :days, :error_stats, :errors_over_time,
        :errors_by_type, :errors_by_platform,
        :errors_by_hour, :top_users, :resolution_rate
      )
      # audit-fixes-0-16-0/REQ-14: computed on every analytics cache miss and
      # rendered nowhere
      expect(result.keys).not_to include(:mobile_errors, :api_errors)
    end

    describe "application-scoped resolution rate" do
      it "counts resolved errors from the same application only, so the rate stays within 0..100" do
        target = create(:application, name: "Target scoped app")
        other = create(:application, name: "Other scoped app")
        create(:error_log, application: target, resolved: false, occurred_at: 1.day.ago)
        create_list(:error_log, 3, application: other, resolved: true, status: "resolved", occurred_at: 1.day.ago)

        expect(described_class.call(30, application_id: target.id)[:resolution_rate]).to eq(0)
        expect(described_class.call(30, application_id: other.id)[:resolution_rate]).to eq(100.0)
      end
    end

    it "includes the number of days" do
      result = described_class.call(30)

      expect(result[:days]).to eq(30)
    end

    describe "error statistics" do
      it "includes total count" do
        result = described_class.call(30)

        expect(result[:error_stats][:total]).to eq(3)
      end

      it "includes unresolved count" do
        result = described_class.call(30)

        expect(result[:error_stats][:unresolved]).to eq(2)
      end

      it "groups by error type" do
        result = described_class.call(30)

        expect(result[:error_stats][:by_type]).to be_a(Hash)
      end

      it "groups by day" do
        result = described_class.call(30)

        expect(result[:error_stats][:by_day]).to be_a(Hash)
      end

      it "sorts error types by count descending" do
        # Parent context has 3 StandardError instances (error1, error2, error3)
        # Create 3 NoMethodError to outnumber them
        create(:error_log, error_type: "NoMethodError", occurred_at: 1.day.ago)
        create(:error_log, error_type: "NoMethodError", occurred_at: 2.days.ago)
        create(:error_log, error_type: "NoMethodError", occurred_at: 3.days.ago)
        create(:error_log, error_type: "NoMethodError", occurred_at: 4.days.ago)
        create(:error_log, error_type: "ArgumentError", occurred_at: 1.day.ago)

        result = described_class.call(30)

        error_types = result[:error_stats][:by_type].keys
        expect(error_types.first).to eq("NoMethodError")
      end
    end

    describe "errors over time" do
      it "groups errors by day" do
        result = described_class.call(30)

        expect(result[:errors_over_time]).to be_a(Hash)
      end

      it "includes dates as keys" do
        result = described_class.call(30)

        expect(result[:errors_over_time].keys.first).to be_a(Date)
      end
    end

    describe "errors by type" do
      it "returns top 10 error types" do
        result = described_class.call(30)

        expect(result[:errors_by_type]).to be_a(Hash)
        expect(result[:errors_by_type].length).to be <= 10
      end

      it "sorts by count descending" do
        create(:error_log, error_type: "Error1", occurred_at: 1.day.ago)
        create(:error_log, error_type: "Error1", occurred_at: 2.days.ago)
        create(:error_log, error_type: "Error2", occurred_at: 1.day.ago)

        result = described_class.call(30)

        counts = result[:errors_by_type].values
        expect(counts).to eq(counts.sort.reverse)
      end

      context "with more than 10 error types" do
        before do
          12.times do |i|
            create(:error_log, error_type: "Error#{i}", occurred_at: 1.day.ago)
          end
        end

        it "limits to 10 types" do
          result = described_class.call(30)

          expect(result[:errors_by_type].length).to eq(10)
        end
      end
    end

    describe "errors by platform" do
      it "groups errors by platform" do
        result = described_class.call(30)

        expect(result[:errors_by_platform]).to be_a(Hash)
        expect(result[:errors_by_platform]["iOS"]).to eq(1)
        expect(result[:errors_by_platform]["Android"]).to eq(1)
        expect(result[:errors_by_platform]["API"]).to eq(1)
      end
    end

    describe "errors by hour" do
      it "groups errors by hour of day" do
        result = described_class.call(30)

        expect(result[:errors_by_hour]).to be_a(Hash)
      end

      it "uses hour-of-day integer keys (0..23) so the chart shows diurnal patterns" do
        # Regression: was group_by_hour returning chronological Time keys; now
        # group_by_hour_of_day returns Integer 0..23 keys matching the chart's
        # "Errors by Hour of Day" title and x-axis label.
        result = described_class.call(30)
        keys = result[:errors_by_hour].keys

        unless keys.empty?
          expect(keys.first).to be_a(Integer)
          expect(keys).to all(be_between(0, 23))
        end
      end
    end

    describe "top affected users" do
      context "when User model is not defined" do
        it "returns empty array" do
          allow(RailsErrorDashboard.configuration).to receive(:user_model).and_return(nil)

          result = described_class.call(30)

          expect(result[:top_users]).to eq([])
        end
      end

      context "when errors have user_id" do
        let!(:user_error1) { create(:error_log, user_id: 1, occurred_at: 1.day.ago) }
        let!(:user_error2) { create(:error_log, user_id: 1, occurred_at: 2.days.ago) }
        let!(:user_error3) { create(:error_log, user_id: 2, occurred_at: 1.day.ago) }

        before do
          allow(RailsErrorDashboard.configuration).to receive(:user_model).and_return("User")
        end

        it "returns array of user data hashes" do
          result = described_class.call(30)

          expect(result[:top_users]).to be_a(Array)
          expect(result[:top_users].first).to have_key(:user_id)
          expect(result[:top_users].first).to have_key(:email)
          expect(result[:top_users].first).to have_key(:count)
        end

        it "limits to top 10 users" do
          15.times do |i|
            create(:error_log, user_id: i + 10, occurred_at: 1.day.ago)
          end

          result = described_class.call(30)

          expect(result[:top_users].length).to be <= 10
        end

        it "sorts by error count descending" do
          result = described_class.call(30)

          counts = result[:top_users].map { |u| u[:count] }
          expect(counts).to eq(counts.sort.reverse)
        end

        it "handles missing users gracefully" do
          result = described_class.call(30)

          emails = result[:top_users].map { |u| u[:email] }
          expect(emails).to all(match(/User #\d+/))
        end
      end
    end

    describe "resolution rate" do
      context "with no errors" do
        before do
          RailsErrorDashboard::ErrorLog.destroy_all
        end

        it "returns 0" do
          result = described_class.call(30)

          expect(result[:resolution_rate]).to eq(0)
        end
      end

      context "with errors" do
        # Note: Parent context has error1 (unresolved), error2 (resolved), error3 (unresolved) = 1 resolved, 2 unresolved
        # This context adds: resolved1, resolved2, unresolved = 2 resolved, 1 unresolved
        # Total: 3 resolved, 3 unresolved = 50%
        let!(:resolved1) { create(:error_log, occurred_at: 1.day.ago, resolved: true) }
        let!(:resolved2) { create(:error_log, occurred_at: 2.days.ago, resolved: true) }
        let!(:unresolved) { create(:error_log, occurred_at: 3.days.ago, resolved: false) }

        it "calculates percentage of resolved errors" do
          result = described_class.call(30)

          expect(result[:resolution_rate]).to be_within(0.1).of(50.0)
        end

        it "rounds to 1 decimal place" do
          result = described_class.call(30)

          expect(result[:resolution_rate].to_s.split(".").last.length).to be <= 1
        end
      end

      context "with all errors resolved" do
        before do
          RailsErrorDashboard::ErrorLog.update_all(resolved: true)
        end

        it "returns 100%" do
          result = described_class.call(30)

          expect(result[:resolution_rate]).to eq(100.0)
        end
      end
    end

    describe "custom time range" do
      it "accepts custom days parameter" do
        result = described_class.call(7)

        expect(result[:days]).to eq(7)
      end

      it "filters errors by custom date range" do
        create(:error_log, occurred_at: 3.days.ago)
        create(:error_log, occurred_at: 10.days.ago)

        result = described_class.call(7)

        # Parent context has error1 (1 day), error2 (2 days), error3 (5 days) = 3 errors within 7 days
        # This test adds one at 3 days = 1 more within 7 days
        # Total: 4 errors within 7 days
        expect(result[:error_stats][:total]).to eq(4)
      end

      it "defaults to 30 days" do
        result = described_class.call

        expect(result[:days]).to eq(30)
      end
    end

    context "with no errors in time range" do
      before do
        RailsErrorDashboard::ErrorLog.destroy_all
      end

      it "returns zero counts" do
        result = described_class.call(30)

        expect(result[:error_stats][:total]).to eq(0)
      end

      it "returns empty hashes for groupings" do
        result = described_class.call(30)

        expect(result[:errors_by_type]).to eq({})
        expect(result[:errors_by_platform]).to eq({})
        expect(result[:top_users]).to eq([])
      end
    end
  end

  describe "errors_by_environment" do
    it "counts errors per environment, labelling NULL as unknown" do
      create(:error_log, occurred_at: 1.day.ago, environment: "production")
      create(:error_log, occurred_at: 1.day.ago, environment: "production")
      create(:error_log, occurred_at: 1.day.ago, environment: "staging")
      create(:error_log, occurred_at: 1.day.ago, environment: nil) # captured before the column existed
      Rails.cache.clear

      by_env = described_class.call[:errors_by_environment]
      expect(by_env["production"]).to eq(2)
      expect(by_env["staging"]).to eq(1)
      expect(by_env[:unknown]).to eq(1)
      expect(by_env).not_to have_key(nil)
    end

    it "returns an empty hash when the column is not migrated yet" do
      without = RailsErrorDashboard::ErrorLog.column_names - [ "environment" ]
      allow(RailsErrorDashboard::ErrorLog).to receive(:column_names).and_return(without)
      Rails.cache.clear

      expect(described_class.call[:errors_by_environment]).to eq({})
    end
  end

  # hardening-1-0-rc2/REQ-95. The pattern insights asked three queries for
  # each top error type, the top users one lookup each, and four figures were
  # worked out two or three times a call.
  describe "asked once for all of its top types and users" do
    let(:detector) { RailsErrorDashboard::Services::PatternDetector }

    around { |example| travel_to(Time.utc(2026, 11, 3, 17, 0, 0)) { example.run } }

    # The five-minute cache would answer a second call in the same example.
    def uncached_call
      Rails.cache.clear
      described_class.new(30).call
    end

    def groups(error_type, platform, times)
      times.each { |at| create(:error_log, error_type: error_type, platform: platform, occurred_at: at) }
    end

    it "runs the same statements for 2 and for 5 error types, platforms and users" do
      seed = DashboardSeed.new.grow_to(2)
      small = QueryGrowth.measure { uncached_call }
      seed.grow_to(5)
      large = QueryGrowth.measure { uncached_call }

      expect(QueryGrowth.difference(small, large)).to eq([])
      expect(QueryGrowth.n_plus_one_report(large)).to eq([])
      expect(large.count).to be_positive
    end

    it "asks for the by-type, by-day, total and resolved figures once a call" do
      DashboardSeed.new.grow_to(3)
      volumes = []
      allow(RailsErrorDashboard::Queries::EventVolume).to receive(:new).and_wrap_original do |original, *arguments|
        original.call(*arguments).tap do |volume|
          %i[by_group_attribute by_day count].each { |figure| allow(volume).to receive(figure).and_call_original }
          volumes << volume
        end
      end

      run = QueryGrowth.measure { uncached_call }

      expect(volumes.size).to eq(1)
      expect(volumes.first).to have_received(:by_group_attribute).with(:error_type).once
      expect(volumes.first).to have_received(:by_day).once
      expect(volumes.first).to have_received(:count).once
      # One count of resolved groups and one of unresolved.
      expect(run.statements.grep(/resolved\W* = /).size).to eq(2)
    end

    it "reads each top type's pattern and bursts from the groups on its most common platform" do
      burst = Array.new(6) { |index| 1.day.ago + (index * 10).seconds }
      steady = Array.new(3) { |index| (10 + index).days.ago }
      groups("BurstError", "iOS", burst)
      groups("BurstError", "Web", [ 9.days.ago, 10.days.ago ])
      groups("SteadyError", "Android", steady)
      # A burst from before the seven days the bursts are read from.
      old_burst = Array.new(5) { |index| 12.days.ago + (index * 10).seconds }
      groups("OldBurstError", "Web", old_burst)

      insights = uncached_call[:pattern_insights]

      expect(insights.keys).to eq(%w[BurstError OldBurstError SteadyError])
      expect(detector.detect_bursts(timestamps: old_burst)).not_to be_empty
      expect(insights["OldBurstError"]).to include(
        pattern: detector.analyze_cyclical_pattern(timestamps: old_burst, days: 30), bursts: [], has_bursts: false
      )
      expect(insights["BurstError"]).to eq(
        pattern: detector.analyze_cyclical_pattern(timestamps: burst, days: 30),
        bursts: detector.detect_bursts(timestamps: burst),
        has_pattern: detector.analyze_cyclical_pattern(timestamps: burst, days: 30)[:pattern_type] != :none,
        has_bursts: true
      )
      expect(insights["BurstError"][:bursts]).not_to be_empty
      # Its groups are older than the seven days the bursts are read from.
      expect(insights["SteadyError"]).to include(
        pattern: detector.analyze_cyclical_pattern(timestamps: steady, days: 30), bursts: [], has_bursts: false
      )
    end

    it "takes the platform that sorts first when two have as many groups" do
      android = [ 5.hours.ago, 6.hours.ago ]
      groups("TieError", "iOS", [ 2.days.ago, 3.days.ago ])
      groups("TieError", "Android", android)

      pattern = uncached_call[:pattern_insights].fetch("TieError")[:pattern]

      expect(pattern).to eq(detector.analyze_cyclical_pattern(timestamps: android, days: 30))
      expect(pattern).not_to eq(detector.analyze_cyclical_pattern(timestamps: [ 2.days.ago, 3.days.ago ], days: 30))
    end

    it "looks up the ten users it lists in one query on the host's table" do
      stub_const("QueryGrowthHostUser", HostUserDouble.build(12 => "twelve@example.com"))
      RailsErrorDashboard.configuration.user_model = "QueryGrowthHostUser"
      group = create(:error_log, occurred_at: 1.day.ago)
      12.times do |user|
        (user + 1).times { create(:error_occurrence, error_log: group, user_id: user + 1, occurred_at: 1.day.ago) }
      end

      top = uncached_call[:top_users]

      expect(QueryGrowthHostUser.lookups).to eq([ (3..12).to_a.reverse ])
      expect(top.first).to eq(user_id: 12, email: "twelve@example.com", count: 12)
      expect(top.last).to eq(user_id: 3, email: "User #3", count: 3)
    ensure
      RailsErrorDashboard.reset_configuration!
    end
  end
end
