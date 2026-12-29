# frozen_string_literal: true

require "rails_helper"

# hardening-1-0-rc2/REQ-113. The third term of a window's volume is the part of
# a group's own count that no occurrence row and no bucket accounts for. Most
# groups have none, and the database is where that is decided: the statement
# used to return every group in the window and Ruby threw nearly all of them
# away, 11 to 40 MB a call at 50,000 groups.
#
# The expected values are written out, not taken from another EventVolume call,
# so a group wrongly dropped or wrongly kept shows as a wrong number.
RSpec.describe RailsErrorDashboard::Queries::EventVolume, "untracked groups" do
  let(:application) { create(:application) }
  let(:scope) { RailsErrorDashboard::ErrorLog.where(application_id: application.id) }
  let(:from) { 7.days.ago }
  let(:volume) { described_class.new(scope, from) }

  # Midday, so no event sits on the edge of a day or of the window.
  around { |example| travel_to(Time.utc(2026, 11, 3, 12, 0, 0)) { example.run } }

  def group(type, platform, count, at)
    create(:error_log, application: application, error_type: type, platform: platform,
                       occurrence_count: count, occurred_at: at)
  end

  def occurrence(group, at)
    create(:error_occurrence, error_log: group, occurred_at: at)
  end

  def bucket(group, at, count)
    RailsErrorDashboard::EventCount.accumulate(error_log_id: group.id, bucket_at: at, count: count)
  end

  describe "the answers" do
    let(:nov1) { Time.utc(2026, 11, 1, 9, 5) }
    let(:nov2) { Time.utc(2026, 11, 2, 14, 5) }

    before do
      by_rows = group("ByRows", "Web", 3, nov1)
      2.times { occurrence(by_rows, nov1) }
      occurrence(by_rows, nov2)

      by_buckets = group("ByBuckets", "Web", 5, nov1)
      bucket(by_buckets, nov2, 5)

      by_both = group("ByBoth", "iOS", 4, nov1)
      occurrence(by_both, nov1)
      bucket(by_both, nov2, 3)

      # 10 events, of which 2 rows and 3 bucketed: 5 are untracked.
      partly = group("Partly", "iOS", 10, nov1)
      2.times { occurrence(partly, nov2) }
      bucket(partly, nov2, 3)

      group("Untracked", "Web", 4, nov2)

      # More rows than the group's count: no remainder, and never a negative one.
      over = group("Over", "Web", 1, nov1)
      2.times { occurrence(over, nov2) }

      # One of its two events is older than the window. It is still tracked, so
      # it must not come back as a remainder.
      older = group("OlderEvent", "iOS", 2, nov1)
      occurrence(older, nov1)
      occurrence(older, 9.days.ago)

      # Untracked, but first seen before the window.
      group("BeforeWindow", "Web", 50, 12.days.ago)
    end

    # What each window method must return, from the untracked terms and the
    # tracked ones that remain when a table is missing.
    shared_examples "the window's answers" do |by_type:, by_platform:, by_day:, by_hour:, by_platform_and_day:|
      it "count the window's events (hardening-1-0-rc2/REQ-113)" do
        expect(volume.count).to eq(by_type.values.sum)
        expect(described_class.in_window(scope, from)).to eq(by_type.values.sum)
      end

      it "give each day its events (hardening-1-0-rc2/REQ-113)" do
        expect(volume.by_day).to eq(by_day)
      end

      it "give each hour of the day its events (hardening-1-0-rc2/REQ-113)" do
        expect(volume.by_hour_of_day).to eq((0..23).to_h { |hour| [ hour, by_hour.fetch(hour, 0) ] })
      end

      it "give each value of a column its events (hardening-1-0-rc2/REQ-113)" do
        expect(volume.by_group_attribute(:error_type)).to eq(by_type)
        expect(volume.by_group_attribute(:platform)).to eq(by_platform)
      end

      it "give each pair of values its events (hardening-1-0-rc2/REQ-113)" do
        platforms = { "ByRows" => "Web", "ByBuckets" => "Web", "ByBoth" => "iOS", "Partly" => "iOS",
                      "Untracked" => "Web", "Over" => "Web", "OlderEvent" => "iOS" }

        expect(volume.by_group_attributes(:platform, :error_type))
          .to eq(by_type.to_h { |type, events| [ [ platforms.fetch(type), type ], events ] })
      end

      it "give each value its events by day (hardening-1-0-rc2/REQ-113)" do
        expect(volume.by_day_and_attribute(:platform)).to eq(by_platform_and_day)
      end
    end

    first = Date.new(2026, 11, 1)
    second = Date.new(2026, 11, 2)

    context "with both tables" do
      include_examples "the window's answers",
        by_type: { "ByRows" => 3, "ByBuckets" => 5, "ByBoth" => 4, "Partly" => 10, "Untracked" => 4, "Over" => 2,
                   "OlderEvent" => 1 },
        by_platform: { "Web" => 14, "iOS" => 15 },
        by_day: { first => 9, second => 20 },
        by_hour: { 9 => 9, 14 => 20 },
        by_platform_and_day: { "Web" => { first => 2, second => 12 }, "iOS" => { first => 7, second => 8 } }

      it "leave the remainder to the groups that have one (hardening-1-0-rc2/REQ-113)" do
        partly, untracked = %w[Partly Untracked].map { |type| scope.find_by!(error_type: type).id }

        expect(volume.send(:untracked_groups)).to contain_exactly([ partly, 5, nov1 ], [ untracked, 4, nov2 ])
      end

      it "honour the window's upper bound (hardening-1-0-rc2/REQ-113)" do
        expect(described_class.in_window(scope, from, Time.utc(2026, 11, 2))).to eq(9)
      end
    end

    # The bucketed events are now nowhere but in the group's own count.
    context "without the bucket table" do
      before { allow(RailsErrorDashboard::EventCount).to receive(:table_exists?).and_return(false) }

      include_examples "the window's answers",
        by_type: { "ByRows" => 3, "ByBuckets" => 5, "ByBoth" => 4, "Partly" => 10, "Untracked" => 4, "Over" => 2,
                   "OlderEvent" => 1 },
        by_platform: { "Web" => 14, "iOS" => 15 },
        by_day: { first => 20, second => 9 },
        by_hour: { 9 => 20, 14 => 9 },
        by_platform_and_day: { "Web" => { first => 7, second => 7 }, "iOS" => { first => 13, second => 2 } }
    end

    context "without the occurrence table" do
      before { allow(RailsErrorDashboard::ErrorOccurrence).to receive(:table_exists?).and_return(false) }

      include_examples "the window's answers",
        by_type: { "ByRows" => 3, "ByBuckets" => 5, "ByBoth" => 4, "Partly" => 10, "Untracked" => 4, "Over" => 1,
                   "OlderEvent" => 2 },
        by_platform: { "Web" => 13, "iOS" => 16 },
        by_day: { first => 14, second => 15 },
        by_hour: { 9 => 14, 14 => 15 },
        by_platform_and_day: { "Web" => { first => 4, second => 9 }, "iOS" => { first => 10, second => 6 } }
    end

    context "without either table" do
      before do
        allow(RailsErrorDashboard::EventCount).to receive(:table_exists?).and_return(false)
        allow(RailsErrorDashboard::ErrorOccurrence).to receive(:table_exists?).and_return(false)
      end

      include_examples "the window's answers",
        by_type: { "ByRows" => 3, "ByBuckets" => 5, "ByBoth" => 4, "Partly" => 10, "Untracked" => 4, "Over" => 1,
                   "OlderEvent" => 2 },
        by_platform: { "Web" => 13, "iOS" => 16 },
        by_day: { first => 25, second => 4 },
        by_hour: { 9 => 25, 14 => 4 },
        by_platform_and_day: { "Web" => { first => 9, second => 4 }, "iOS" => { first => 16 } }
    end
  end

  describe "the rows the database returns" do
    # The size of every result the block's own thread got for a statement that
    # reads a group's count.
    def rows_returned
      connection = RailsErrorDashboard::ErrorLog.connection
      measuring = Thread.current
      sizes = []
      allow(connection).to receive(:select_all).and_wrap_original do |original, *args, **options, &block|
        original.call(*args, **options, &block).tap do |result|
          sizes << result.length if Thread.current.equal?(measuring) && args.first.to_s.include?("occurrence_count")
        end
      end
      yield
      sizes
    ensure
      allow(connection).to receive(:select_all).and_call_original
    end

    def add_tracked(number)
      number.times do |index|
        by_rows = group("Rows#{index}", "Web", 1, 2.days.ago)
        occurrence(by_rows, 2.days.ago)
        bucket(group("Buckets#{index}", "Web", 6, 2.days.ago), 1.day.ago, 6)
      end
    end

    window_methods = {
      "count" => ->(volume) { volume.count },
      "by_day" => ->(volume) { volume.by_day },
      "by_hour_of_day" => ->(volume) { volume.by_hour_of_day },
      "by_group_attribute" => ->(volume) { volume.by_group_attribute(:platform) },
      "by_group_attributes" => ->(volume) { volume.by_group_attributes(:platform, :error_type) },
      "by_day_and_attribute" => ->(volume) { volume.by_day_and_attribute(:platform) }
    }

    window_methods.each do |name, call|
      it "are the untracked groups alone for #{name}, with 10 tracked groups or 100 (hardening-1-0-rc2/REQ-113)" do
        3.times { |index| group("Untracked#{index}", "iOS", 4, 2.days.ago) }

        add_tracked(5)
        few = rows_returned { call.call(described_class.new(scope, from)) }
        add_tracked(45)
        many = rows_returned { call.call(described_class.new(scope, from)) }

        expect(few: few, many: many).to eq(few: [ 3 ], many: [ 3 ])
      end
    end
  end

  # The occurrence rows are read once for each group. A database that merges the
  # filter into the inner SELECT reads them once to filter and again to return
  # the row, so its plan names the table twice.
  it "is planned with one read of a group's occurrence rows (hardening-1-0-rc2/REQ-113)" do
    group("Untracked", "Web", 4, 2.days.ago)
    statements = []
    recorder = ->(*, payload) { statements << payload[:sql] if payload[:sql].include?("AS tracked") }
    ActiveSupport::Notifications.subscribed(recorder, "sql.active_record") { volume.count }
    expect(statements.size).to eq(1)

    connection = RailsErrorDashboard::ErrorLog.connection
    explain = connection.adapter_name.match?(/sqlite/i) ? "EXPLAIN QUERY PLAN" : "EXPLAIN"
    plan = connection.select_rows("#{explain} #{statements.first}").flat_map { |row| row.join(" ").lines }

    # `o` is the table's alias in the statement; PostgreSQL calls a second read o_1.
    expect(plan.grep(/\bo(_\d+)?\b/).size).to eq(1), plan.join("\n")
  end
end
