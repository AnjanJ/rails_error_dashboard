# frozen_string_literal: true

require "rails_helper"

RSpec.describe RailsErrorDashboard::Queries::UserImpactSummary do
  let!(:app) { create(:application) }

  describe ".call" do
    it "returns entries and summary keys" do
      result = described_class.call(30)
      expect(result).to have_key(:entries)
      expect(result).to have_key(:summary)
    end

    it "returns empty results when no errors with user_id exist" do
      create(:error_log, application: app, user_id: nil)

      result = described_class.call(30)
      expect(result[:entries]).to be_empty
      expect(result[:summary][:total_error_types_with_users]).to eq(0)
    end

    context "with user-attributed errors" do
      before do
        # NoMethodError: 3 unique users (1, 2, 3)
        create(:error_log, application: app, error_type: "NoMethodError", user_id: 1, occurred_at: 5.days.ago)
        create(:error_log, application: app, error_type: "NoMethodError", user_id: 2, occurred_at: 4.days.ago)
        create(:error_log, application: app, error_type: "NoMethodError", user_id: 3, occurred_at: 3.days.ago)
        create(:error_log, application: app, error_type: "NoMethodError", user_id: 1, occurred_at: 2.days.ago) # duplicate user

        # TypeError: 1 unique user (1) but 3 occurrences
        create(:error_log, application: app, error_type: "TypeError", user_id: 1, occurred_at: 5.days.ago)
        create(:error_log, application: app, error_type: "TypeError", user_id: 1, occurred_at: 4.days.ago)
        create(:error_log, application: app, error_type: "TypeError", user_id: 1, occurred_at: 3.days.ago)
      end

      it "ranks errors by unique users affected (not occurrence count)" do
        result = described_class.call(30, application_id: app.id)
        expect(result[:entries].first[:error_type]).to eq("NoMethodError")
        expect(result[:entries].first[:unique_users]).to eq(3)
      end

      it "includes total occurrences alongside unique users" do
        result = described_class.call(30, application_id: app.id)
        nme = result[:entries].find { |e| e[:error_type] == "NoMethodError" }
        expect(nme[:total_occurrences]).to eq(4)
      end

      it "distinguishes between user impact and occurrence frequency" do
        result = described_class.call(30, application_id: app.id)
        # TypeError has 3 occurrences but only 1 unique user
        te = result[:entries].find { |e| e[:error_type] == "TypeError" }
        expect(te[:unique_users]).to eq(1)
        expect(te[:total_occurrences]).to eq(3)
      end

      it "returns summary stats" do
        result = described_class.call(30, application_id: app.id)
        expect(result[:summary][:total_error_types_with_users]).to eq(2)
        expect(result[:summary][:most_impactful]).to eq("NoMethodError")
      end

      it "includes severity and last_seen" do
        result = described_class.call(30, application_id: app.id)
        entry = result[:entries].first
        expect(entry).to have_key(:severity)
        expect(entry).to have_key(:last_seen)
        expect(entry).to have_key(:id)
      end
    end

    context "filters" do
      it "respects the days parameter" do
        create(:error_log, application: app, error_type: "OldError", user_id: 1, occurred_at: 40.days.ago)
        create(:error_log, application: app, error_type: "RecentError", user_id: 2, occurred_at: 5.days.ago)

        result = described_class.call(30, application_id: app.id)
        types = result[:entries].map { |e| e[:error_type] }
        expect(types).to include("RecentError")
        expect(types).not_to include("OldError")
      end

      it "filters by application_id" do
        other_app = create(:application, name: "other-app")
        create(:error_log, application: app, error_type: "AppError", user_id: 1, occurred_at: 5.days.ago)
        create(:error_log, application: other_app, error_type: "OtherError", user_id: 2, occurred_at: 5.days.ago)

        result = described_class.call(30, application_id: app.id)
        types = result[:entries].map { |e| e[:error_type] }
        expect(types).to include("AppError")
        expect(types).not_to include("OtherError")
      end
    end

    context "error handling" do
      it "rescues and returns safe defaults" do
        allow(RailsErrorDashboard::ErrorLog).to receive(:where).and_raise(StandardError, "boom")

        result = described_class.call(30)
        expect(result[:entries]).to be_empty
        expect(result[:summary][:total_error_types_with_users]).to eq(0)
      end
    end
  end

  # hardening-1-0-rc2/REQ-95. Each row's sample group was a query of its own,
  # for every error type with users, before the page was cut to size.
  describe "the sample group of every row, in one query" do
    around { |example| travel_to(Time.utc(2026, 11, 3, 17, 0, 0)) { example.run } }

    it "runs the same statements for 2 and for 5 error types with users" do
      seed = DashboardSeed.new.grow_to(2)
      small = QueryGrowth.measure { described_class.call(30) }
      seed.grow_to(5)
      large = QueryGrowth.measure { described_class.call(30) }

      expect(QueryGrowth.difference(small, large)).to eq([])
      expect(QueryGrowth.n_plus_one_report(large)).to eq([])
      expect(described_class.call(30)[:entries].size).to be >= 5
    end

    it "shows, for every row, the group the row's own query used to pick" do
      DashboardSeed.new.grow_to(4)
      scope = RailsErrorDashboard::ErrorLog.where.not(user_id: nil)

      entries = described_class.call(30)[:entries]

      expect(entries.size).to be > 4
      entries.each do |entry|
        sample = scope.where(error_type: entry[:error_type])
                      .order(Arel.sql("COALESCE(last_seen_at, occurred_at) DESC"), id: :desc).first
        expect(entry).to include(id: sample.id, message: sample.message.to_s.truncate(120), severity: sample.severity,
                                 last_seen: sample.last_seen_at || sample.occurred_at)
      end
    end

    it "takes the sample from groups that have a user, in the selected application" do
      with_user = create(:error_log, application: app, error_type: "CheckoutError", user_id: 7,
                                     message: "the one with a user", occurred_at: 3.days.ago)
      create(:error_occurrence, error_log: with_user, user_id: 7, occurred_at: 3.days.ago)
      create(:error_log, application: app, error_type: "CheckoutError", user_id: nil, occurred_at: 1.day.ago)
      create(:error_log, error_type: "CheckoutError", user_id: 9, occurred_at: 2.hours.ago)

      entry = described_class.call(30, application_id: app.id)[:entries].sole

      expect(entry).to include(error_type: "CheckoutError", id: with_user.id, message: "the one with a user")
    end
  end
end
