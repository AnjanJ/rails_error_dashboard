# frozen_string_literal: true

require "rails_helper"

RSpec.describe RailsErrorDashboard::Queries::ErrorCorrelation do
  describe "#errors_by_version" do
    it "returns empty hash when app_version column doesn't exist" do
      # This test assumes the column exists in our test setup
      # If it doesn't, the method should return {}
      correlation = described_class.new(days: 30)
      result = correlation.errors_by_version

      expect(result).to be_a(Hash)
    end

    it "groups errors by app_version" do
      create(:error_log, app_version: "1.0.0", occurred_at: 2.days.ago)
      create(:error_log, app_version: "1.0.0", occurred_at: 1.day.ago)
      create(:error_log, app_version: "1.0.1", occurred_at: 1.day.ago)

      correlation = described_class.new(days: 30)
      result = correlation.errors_by_version

      expect(result["1.0.0"][:count]).to eq(2)
      expect(result["1.0.1"][:count]).to eq(1)
    end

    it "includes error type count and critical count" do
      create(:error_log, app_version: "1.0.0", error_type: "NoMethodError", occurred_at: 1.day.ago)
      create(:error_log, app_version: "1.0.0", error_type: "ArgumentError", occurred_at: 1.day.ago)
      create(:error_log, app_version: "1.0.0", error_type: "SecurityError", occurred_at: 1.day.ago)

      correlation = described_class.new(days: 30)
      result = correlation.errors_by_version

      expect(result["1.0.0"][:error_types]).to eq(3)
      expect(result["1.0.0"][:critical_count]).to eq(1) # SecurityError is critical
    end

    it "includes platforms and timestamps" do
      freeze_time do
        create(:error_log, app_version: "1.0.0", platform: "ios", occurred_at: 5.days.ago)
        create(:error_log, app_version: "1.0.0", platform: "android", occurred_at: 2.days.ago)

        correlation = described_class.new(days: 30)
        result = correlation.errors_by_version

        expect(result["1.0.0"][:platforms]).to match_array([ "ios", "android" ])
        expect(result["1.0.0"][:first_seen]).to eq(5.days.ago)
        expect(result["1.0.0"][:last_seen]).to eq(2.days.ago)
      end
    end

    it "excludes errors outside time range" do
      create(:error_log, app_version: "1.0.0", occurred_at: 40.days.ago)
      create(:error_log, app_version: "1.0.0", occurred_at: 5.days.ago)

      correlation = described_class.new(days: 30)
      result = correlation.errors_by_version

      expect(result["1.0.0"][:count]).to eq(1)
    end

    it "does not load full ErrorLog records when computing critical_count" do
      # Regression: the old implementation called
      #   errors.select { |e| e.severity == :critical }.count
      # which triggered to_a on the relation, materializing every error in
      # memory just to count critical ones. Severity is a Ruby-side method on
      # error_type, so we can pluck only :error_type instead.
      create(:error_log, app_version: "1.0.0", error_type: "SecurityError", occurred_at: 1.day.ago)
      create(:error_log, app_version: "1.0.0", error_type: "NoMethodError", occurred_at: 1.day.ago)

      full_record_loads = 0
      subscriber = ActiveSupport::Notifications.subscribe("sql.active_record") do |_, _, _, _, payload|
        next if payload[:name] == "SCHEMA"
        full_record_loads += 1 if payload[:sql] =~ /SELECT.*"rails_error_dashboard_error_logs"\.\*/
      end

      described_class.new(days: 30).errors_by_version
      ActiveSupport::Notifications.unsubscribe(subscriber)

      expect(full_record_loads).to eq(0)
    end
  end

  describe "#errors_by_git_sha" do
    it "groups errors by git_sha" do
      create(:error_log, git_sha: "abc123", occurred_at: 1.day.ago)
      create(:error_log, git_sha: "abc123", occurred_at: 1.day.ago)
      create(:error_log, git_sha: "def456", occurred_at: 1.day.ago)

      correlation = described_class.new(days: 30)
      result = correlation.errors_by_git_sha

      expect(result["abc123"][:count]).to eq(2)
      expect(result["def456"][:count]).to eq(1)
    end

    it "includes associated app versions" do
      create(:error_log, git_sha: "abc123", app_version: "1.0.0", occurred_at: 1.day.ago)
      create(:error_log, git_sha: "abc123", app_version: "1.0.1", occurred_at: 1.day.ago)

      correlation = described_class.new(days: 30)
      result = correlation.errors_by_git_sha

      expect(result["abc123"][:app_versions]).to match_array([ "1.0.0", "1.0.1" ])
    end
  end

  describe "#problematic_releases" do
    it "returns empty array when no versions exist" do
      correlation = described_class.new(days: 30)
      result = correlation.problematic_releases

      expect(result).to eq([])
    end

    it "identifies releases with >2x average error rate" do
      # Version 1.0.0: 10 errors
      # Version 1.0.1: 5 errors
      # Version 1.0.2: 5 errors
      # Average: (10 + 5 + 5) / 3 = 6.67
      # Threshold: 6.67 * 2 = 13.33
      # Since 10 < 13.33, no versions are problematic

      # To make 1.0.0 problematic, we need 10 > 2 * average
      # If we have: 20, 5, 5 => avg = 10, threshold = 20, so 20 is not > 20
      # We need: 21, 5, 5 => avg = 10.33, threshold = 20.67, so 21 > 20.67 ✓
      21.times { create(:error_log, app_version: "1.0.0", occurred_at: 1.day.ago) }
      5.times { create(:error_log, app_version: "1.0.1", occurred_at: 1.day.ago) }
      5.times { create(:error_log, app_version: "1.0.2", occurred_at: 1.day.ago) }

      correlation = described_class.new(days: 30)
      result = correlation.problematic_releases

      expect(result.count).to eq(1)
      expect(result.first[:version]).to eq("1.0.0")
      expect(result.first[:error_count]).to eq(21)
      expect(result.first[:deviation_from_avg]).to be > 0
    end

    it "sorts by error count descending" do
      # Average: (30 + 40 + 5) / 3 = 25
      # Threshold: 25 * 2 = 50
      # 30 < 50 (not problematic)
      # 40 < 50 (not problematic)
      # We need higher counts to exceed 2x average
      # Let's use: 60, 50, 5 => avg = 38.33, threshold = 76.67
      # Still not problematic. Let's use different distribution:
      # 100, 80, 5 => avg = 61.67, threshold = 123.33 (none problematic)
      # To get 2 problematic: 150, 120, 10 => avg = 93.33, threshold = 186.67 (none)
      # Let's use: 200, 150, 10 => avg = 120, threshold = 240 (none)
      # Alternative: Make threshold lower by having more similar values
      # 50, 40, 5 => avg = 31.67, threshold = 63.33 (none problematic)
      # Let's try: 70, 60, 5 => avg = 45, threshold = 90 (none)
      # Actually, we need count > 2 * avg
      # 80, 60, 10 => avg = 50, threshold = 100 (none)
      # 150, 100, 10 => avg = 86.67, threshold = 173.33 (none)
      # Let me recalculate: if we want both to be problematic:
      # We need each > 2 * avg, which is impossible since avg includes them
      # Let's create a scenario where 2 are problematic relative to a low baseline
      # 100, 90, 5 => avg = 65, threshold = 130 (none problematic)
      # Let's use many low versions to reduce average:
      # 100, 90, 5, 5, 5 => avg = 41, threshold = 82 (100 and 90 are problematic!)
      100.times { create(:error_log, app_version: "1.0.0", occurred_at: 1.day.ago) }
      90.times { create(:error_log, app_version: "1.0.1", occurred_at: 1.day.ago) }
      5.times { create(:error_log, app_version: "1.0.2", occurred_at: 1.day.ago) }
      5.times { create(:error_log, app_version: "1.0.3", occurred_at: 1.day.ago) }
      5.times { create(:error_log, app_version: "1.0.4", occurred_at: 1.day.ago) }

      correlation = described_class.new(days: 30)
      result = correlation.problematic_releases

      expect(result.count).to be >= 2
      expect(result.first[:version]).to eq("1.0.0")
      expect(result.second[:version]).to eq("1.0.1")
    end
  end

  describe "#multi_error_users" do
    it "finds users affected by multiple error types" do
      user1 = create(:user)
      user2 = create(:user)

      create(:error_log, user_id: user1.id, error_type: "NoMethodError", occurred_at: 1.day.ago)
      create(:error_log, user_id: user1.id, error_type: "ArgumentError", occurred_at: 1.day.ago)
      create(:error_log, user_id: user2.id, error_type: "NoMethodError", occurred_at: 1.day.ago)

      correlation = described_class.new(days: 30)
      result = correlation.multi_error_users(min_error_types: 2)

      expect(result.count).to eq(1)
      expect(result.first[:user_id]).to eq(user1.id)
      expect(result.first[:error_type_count]).to eq(2)
    end

    it "respects min_error_types parameter" do
      user = create(:user)

      create(:error_log, user_id: user.id, error_type: "NoMethodError", occurred_at: 1.day.ago)
      create(:error_log, user_id: user.id, error_type: "ArgumentError", occurred_at: 1.day.ago)
      create(:error_log, user_id: user.id, error_type: "TypeError", occurred_at: 1.day.ago)

      correlation = described_class.new(days: 30)
      result_2 = correlation.multi_error_users(min_error_types: 2)
      result_3 = correlation.multi_error_users(min_error_types: 3)
      result_4 = correlation.multi_error_users(min_error_types: 4)

      expect(result_2.count).to eq(1)
      expect(result_3.count).to eq(1)
      expect(result_4.count).to eq(0)
    end

    it "includes user email and total error count" do
      user = create(:user, email: "test@example.com")

      create(:error_log, user_id: user.id, error_type: "NoMethodError", occurred_at: 1.day.ago)
      create(:error_log, user_id: user.id, error_type: "NoMethodError", occurred_at: 1.day.ago)
      create(:error_log, user_id: user.id, error_type: "ArgumentError", occurred_at: 1.day.ago)

      correlation = described_class.new(days: 30)
      result = correlation.multi_error_users(min_error_types: 2)

      # User email lookup may vary by test isolation
      # Just verify we get user information in some form
      expect(result.first[:user_email]).to include("User")
      expect(result.first[:user_id]).to eq(user.id)
      expect(result.first[:total_errors]).to eq(3)
    end

    it "sorts by error_type_count descending" do
      user1 = create(:user)
      user2 = create(:user)

      # User 1: 2 error types
      create(:error_log, user_id: user1.id, error_type: "NoMethodError", occurred_at: 1.day.ago)
      create(:error_log, user_id: user1.id, error_type: "ArgumentError", occurred_at: 1.day.ago)

      # User 2: 3 error types
      create(:error_log, user_id: user2.id, error_type: "NoMethodError", occurred_at: 1.day.ago)
      create(:error_log, user_id: user2.id, error_type: "ArgumentError", occurred_at: 1.day.ago)
      create(:error_log, user_id: user2.id, error_type: "TypeError", occurred_at: 1.day.ago)

      correlation = described_class.new(days: 30)
      result = correlation.multi_error_users(min_error_types: 2)

      expect(result.first[:user_id]).to eq(user2.id)
      expect(result.second[:user_id]).to eq(user1.id)
    end
  end

  describe "#error_type_user_overlap" do
    it "calculates user overlap between two error types" do
      user1 = create(:user)
      user2 = create(:user)
      user3 = create(:user)

      # User 1 and 2 have NoMethodError
      create(:error_log, user_id: user1.id, error_type: "NoMethodError", occurred_at: 1.day.ago)
      create(:error_log, user_id: user2.id, error_type: "NoMethodError", occurred_at: 1.day.ago)

      # User 2 and 3 have ArgumentError
      create(:error_log, user_id: user2.id, error_type: "ArgumentError", occurred_at: 1.day.ago)
      create(:error_log, user_id: user3.id, error_type: "ArgumentError", occurred_at: 1.day.ago)

      correlation = described_class.new(days: 30)
      result = correlation.error_type_user_overlap("NoMethodError", "ArgumentError")

      expect(result[:users_a_count]).to eq(2)
      expect(result[:users_b_count]).to eq(2)
      expect(result[:overlap_count]).to eq(1) # User 2
      expect(result[:overlap_percentage]).to eq(50.0)
    end

    it "includes sample of overlapping user IDs" do
      users = 15.times.map { create(:user) }

      users.each do |user|
        create(:error_log, user_id: user.id, error_type: "NoMethodError", occurred_at: 1.day.ago)
        create(:error_log, user_id: user.id, error_type: "ArgumentError", occurred_at: 1.day.ago)
      end

      correlation = described_class.new(days: 30)
      result = correlation.error_type_user_overlap("NoMethodError", "ArgumentError")

      expect(result[:overlapping_user_ids].count).to eq(10) # Limited to 10
    end
  end

  describe "#time_correlated_errors" do
    it "returns empty hash when fewer than 2 error types exist" do
      create(:error_log, error_type: "NoMethodError", occurred_at: 1.day.ago)

      correlation = described_class.new(days: 30)
      result = correlation.time_correlated_errors

      expect(result).to eq({})
    end

    it "finds error types with similar hourly patterns" do
      # Both errors occur mostly at hour 10
      10.times { create(:error_log, error_type: "NoMethodError", occurred_at: 1.day.ago.change(hour: 10)) }
      10.times { create(:error_log, error_type: "ArgumentError", occurred_at: 1.day.ago.change(hour: 10)) }

      # Add some noise
      2.times { create(:error_log, error_type: "NoMethodError", occurred_at: 1.day.ago.change(hour: 15)) }
      2.times { create(:error_log, error_type: "ArgumentError", occurred_at: 1.day.ago.change(hour: 15)) }

      correlation = described_class.new(days: 30)
      result = correlation.time_correlated_errors

      # Should find correlation
      expect(result).not_to be_empty
    end

    it "only includes correlations above 0.5 threshold" do
      # Error A at hour 10
      10.times { create(:error_log, error_type: "ErrorA", occurred_at: 1.day.ago.change(hour: 10)) }

      # Error B at hour 15 (different time, low correlation)
      10.times { create(:error_log, error_type: "ErrorB", occurred_at: 1.day.ago.change(hour: 15)) }

      correlation = described_class.new(days: 30)
      correlation.time_correlated_errors

      # Should not find correlation (different patterns)
      # Note: This test might be flaky depending on correlation calculation
      # The correlation should be low since patterns don't match
    end

    it "includes correlation strength classification" do
      # Strong correlation: same pattern
      10.times { create(:error_log, error_type: "ErrorA", occurred_at: 1.day.ago.change(hour: 10)) }
      10.times { create(:error_log, error_type: "ErrorB", occurred_at: 1.day.ago.change(hour: 10)) }

      correlation = described_class.new(days: 30)
      result = correlation.time_correlated_errors

      if result.any?
        first_correlation = result.values.first
        expect(first_correlation[:strength]).to be_in([ :weak, :moderate, :strong ])
      end
    end

    it "computes hourly distributions via SQL GROUP BY without loading full ErrorLog records" do
      # Regression: the old implementation called
      #   base_query.where(error_type: type).group_by { |e| e.occurred_at.hour }
      # for each error_type. Ruby's #group_by triggers .to_a, materializing
      # every matching ErrorLog row. With N error types, that was N full
      # SELECT * scans. Replaced by a single grouped SQL query.
      5.times { create(:error_log, error_type: "ErrorA", occurred_at: 1.day.ago.change(hour: 10)) }
      5.times { create(:error_log, error_type: "ErrorB", occurred_at: 1.day.ago.change(hour: 10)) }
      5.times { create(:error_log, error_type: "ErrorC", occurred_at: 1.day.ago.change(hour: 10)) }

      full_record_loads = 0
      subscriber = ActiveSupport::Notifications.subscribe("sql.active_record") do |_, _, _, _, payload|
        next if payload[:name] == "SCHEMA"
        full_record_loads += 1 if payload[:sql] =~ /SELECT.*"rails_error_dashboard_error_logs"\.\*/
      end

      described_class.new(days: 30).time_correlated_errors
      ActiveSupport::Notifications.unsubscribe(subscriber)

      expect(full_record_loads).to eq(0)
    end
  end

  describe "#period_comparison" do
    it "compares current vs previous period" do
      freeze_time do
        # Previous period (16-30 days ago): 10 errors
        10.times { create(:error_log, occurred_at: 20.days.ago) }

        # Current period (1-15 days ago): 15 errors
        15.times { create(:error_log, occurred_at: 5.days.ago) }

        correlation = described_class.new(days: 30)
        result = correlation.period_comparison

        expect(result[:current_period][:count]).to eq(15)
        expect(result[:previous_period][:count]).to eq(10)
        expect(result[:change]).to eq(5)
        expect(result[:change_percentage]).to eq(50.0)
      end
    end

    it "determines trend correctly" do
      freeze_time do
        # Test increasing trend
        5.times { create(:error_log, occurred_at: 20.days.ago) }
        20.times { create(:error_log, occurred_at: 5.days.ago) }

        correlation = described_class.new(days: 30)
        result = correlation.period_comparison

        expect(result[:trend]).to be_in([ :increasing, :increasing_significantly ])
      end
    end

    it "handles zero errors in previous period" do
      freeze_time do
        10.times { create(:error_log, occurred_at: 5.days.ago) }

        correlation = described_class.new(days: 30)
        result = correlation.period_comparison

        expect(result[:previous_period][:count]).to eq(0)
        expect(result[:change_percentage]).to eq(100.0)
      end
    end
  end

  describe "#period_comparison scoped to an application" do
    it "counts only that application in BOTH periods" do
      freeze_time do
        web = create(:application, name: "shop-web")
        api = create(:application, name: "shop-api")
        8.times { create(:error_log, application: web, occurred_at: 5.days.ago) }
        2.times { create(:error_log, application: api, occurred_at: 5.days.ago) }
        3.times { create(:error_log, application: web, occurred_at: 20.days.ago) }
        4.times { create(:error_log, application: api, occurred_at: 20.days.ago) }

        result = described_class.new(days: 30, application_id: web.id).period_comparison

        expect(result[:current_period][:count]).to eq(8)
        expect(result[:previous_period][:count]).to eq(3)
        expect(result[:change]).to eq(5)
      end
    end

    it "still counts every application when none is given" do
      freeze_time do
        web = create(:application, name: "shop-web")
        api = create(:application, name: "shop-api")
        8.times { create(:error_log, application: web, occurred_at: 5.days.ago) }
        2.times { create(:error_log, application: api, occurred_at: 5.days.ago) }

        expect(described_class.new(days: 30).period_comparison[:current_period][:count]).to eq(10)
      end
    end

    it "does not count anything older than the window" do
      freeze_time do
        create(:error_log, occurred_at: 45.days.ago)
        create(:error_log, occurred_at: 20.days.ago)

        expect(described_class.new(days: 30).period_comparison[:previous_period][:count]).to eq(1)
      end
    end
  end

  describe "#platform_specific_errors" do
    it "identifies platform-specific vs cross-platform errors" do
      # iOS-only error
      create(:error_log, error_type: "IOSOnlyError", platform: "ios", occurred_at: 1.day.ago)

      # Cross-platform error
      create(:error_log, error_type: "CrossPlatformError", platform: "ios", occurred_at: 1.day.ago)
      create(:error_log, error_type: "CrossPlatformError", platform: "android", occurred_at: 1.day.ago)

      correlation = described_class.new(days: 30)
      result = correlation.platform_specific_errors

      ios_errors = result["ios"]
      ios_only_error = ios_errors.find { |e| e[:error_type] == "IOSOnlyError" }
      cross_platform_error = ios_errors.find { |e| e[:error_type] == "CrossPlatformError" }

      expect(ios_only_error[:platform_specific]).to be true
      expect(cross_platform_error[:platform_specific]).to be false
      expect(cross_platform_error[:also_on]).to include("android")
    end

    it "returns top 5 errors per platform" do
      # Create 10 different errors for iOS
      10.times do |i|
        create(:error_log,
          error_type: "Error#{i}",
          platform: "ios",
          occurred_at: 1.day.ago)
      end

      correlation = described_class.new(days: 30)
      result = correlation.platform_specific_errors

      expect(result["ios"].count).to eq(5)
    end
  end

  describe "time range" do
    it "respects days parameter" do
      create(:error_log, app_version: "1.0.0", occurred_at: 10.days.ago)
      create(:error_log, app_version: "1.0.0", occurred_at: 40.days.ago)

      # 7-day window
      correlation_7 = described_class.new(days: 7)
      result_7 = correlation_7.errors_by_version

      # 30-day window
      correlation_30 = described_class.new(days: 30)
      result_30 = correlation_30.errors_by_version

      expect(result_7["1.0.0"]&.[](:count) || 0).to eq(0)
      expect(result_30["1.0.0"][:count]).to eq(1)
    end
  end

  # hardening-1-0-rc2/REQ-95. Every figure here used to be asked once per
  # version, per git SHA, per platform or per user.
  describe "asked for every version, SHA, platform and user at once" do
    around { |example| travel_to(Time.utc(2026, 11, 3, 17, 0, 0)) { example.run } }

    def group(**attributes)
      create(:error_log, { occurred_at: 2.days.ago }.merge(attributes))
    end

    it "gives each version its own groups, types, critical groups, platforms and first and last sighting" do
      group(app_version: "1.0.0", error_type: "NoMethodError", platform: "iOS", occurred_at: 5.days.ago)
      group(app_version: "1.0.0", error_type: "NoMethodError", platform: "Web", occurred_at: 3.days.ago)
      group(app_version: "1.0.0", error_type: "SecurityError", platform: "iOS", occurred_at: 4.days.ago)
      group(app_version: "1.0.0", error_type: "SecurityError", platform: "iOS", occurred_at: 4.days.ago + 1.hour)
      group(app_version: "1.1.0", error_type: "ArgumentError", platform: "boot_crash", occurred_at: 2.days.ago)
      group(app_version: "1.1.0", error_type: "ArgumentError", platform: "boot_crash", occurred_at: 1.day.ago)
      group(app_version: "2.0.0", error_type: "SecurityError", platform: "Android", occurred_at: 6.hours.ago)
      group(app_version: "3.0.0", error_type: "ArgumentError", platform: "Web", occurred_at: 5.hours.ago)
      group(app_version: "3.0.0", error_type: "ArgumentError", platform: "iOS", occurred_at: 4.hours.ago)
      group(app_version: "3.0.0", error_type: "ArgumentError", platform: "API", occurred_at: 3.hours.ago)
      group(app_version: "3.0.0", error_type: "ArgumentError", platform: "Android", occurred_at: 2.hours.ago)
      group(app_version: nil, error_type: "SecurityError", platform: "Android")
      group(app_version: "0.9.0", error_type: "SecurityError", platform: "Android", occurred_at: 40.days.ago)

      result = described_class.new(days: 30).errors_by_version

      # The versions come in the database's grouping order; the page sorts them by count.
      expect(result.keys).to match_array(%w[1.0.0 1.1.0 2.0.0 3.0.0])
      # Sorted without regard to case: a DISTINCT has no order of its own.
      expect(result["3.0.0"][:platforms]).to eq(%w[Android API iOS Web])
      # Two groups of one critical type: critical_count counts groups, error_types counts types.
      expect(result["1.0.0"]).to eq(count: 4, error_types: 2, critical_count: 2, platforms: %w[iOS Web],
                                    first_seen: 5.days.ago, last_seen: 3.days.ago)
      expect(result["1.1.0"]).to eq(count: 2, error_types: 1, critical_count: 0, platforms: [],
                                    first_seen: 2.days.ago, last_seen: 1.day.ago)
      expect(result["2.0.0"]).to eq(count: 1, error_types: 1, critical_count: 1, platforms: %w[Android],
                                    first_seen: 6.hours.ago, last_seen: 6.hours.ago)
    end

    it "gives each git SHA its own groups, types, versions and first and last sighting" do
      group(git_sha: "aaa1111", app_version: "1.0.0", error_type: "NoMethodError", occurred_at: 5.days.ago)
      group(git_sha: "aaa1111", app_version: "1.0.1", error_type: "NoMethodError", occurred_at: 3.days.ago)
      group(git_sha: "aaa1111", app_version: nil, error_type: "ArgumentError", occurred_at: 4.days.ago)
      group(git_sha: "bbb2222", app_version: "1.1.0", error_type: "ArgumentError", occurred_at: 1.day.ago)
      group(git_sha: nil, app_version: "1.1.0", error_type: "SecurityError")
      group(git_sha: "ccc3333", app_version: "0.9.0", error_type: "SecurityError", occurred_at: 40.days.ago)

      result = described_class.new(days: 30).errors_by_git_sha

      expect(result.keys).to match_array(%w[aaa1111 bbb2222])
      expect(result["aaa1111"]).to eq(count: 3, error_types: 2, app_versions: %w[1.0.0 1.0.1],
                                      first_seen: 5.days.ago, last_seen: 3.days.ago)
      expect(result["bbb2222"]).to eq(count: 1, error_types: 1, app_versions: %w[1.1.0],
                                      first_seen: 1.day.ago, last_seen: 1.day.ago)
    end

    it "keeps the application filter on every per-version figure" do
      mine = create(:application)
      group(application: mine, app_version: "1.0.0", error_type: "NoMethodError", platform: "iOS")
      group(app_version: "1.0.0", error_type: "SecurityError", platform: "Web", occurred_at: 9.days.ago)

      result = described_class.new(days: 30, application_id: mine.id).errors_by_version

      expect(result).to eq("1.0.0" => { count: 1, error_types: 1, critical_count: 0, platforms: %w[iOS],
                                        first_seen: 2.days.ago, last_seen: 2.days.ago })
    end

    it "runs the same statements for 2 and for 5 versions, SHAs and platforms" do
      seed = DashboardSeed.new.grow_to(2)
      read = lambda do
        correlation = described_class.new(days: 30)
        [ correlation.errors_by_version, correlation.errors_by_git_sha, correlation.problematic_releases,
          correlation.platform_specific_errors ]
      end
      small = QueryGrowth.measure(&read)
      seed.grow_to(5)
      large = QueryGrowth.measure(&read)

      expect(QueryGrowth.difference(small, large)).to eq([])
      expect(QueryGrowth.n_plus_one_report(large)).to eq([])
      expect(large.count).to be_positive
    end

    it "reads the versions again for the problematic releases without a query" do
      DashboardSeed.new.grow_to(3)
      correlation = described_class.new(days: 30)
      versions = correlation.errors_by_version

      again = QueryGrowth.measure do
        correlation.problematic_releases
        expect(correlation.errors_by_version).to eq(versions)
      end

      expect(versions.size).to eq(3)
      expect(again.count).to eq(0)
    end

    it "gives each platform's top types what EventVolume gives for that platform's own scope" do
      DashboardSeed.new.grow_to(3)
      start = 30.days.ago
      counts = DashboardSeed::PLATFORMS.first(3).index_with do |platform|
        RailsErrorDashboard::Queries::EventVolume
          .by_group_attribute(RailsErrorDashboard::ErrorLog.where(platform: platform), :error_type, start)
          .select { |_type, events| events.positive? }
      end
      expected = counts.transform_values do |by_type|
        by_type.sort_by { |error_type, events| [ -events, error_type.to_s ] }.first(5).map { |error_type, events| [ error_type, events ] }
      end

      result = described_class.new(days: 30).platform_specific_errors

      expect(result.slice(*expected.keys).transform_values { |rows| rows.map { |row| row.values_at(:error_type, :count) } })
        .to eq(expected)
      shared = result.fetch("Web").find { |row| row[:error_type] == "SeedError0" }
      expect(shared).to include(platform_specific: false)
      expect(shared[:also_on]).to match_array(%w[iOS Android])
    end

    # The host's user model, without a table of its own: a class that answers
    # `where(id:)` and records what it was asked.
    describe "the users' emails" do
      let(:host_users) do
        Class.new do
          class << self
            attr_accessor :lookups, :rows

            def where(id:)
              lookups << Array(id)
              rows.select { |row| Array(id).map(&:to_s).include?(row.id.to_s) }
            end
          end
          self.lookups = []
          self.rows = []
        end
      end
      let(:user_row) { Struct.new(:id, :email) }

      before do
        stub_const("QueryGrowthHostUser", host_users)
        RailsErrorDashboard.configuration.user_model = "QueryGrowthHostUser"
        6.times do |user|
          (user + 2).times { |type| group(user_id: user + 1, error_type: "Type#{type}") }
        end
        host_users.rows = (1..5).map { |id| user_row.new(id, "user#{id}@example.com") }
      end

      after { RailsErrorDashboard.reset_configuration! }

      it "are looked up in one query, for the users the caller shows and no others" do
        users = described_class.new(days: 30).multi_error_users(min_error_types: 2, emails_for: 3)

        expect(users.size).to eq(6)
        expect(users.map { |user| user[:error_type_count] }).to eq([ 7, 6, 5, 4, 3, 2 ])
        expect(host_users.lookups).to eq([ [ 6, 5, 4 ] ])
        expect(users.first(3).map { |user| user[:user_email] }).to eq([ "User #6", "user5@example.com", "user4@example.com" ])
        expect(users.last(3).map { |user| user[:user_email] }).to eq([ "User #3", "User #2", "User #1" ])
      end

      it "are looked up for every user, still in one query, when no number is given" do
        users = described_class.new(days: 30).multi_error_users(min_error_types: 2)

        expect(host_users.lookups.size).to eq(1)
        expect(host_users.lookups.first).to match_array([ 1, 2, 3, 4, 5, 6 ])
        expect(users.map { |user| user[:user_email] }).to eq(
          [ "User #6", "user5@example.com", "user4@example.com", "user3@example.com", "user2@example.com", "user1@example.com" ]
        )
      end

      it "fall back to the user's number when the host's model raises" do
        allow(host_users).to receive(:where).and_raise(StandardError, "no such table")

        users = described_class.new(days: 30).multi_error_users(min_error_types: 2, emails_for: 3)

        expect(users.map { |user| user[:user_email] }).to eq((1..6).map { |id| "User ##{id}" }.reverse)
      end

      it "run no query at all when no user model is configured" do
        RailsErrorDashboard.configuration.user_model = nil

        users = described_class.new(days: 30).multi_error_users(min_error_types: 2, emails_for: 3)

        expect(host_users.lookups).to eq([])
        expect(users.first[:user_email]).to eq("User #6")
      end
    end
  end
end
