# frozen_string_literal: true

require "rails_helper"

# hardening-1-0-rc2/REQ-95. EventVolume answered one grouping at a time, so a
# caller that needed two (events by platform AND error type, by platform AND
# day) filtered the scope by the first and asked once per value: one round of
# up to four queries per platform. These breakdowns answer both at once.
#
# What they must return is already defined: exactly what the one-column
# primitives return for each platform's own scope. Every example compares
# against that, on a fixture where each platform holds all three kinds of
# event, so a term dropped or attributed to the wrong platform shows.
RSpec.describe RailsErrorDashboard::Queries::EventVolume, "grouped by more than one column" do
  let(:application) { create(:application) }
  let(:scope) { RailsErrorDashboard::ErrorLog.where(application_id: application.id) }
  let(:from) { 7.days.ago }

  # Pinned to midday so no event sits on the window's edge.
  around { |example| travel_to(Time.utc(2026, 11, 3, 17, 0, 0)) { example.run } }

  # Every platform gets, with counts that differ by platform:
  #   - occurrence rows, on two error types and two groups of one type
  #   - bucketed events (storm-shed), which have no occurrence row
  #   - an untracked remainder: a count on the group with no record per event
  #   - events of each kind from before the window, which must not be counted
  def seed_platform(platform, weight)
    spread = Array.new(8 + weight * 3) { |index| (index * (5.hours + 37.minutes)) + 10.minutes }

    tracked = create_group(platform, "TypeA", occurred_at: 6.days.ago)
    spread.each { |ago| create(:error_occurrence, error_log: tracked, occurred_at: Time.current - ago) }
    create(:error_occurrence, error_log: tracked, occurred_at: 9.days.ago)

    other_type = create_group(platform, "TypeB", occurred_at: 2.days.ago)
    spread.first(weight + 1).each { |ago| create(:error_occurrence, error_log: other_type, occurred_at: Time.current - ago) }

    shed = create_group(platform, "TypeB", occurred_at: 5.days.ago, occurrence_count: 3 * (weight + 2) + 7)
    spread.first(3).each { |ago| create_bucket(shed, Time.current - ago, weight + 2) }
    create_bucket(shed, 10.days.ago, 7)

    create_group(platform, "TypeC", occurred_at: 3.days.ago - weight.hours, occurrence_count: 4 + weight)
    create_group(platform, "TypeC", occurred_at: 12.days.ago, occurrence_count: 50)

    mixed = create_group(platform, "TypeA", occurred_at: 1.day.ago, occurrence_count: 2 + weight + 5)
    2.times { |index| create(:error_occurrence, error_log: mixed, occurred_at: (20 + index).hours.ago) }
    create_bucket(mixed, 19.hours.ago, weight)
  end

  def create_group(platform, error_type, occurred_at:, occurrence_count: 1)
    create(:error_log, application: application, platform: platform, error_type: error_type,
                       occurred_at: occurred_at, occurrence_count: occurrence_count)
  end

  def create_bucket(group, time, count)
    RailsErrorDashboard::EventCount.accumulate(error_log_id: group.id, bucket_at: time, count: count)
  end

  def seed_platforms(names)
    names.each_with_index { |platform, index| seed_platform(platform, index + 1) }
  end

  # What the one-column primitive gives for one platform's own scope.
  def per_platform(platforms)
    platforms.flat_map do |platform|
      yield(scope.where(platform: platform)).map { |key, events| [ [ platform, key ], events ] }
    end.to_h
  end

  describe "#by_group_attributes" do
    let(:platforms) { %w[iOS Android Web] }

    before { seed_platforms(platforms) }

    it "holds all three kinds of event on every platform, so the comparison below means something" do
      platforms.each do |platform|
        volume = described_class.new(scope.where(platform: platform), from)

        expect(volume.send(:occurrence_events)).to be_positive
        expect(volume.send(:bucketed_events)).to be_positive
        expect(volume.send(:untracked_events)).to be_positive
      end
    end

    it "gives, for platform and error type, what by_group_attribute gives for each platform's scope" do
      expected = per_platform(platforms) { |platform_scope| described_class.by_group_attribute(platform_scope, :error_type, from) }

      actual = described_class.by_group_attributes(scope, [ :platform, :error_type ], from)

      expect(actual).to eq(expected)
      expect(actual.keys.map(&:first).uniq).to match_array(platforms)
      expect(actual.fetch([ "iOS", "TypeA" ])).not_to eq(actual.fetch([ "Android", "TypeA" ]))
    end

    it "gives, for platform and group, what by_group_attribute gives for each platform's scope" do
      expected = per_platform(platforms) { |platform_scope| described_class.by_group_attribute(platform_scope, :id, from) }

      expect(described_class.by_group_attributes(scope, [ :platform, :id ], from)).to eq(expected)
    end

    it "sums to the window's total, as the one-column breakdown does" do
      total = described_class.in_window(scope, from)

      expect(described_class.by_group_attributes(scope, [ :platform, :error_type ], from).values.sum).to eq(total)
    end

    it "honours the window's upper bound" do
      to = 2.days.ago
      expected = per_platform(platforms) { |platform_scope| described_class.by_group_attribute(platform_scope, :error_type, from, to) }

      expect(described_class.by_group_attributes(scope, [ :platform, :error_type ], from, to)).to eq(expected)
    end

    it "leaves the one-column breakdown as it was" do
      one = described_class.by_group_attribute(scope, :platform, from)
      two = described_class.by_group_attributes(scope, [ :platform, :error_type ], from)

      platforms.each do |platform|
        expect(one.fetch(platform)).to eq(two.select { |(name, _type), _events| name == platform }.values.sum)
      end
    end
  end

  describe "#by_day_and_attribute" do
    let(:platforms) { %w[iOS Android Web] }

    before { seed_platforms(platforms) }

    # UTC; a half-hour offset, where a local day never starts on a stored hour;
    # and a zone whose clocks went back two days before the pinned "now"
    # (2026-11-01), so the window holds days of 24 and of 25 hours.
    %w[UTC Asia/Kolkata America/New_York].each do |zone|
      it "gives, per platform, what by_day gives for that platform's scope in #{zone}" do
        Time.use_zone(zone) do
          expected = platforms.to_h do |platform|
            [ platform, described_class.by_day(scope.where(platform: platform), from).select { |_day, events| events.positive? } ]
          end

          actual = described_class.new(scope, from).by_day_and_attribute(:platform)

          expect(actual.transform_values(&:to_h)).to eq(expected)
          expect(actual.fetch("iOS").keys).to all(be_a(Date))
          expect(actual.fetch("iOS").size).to be > 3
        end
      end
    end

    it "sums to the window's total" do
      total = described_class.in_window(scope, from)

      expect(described_class.new(scope, from).by_day_and_attribute(:platform).values.sum { |days| days.values.sum }).to eq(total)
    end
  end

  describe "the statements they run" do
    def measured(platform_count)
      seed_platforms(DashboardSeed::PLATFORMS.first(platform_count).last(platform_count - @seeded.to_i))
      @seeded = platform_count
      QueryGrowth.measure { yield described_class.new(scope, from) }
    end

    it "are the same for 2 platforms and for 6, for platform and error type" do
      small = measured(2) { |volume| volume.by_group_attributes(:platform, :error_type) }
      large = measured(6) { |volume| volume.by_group_attributes(:platform, :error_type) }

      expect(QueryGrowth.difference(small, large)).to eq([])
      expect(large.count).to be_between(1, 5)
    end

    it "are the same for 2 platforms and for 6, for day and platform" do
      small = measured(2) { |volume| volume.by_day_and_attribute(:platform) }
      large = measured(6) { |volume| volume.by_day_and_attribute(:platform) }

      expect(QueryGrowth.difference(small, large)).to eq([])
      expect(large.count).to be_between(1, 5)
    end

    it "ask the catalog about the bucket table once for one EventVolume, whatever it is asked" do
      seed_platforms(%w[iOS Android])

      run = QueryGrowth.measure do
        volume = described_class.new(scope, from)
        volume.by_group_attributes(:platform, :error_type)
        volume.by_day_and_attribute(:platform)
        volume.by_group_attribute(:platform)
        volume.count
      end

      expect(run.catalog_count).to be <= 1
    end
  end
end
