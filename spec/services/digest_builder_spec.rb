# frozen_string_literal: true

require "rails_helper"

RSpec.describe RailsErrorDashboard::Services::DigestBuilder do
  let!(:app) { create(:application) }

  describe ".call" do
    it "returns expected keys" do
      result = described_class.call
      expect(result).to have_key(:period)
      expect(result).to have_key(:period_label)
      expect(result).to have_key(:generated_at)
      expect(result).to have_key(:stats)
      expect(result).to have_key(:top_errors)
      expect(result).to have_key(:critical_unresolved)
      expect(result).to have_key(:comparison)
    end

    it "returns empty stats when no errors exist" do
      result = described_class.call
      expect(result[:stats][:new_errors]).to eq(0)
      expect(result[:top_errors]).to be_empty
      expect(result[:critical_unresolved]).to be_empty
    end

    # "New" means first seen in the period. It used to mean occurrence_count
    # <= 1, so a brand-new error that fired twice vanished from the headline
    # and the subject line ("0 new errors") on exactly the day it appeared.
    context "with a new error that fired more than once" do
      before do
        create(:error_log, application: app, error_type: "NoMethodError",
          occurred_at: 6.hours.ago, occurrence_count: 3)
      end

      it "counts it as one new error" do
        expect(described_class.call(period: :daily)[:stats][:new_errors]).to eq(1)
      end
    end

    context "with error data" do
      before do
        # NoMethodError is classified as :high by SeverityClassifier
        create(:error_log, application: app, error_type: "NoMethodError",
          occurred_at: 12.hours.ago, occurrence_count: 1)
        create(:error_log, application: app, error_type: "NoMethodError",
          occurred_at: 6.hours.ago, occurrence_count: 5)
        # TypeError is classified as :high by SeverityClassifier
        create(:error_log, application: app, error_type: "TypeError",
          occurred_at: 3.hours.ago, occurrence_count: 1)
        create(:error_log, :resolved, application: app, error_type: "RuntimeError",
          occurred_at: 2.hours.ago, occurrence_count: 1)
      end

      it "counts every group first seen in the period as new, however often it fired" do
        result = described_class.call(period: :daily)
        # All four groups are first seen in the last 24 hours, including the
        # NoMethodError that fired 5 times and the one already resolved.
        expect(result[:stats][:new_errors]).to eq(4)
      end

      it "sums total occurrences" do
        result = described_class.call(period: :daily)
        expect(result[:stats][:total_occurrences]).to eq(8)
      end

      it "counts resolved and unresolved" do
        result = described_class.call(period: :daily)
        expect(result[:stats][:resolved]).to eq(1)
        expect(result[:stats][:unresolved]).to eq(3)
      end

      it "counts critical and high severity errors" do
        result = described_class.call(period: :daily)
        # NoMethodError (2) + TypeError (1) are HIGH severity
        expect(result[:stats][:critical_high]).to eq(3)
      end

      it "calculates resolution rate" do
        result = described_class.call(period: :daily)
        expect(result[:stats][:resolution_rate]).to eq(25.0) # 1 resolved out of 4
      end

      it "returns top unresolved errors by count" do
        result = described_class.call(period: :daily)
        expect(result[:top_errors]).not_to be_empty
        expect(result[:top_errors].first[:error_type]).to eq("NoMethodError")
      end

      it "returns critical/high unresolved errors" do
        result = described_class.call(period: :daily)
        expect(result[:critical_unresolved]).not_to be_empty
        types = result[:critical_unresolved].map { |e| e[:severity] }
        expect(types).to all(be_in([ :critical, :high ]))
      end
    end

    context "period filtering" do
      it "defaults to daily" do
        result = described_class.call
        expect(result[:period]).to eq(:daily)
        expect(result[:period_label]).to eq("Last 24 hours")
      end

      it "supports weekly period" do
        result = described_class.call(period: :weekly)
        expect(result[:period]).to eq(:weekly)
        expect(result[:period_label]).to eq("Last 7 days")
      end

      it "falls back to daily for unknown period" do
        result = described_class.call(period: :monthly)
        expect(result[:period]).to eq(:daily)
      end

      it "excludes errors outside the time window" do
        create(:error_log, application: app, occurred_at: 3.days.ago, occurrence_count: 1)
        create(:error_log, application: app, occurred_at: 6.hours.ago, occurrence_count: 1)

        result = described_class.call(period: :daily)
        expect(result[:stats][:new_errors]).to eq(1)
      end
    end

    context "application filter" do
      it "filters by application_id" do
        other_app = create(:application, name: "other-app")
        create(:error_log, application: app, occurred_at: 6.hours.ago, occurrence_count: 1)
        create(:error_log, application: other_app, occurred_at: 6.hours.ago, occurrence_count: 1)

        result = described_class.call(application_id: app.id)
        expect(result[:stats][:new_errors]).to eq(1)
      end
    end

    context "comparison" do
      it "calculates delta from previous period" do
        # Previous period (1-2 days ago): 2 errors
        create(:error_log, application: app, occurred_at: 36.hours.ago)
        create(:error_log, application: app, occurred_at: 30.hours.ago)

        # Current period (last 24h): 3 errors
        3.times { create(:error_log, application: app, occurred_at: 6.hours.ago) }

        result = described_class.call(period: :daily)
        expect(result[:comparison][:current_count]).to eq(3)
        expect(result[:comparison][:previous_count]).to eq(2)
        expect(result[:comparison][:error_delta]).to eq(1)
        expect(result[:comparison][:error_delta_percentage]).to eq(50.0)
      end
    end

    context "error handling" do
      it "rescues and returns safe defaults" do
        allow(RailsErrorDashboard::ErrorLog).to receive(:where).and_raise(StandardError, "boom")

        result = described_class.call
        expect(result[:stats][:new_errors]).to eq(0)
        expect(result[:top_errors]).to be_empty
      end
    end
  end

  # hardening-1-0-rc2/REQ-98. The digest asked for each top type's sample
  # group in a query of its own, and counted the current period twice.
  describe "the statements it runs" do
    around { |example| travel_to(Time.utc(2026, 11, 3, 17, 0, 0)) { example.run } }

    it "are the same for 2 and for 5 error types" do
      seed = DashboardSeed.new.grow_to(2)
      small = QueryGrowth.measure { described_class.call(period: :weekly) }
      seed.grow_to(5)
      large = QueryGrowth.measure { described_class.call(period: :weekly) }

      expect(QueryGrowth.difference(small, large)).to eq([])
      expect(QueryGrowth.n_plus_one_report(large)).to eq([])
      expect(described_class.call(period: :weekly)[:top_errors].size).to eq(5)
    end

    it "show, for each top error, the group its own query used to pick" do
      DashboardSeed.new.grow_to(4)
      # A resolved group of a top type, seen after every unresolved one: not the sample.
      create(:error_log, :resolved, error_type: "SeedError0", occurred_at: 1.minute.ago)
      unresolved = RailsErrorDashboard::ErrorLog.where(resolved: false)

      top = described_class.call(period: :weekly)[:top_errors]

      expect(top.size).to eq(5)
      top.each do |error|
        sample = unresolved.where(error_type: error[:error_type])
                           .order(Arel.sql("COALESCE(last_seen_at, occurred_at) DESC"), id: :desc).first
        expect(error).to include(id: sample.id, message: sample.message.to_s.truncate(100))
      end
    end

    it "count the current period's events once, and the previous period's once" do
      DashboardSeed.new.grow_to(2)
      volume = RailsErrorDashboard::Queries::EventVolume
      allow(volume).to receive(:in_window).and_call_original

      digest = described_class.call(period: :weekly)

      expect(volume).to have_received(:in_window).twice
      expect(digest[:stats][:total_occurrences]).to eq(digest[:comparison][:current_count])
      expect(digest[:stats][:total_occurrences]).to be_positive
    end
  end
end
