# frozen_string_literal: true

require "rails_helper"

# hardening-1-0-rc2/REQ-95. The cyclical patterns read the timestamps of each
# of the five top error types in a query of its own.
RSpec.describe RailsErrorDashboard::Queries::RecurringIssues do
  let(:detector) { RailsErrorDashboard::Services::PatternDetector }

  around { |example| travel_to(Time.utc(2026, 11, 3, 17, 0, 0)) { example.run } }

  def groups(error_type, times)
    times.each { |at| create(:error_log, error_type: error_type, occurred_at: at) }
  end

  describe "cyclical patterns" do
    it "gives each of the five top types the pattern of its own groups, and leaves out a weak one" do
      # Every group of a type at the same hour of the day: as strong as a pattern gets.
      at_two = Array.new(8) { |day| Time.utc(2026, 10, 20 + day, 14, 0, 0) }
      at_nine = Array.new(7) { |day| Time.utc(2026, 10, 20 + day, 9, 0, 0) }
      # One group in every hour of the day: no hour stands out, so no pattern.
      spread = Array.new(24) { |hour| Time.utc(2026, 10, 21, hour, 30, 0) }
      groups("AfternoonError", at_two)
      groups("MorningError", at_nine)
      groups("SpreadError", spread)
      # Seven types in all. The five with the most groups are read; the last
      # two, with one group each, are not.
      fourth = Array.new(3) { |day| Time.utc(2026, 10, 25 + day, 3, 0, 0) }
      fifth = Array.new(2) { |day| Time.utc(2026, 10, 25 + day, 4, 0, 0) }
      groups("FourthError", fourth)
      groups("FifthError", fifth)
      groups("SixthError", [ Time.utc(2026, 10, 25, 5, 0, 0) ])
      groups("SeventhError", [ Time.utc(2026, 10, 25, 6, 0, 0) ])

      patterns = described_class.call(30)[:cyclical_patterns]

      expect(detector.analyze_cyclical_pattern(timestamps: spread, days: 30)[:pattern_strength]).to be <= 0.6
      expect(patterns).to eq(
        "AfternoonError" => detector.analyze_cyclical_pattern(timestamps: at_two, days: 30),
        "MorningError" => detector.analyze_cyclical_pattern(timestamps: at_nine, days: 30),
        "FourthError" => detector.analyze_cyclical_pattern(timestamps: fourth, days: 30),
        "FifthError" => detector.analyze_cyclical_pattern(timestamps: fifth, days: 30)
      )
    end

    it "keeps the application filter" do
      mine = create(:application)
      at_two = Array.new(8) { |day| Time.utc(2026, 10, 20 + day, 14, 0, 0) }
      at_two.each { |at| create(:error_log, application: mine, error_type: "AfternoonError", occurred_at: at) }
      groups("AfternoonError", Array.new(8) { |day| Time.utc(2026, 10, 20 + day, 2, 30, 0) })

      patterns = described_class.call(30, application_id: mine.id)[:cyclical_patterns]

      expect(patterns).to eq("AfternoonError" => detector.analyze_cyclical_pattern(timestamps: at_two, days: 30))
    end
  end

  it "runs the same statements for 2 and for 5 error types" do
    seed = DashboardSeed.new.grow_to(2)
    small = QueryGrowth.measure { described_class.call(30) }
    seed.grow_to(5)
    large = QueryGrowth.measure { described_class.call(30) }

    expect(QueryGrowth.difference(small, large)).to eq([])
    expect(QueryGrowth.n_plus_one_report(large)).to eq([])
    expect(large.count).to be_positive
  end
end
