# frozen_string_literal: true

require 'rails_helper'

RSpec.describe RailsErrorDashboard::Services::BaselineCalculator do
  describe "#calculate_for_error_type" do
    let(:error_type) { "NoMethodError" }
    let(:platform) { "iOS" }

    before do
      # Create errors over the past weeks — each capture is a group row plus
      # the occurrence the calculator actually counts
      30.times do |i|
        log = create(:error_log, error_type: error_type, platform: platform, occurred_at: i.days.ago)
        create(:error_occurrence, error_log: log, occurred_at: i.days.ago)
      end
    end

    it "calculates hourly, daily, and weekly baselines" do
      result = described_class.calculate_for_error_type(error_type, platform)

      expect(result[:hourly]).to be_a(RailsErrorDashboard::ErrorBaseline)
      expect(result[:daily]).to be_a(RailsErrorDashboard::ErrorBaseline)
      expect(result[:weekly]).to be_a(RailsErrorDashboard::ErrorBaseline)
    end

    it "sets correct baseline_type for each" do
      result = described_class.calculate_for_error_type(error_type, platform)

      expect(result[:hourly].baseline_type).to eq("hourly")
      expect(result[:daily].baseline_type).to eq("daily")
      expect(result[:weekly].baseline_type).to eq("weekly")
    end

    it "calculates statistical metrics" do
      result = described_class.calculate_for_error_type(error_type, platform)
      baseline = result[:daily]

      expect(baseline.mean).to be_present
      expect(baseline.std_dev).to be_present
      expect(baseline.percentile_95).to be_present
      expect(baseline.percentile_99).to be_present
      expect(baseline.sample_size).to be > 0
    end
  end

  # hardening-1-0-rc2/REQ-73: events with no occurrence row, shed by storm
  # protection or left in buckets by occurrence_retention_days, count in the
  # baselines as occurrence rows do.
  describe "event-count buckets" do
    let(:platform) { "Web" }

    it "count a bucket's events in the hourly, daily and weekly baselines as occurrence rows" do
      rows = create(:error_log, error_type: "RowsError", platform: platform)
      shed = create(:error_log, error_type: "ShedError", platform: platform)
      [ 2.days.ago, 9.days.ago, 20.days.ago, 40.days.ago ].each do |time|
        at = time.beginning_of_hour + 5.minutes
        3.times { create(:error_occurrence, error_log: rows, occurred_at: at) }
        RailsErrorDashboard::EventCount.create!(error_log_id: shed.id, bucket_at: RailsErrorDashboard::EventCount.bucket_for(at), count: 3)
      end
      figures = %w[count mean std_dev percentile_95 percentile_99 sample_size]

      from_rows = described_class.calculate_for_error_type("RowsError", platform)
      from_buckets = described_class.calculate_for_error_type("ShedError", platform)

      %i[hourly daily weekly].each do |kind|
        expect(from_rows[kind]&.count).to be_positive, kind.to_s
        expect(from_buckets[kind]&.attributes&.slice(*figures)).to eq(from_rows[kind].attributes.slice(*figures)), kind.to_s
      end
    end
  end

  describe "sampling unit" do
    let(:error_type) { "ReviewBaselineError" }
    let(:platform) { "API" }

    it "treats each calendar hour as one sample, zero hours included" do
      log = create(:error_log, error_type: error_type, platform: platform, occurred_at: 1.day.ago)
      7.times do |i|
        create(:error_occurrence, error_log: log, occurred_at: (i + 1).days.ago.beginning_of_day + 12.hours)
      end

      hourly = described_class.new.send(:calculate_hourly_baseline, error_type, platform)

      expect(hourly.sample_size).to eq(4 * 7 * 24)   # every hour of the four-week lookback
      expect(hourly.count).to eq(7)
      expect(hourly.mean).to eq((7.0 / (4 * 7 * 24)).round(2))
    end

    it "treats each calendar day as one sample" do
      log = create(:error_log, error_type: error_type, platform: platform, occurred_at: 1.day.ago)
      7.times { |i| create(:error_occurrence, error_log: log, occurred_at: (i + 1).days.ago.noon) }

      daily = described_class.new.send(:calculate_daily_baseline, error_type, platform)

      expect(daily.sample_size).to eq(12 * 7)
      expect(daily.count).to eq(7)
    end

    it "buckets weeks on the same day Rails does, so a Sunday and a Monday event land in different weeks" do
      Time.use_zone("UTC") do
        log = create(:error_log, error_type: error_type, platform: platform, occurred_at: 1.day.ago)
        create(:error_occurrence, error_log: log, occurred_at: Time.zone.parse("2026-08-09 12:00")) # Sunday
        create(:error_occurrence, error_log: log, occurred_at: Time.zone.parse("2026-08-10 12:00")) # Monday
        start_at = Time.zone.parse("2026-08-03 00:00") # a Monday, as Rails' beginning_of_week gives
        end_at = Time.zone.parse("2026-08-17 00:00")

        counts = described_class.new.send(:bucket_counts, error_type, platform, :week, start_at, end_at)
        expect(counts).to eq([ 1, 1 ])
      end
    end

    it "scopes the counting relation to one application when asked" do
      quiet = create(:application, name: "Quiet baseline app")
      busy = create(:application, name: "Busy baseline app")
      log = create(:error_log, application: busy, error_type: error_type, platform: platform)
      3.times { create(:error_occurrence, error_log: log, occurred_at: Time.current) }

      expect(described_class.counting_relation(error_type, platform, application_id: quiet.id).count).to eq(0)
      expect(described_class.counting_relation(error_type, platform, application_id: busy.id).count).to eq(3)
      expect(described_class.counting_relation(error_type, platform).count).to eq(3)
    end

    it "counts occurrences, not group rows" do
      log = create(:error_log, error_type: error_type, platform: platform, occurred_at: 1.day.ago)
      3.times { create(:error_occurrence, error_log: log, occurred_at: 1.day.ago.noon) }

      daily = described_class.new.send(:calculate_daily_baseline, error_type, platform)
      expect(daily.count).to eq(3)
    end

    it "returns nil when there were no events in the lookback" do
      expect(described_class.new.send(:calculate_hourly_baseline, "NeverSeen", platform)).to be_nil
    end

    it "does not embed adapter-specific SQL" do
      source = File.read(RailsErrorDashboard::Engine.root.join("lib/rails_error_dashboard/services/baseline_calculator.rb"))
      expect(source).not_to include("strftime")
    end
  end

  describe "#calculate_all_baselines" do
    it "calculates baselines for all error type/platform combinations" do
      a = create(:error_log, error_type: "NoMethodError", platform: "iOS", occurred_at: 1.day.ago)
      b = create(:error_log, error_type: "ArgumentError", platform: "Android", occurred_at: 1.day.ago)
      create(:error_occurrence, error_log: a, occurred_at: 1.day.ago)
      create(:error_occurrence, error_log: b, occurred_at: 1.day.ago)

      result = described_class.calculate_all_baselines

      expect(result[:calculated]).to be > 0
    end
  end

  # hardening-1-0-rc2/REQ-98. Every (error type, platform) pair was worked out
  # on its own: two grouped queries, a catalog query and a lookup of the stored
  # row for each pair and each of the three periods. One round a period now.
  describe "worked out a period at a time" do
    let(:baselines) { RailsErrorDashboard::ErrorBaseline }
    let(:buckets) { RailsErrorDashboard::EventCount }
    let(:figures) { %w[count mean std_dev percentile_95 percentile_99 sample_size period_start period_end] }

    # Late in a week, late in a day, mid-hour: each lookback has whole
    # buckets behind it, and none of the events below is in the current one.
    around { |example| travel_to(Time.utc(2026, 11, 5, 17, 30, 0)) { example.run } }

    def group(error_type, platform)
      create(:error_log, error_type: error_type, platform: platform, occurred_at: 30.days.ago)
    end

    def occurrences(group, *times)
      times.each { |at| create(:error_occurrence, error_log: group, occurred_at: at) }
    end

    # What the pair's own calculation stored: every bucket of the lookback,
    # the quiet ones as zeros, occurrence rows and event-count buckets summed.
    def expected_figures(error_type, platform, period, period_start, period_end)
      options = { range: period_start...period_end, time_zone: Time.zone }
      options[:week_start] = Date.beginning_of_week if period == :week
      counts = described_class.counting_relation(error_type, platform)
                              .group_by_period(period, described_class.time_column, **options).count
      shed = described_class.bucket_relation(error_type, platform)
                            .group_by_period(period, described_class.bucket_column, **options).sum(:count)
      samples = counts.merge(shed) { |_bucket, rows, bucketed| rows + bucketed.to_i }.values
      described_class.calculate_statistics(samples).merge(count: samples.sum, sample_size: samples.size)
    end

    def seed_three_pairs
      # Occurrence rows only, on several days, with a busy hour.
      rows = group("RowsError", "iOS")
      occurrences(rows, 3.hours.ago, 3.hours.ago + 5.minutes, 2.days.ago, 9.days.ago, 9.days.ago + 1.hour, 40.days.ago)
      # Event-count buckets only: no occurrence row at all.
      shed = group("ShedError", "Web")
      [ [ 5.hours.ago, 4 ], [ 3.days.ago, 2 ], [ 20.days.ago, 7 ] ].each do |at, count|
        buckets.create!(error_log_id: shed.id, bucket_at: buckets.bucket_for(at), count: count)
      end
      # Both, in the same hour and in different weeks.
      both = group("BothError", "Android")
      occurrences(both, 26.hours.ago, 15.days.ago)
      buckets.create!(error_log_id: both.id, bucket_at: buckets.bucket_for(26.hours.ago), count: 3)
      # The same type on another platform is a pair of its own.
      occurrences(group("RowsError", "Android"), 4.days.ago)
      [ %w[RowsError iOS], %w[ShedError Web], %w[BothError Android], %w[RowsError Android] ]
    end

    %w[UTC Asia/Kolkata].each do |zone|
      it "stores for every pair what the pair's own calculation stored, in #{zone}" do
        Time.use_zone(zone) do
          pairs = seed_three_pairs
          periods = {
            "hourly" => [ :hour, 4.weeks.ago.beginning_of_hour, Time.current.beginning_of_hour ],
            "daily" => [ :day, 12.weeks.ago.beginning_of_day, Time.current.beginning_of_day ],
            "weekly" => [ :week, 1.year.ago.beginning_of_week, Time.current.beginning_of_week ]
          }

          expect(described_class.calculate_all_baselines).to eq(calculated: 12)

          pairs.each do |error_type, platform|
            periods.each do |kind, (period, period_start, period_end)|
              stored = baselines.find_by!(error_type: error_type, platform: platform, baseline_type: kind)
              expected = expected_figures(error_type, platform, period, period_start, period_end)

              expect(stored.attributes.slice(*figures).symbolize_keys).to eq(
                expected.merge(period_start: period_start, period_end: period_end)
              ), "#{error_type} on #{platform}, #{kind}"
              expect(stored.count).to be_positive
            end
          end
          expect(baselines.count).to eq(12)
        end
      end
    end

    it "gives a pair with no event in a lookback no baseline for it" do
      occurrences(group("OldError", "Web"), 40.days.ago)

      described_class.calculate_all_baselines

      expect(baselines.where(error_type: "OldError").pluck(:baseline_type)).to match_array(%w[daily weekly])
    end

    it "updates the baseline it finds for the same period, and adds none" do
      seed_three_pairs
      described_class.calculate_all_baselines
      before = baselines.order(:id).pluck(:id, :count)
      # In an earlier week, so the hourly, the daily and the weekly lookback each gain one event.
      occurrences(RailsErrorDashboard::ErrorLog.find_by!(error_type: "RowsError", platform: "iOS"), 9.days.ago + 2.hours)

      expect(described_class.calculate_all_baselines).to eq(calculated: 12)

      after = baselines.order(:id).pluck(:id, :count)
      expect(after.map(&:first)).to eq(before.map(&:first))
      expect(after.to_h.values.sum - before.to_h.values.sum).to eq(3)
    end

    # A row stored before platform was always set, or written directly: it
    # has events, and ErrorBaseline requires a platform. The run used to
    # raise on it and leave every pair after it without a baseline.
    it "gives a group with no platform no baseline, and carries on with the other pairs" do
      legacy = group("LegacyError", "Web")
      legacy.update_columns(platform: nil)
      # Nine days ago: in an earlier week, so each lookback holds the event.
      occurrences(legacy, 9.days.ago)
      occurrences(group("FineError", "Web"), 9.days.ago)

      expect { described_class.calculate_all_baselines }.not_to raise_error

      expect(baselines.where(error_type: "LegacyError")).to be_empty
      expect(baselines.where(error_type: "FineError").pluck(:baseline_type)).to match_array(%w[hourly daily weekly])
    end

    it "works one pair out without touching another's" do
      seed_three_pairs

      result = described_class.calculate_for_error_type("ShedError", "Web")

      expect(result.keys).to eq(%i[hourly daily weekly])
      expect(result.values).to all(be_a(baselines))
      expect(baselines.distinct.pluck(:error_type, :platform)).to eq([ %w[ShedError Web] ])
    end

    # hardening-1-0-rc2/REQ-109. One hash held every pair's buckets for a
    # period: at 1M occurrences and 3,000 pairs on PostgreSQL the job grew by
    # 1.1 GB. The calculation works through the error types a slice at a time.
    describe "a slice of error types at a time" do
      let(:slice) { 2 }

      # Every type on two platforms, each with events in five hours of its
      # own: four from occurrence rows, one from an event-count bucket.
      def types_with_events(names)
        names.each do |name|
          %w[iOS Web].each do |platform|
            pair = group(name, platform)
            occurrences(pair, 3.hours.ago, 2.days.ago, 9.days.ago, 16.days.ago)
            buckets.create!(error_log_id: pair.id, bucket_at: buckets.bucket_for(23.days.ago), count: 2)
          end
        end
      end

      # Runs the whole calculation; returns the most buckets one hash held.
      def most_buckets_held
        held = []
        calculator = described_class.new
        allow(calculator).to receive(:events_by_pair).and_wrap_original do |original, *args|
          original.call(*args).tap { |events| held << events.values.sum(&:size) }
        end
        calculator.calculate_all_baselines
        held.max
      end

      def stored_figures
        baselines.order(:error_type, :platform, :baseline_type)
                 .map { |baseline| baseline.attributes.slice("error_type", "platform", "baseline_type", *figures) }
      end

      it "holds one slice's buckets at most, however many pairs there are" do
        stub_const("#{described_class}::TYPES_PER_SLICE", slice)
        one_slice = slice * 2 * 5 # types, platforms, buckets with events

        types_with_events(%w[AlphaError BetaError])
        expect(most_buckets_held).to eq(one_slice)

        types_with_events(%w[GammaError DeltaError EpsilonError ZetaError EtaError])
        expect(most_buckets_held).to eq(one_slice)
      end

      it "stores for every pair what one pass over all of them stores" do
        types_with_events(%w[AlphaError BetaError GammaError DeltaError EpsilonError])
        seed_three_pairs

        stub_const("#{described_class}::TYPES_PER_SLICE", 1_000)
        expect(described_class.calculate_all_baselines).to eq(calculated: 42)
        in_one_pass = stored_figures
        baselines.delete_all

        stub_const("#{described_class}::TYPES_PER_SLICE", slice)
        expect(described_class.calculate_all_baselines).to eq(calculated: 42)
        expect(stored_figures).to eq(in_one_pass)
      end
    end
  end
end
