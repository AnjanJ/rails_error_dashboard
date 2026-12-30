# frozen_string_literal: true

require 'rails_helper'

RSpec.describe RailsErrorDashboard::CascadePattern, type: :model do
  describe "associations" do
    it "belongs to parent_error" do
      pattern = build(:cascade_pattern)
      expect(pattern).to respond_to(:parent_error)
      expect(pattern.parent_error).to be_a(RailsErrorDashboard::ErrorLog)
    end

    it "belongs to child_error" do
      pattern = build(:cascade_pattern)
      expect(pattern).to respond_to(:child_error)
      expect(pattern.child_error).to be_a(RailsErrorDashboard::ErrorLog)
    end
  end

  describe "validations" do
    it "validates presence of parent_error_id" do
      pattern = build(:cascade_pattern)
      pattern.parent_error_id = nil
      expect(pattern).not_to be_valid
      expect(pattern.errors[:parent_error_id]).to include("can't be blank")
    end

    it "validates presence of child_error_id" do
      pattern = build(:cascade_pattern)
      pattern.child_error_id = nil
      expect(pattern).not_to be_valid
      expect(pattern.errors[:child_error_id]).to include("can't be blank")
    end

    it "validates presence of frequency" do
      pattern = build(:cascade_pattern)
      pattern.frequency = nil
      expect(pattern).not_to be_valid
      expect(pattern.errors[:frequency]).to include("can't be blank")
    end

    it "validates frequency is greater than 0" do
      pattern = build(:cascade_pattern)
      pattern.frequency = 0
      expect(pattern).not_to be_valid
      expect(pattern.errors[:frequency]).to include("must be greater than 0")
    end

    it "validates parent and child must be different" do
      parent = create(:error_log)
      pattern = build(:cascade_pattern, parent_error: parent, child_error: parent)
      expect(pattern).not_to be_valid
      expect(pattern.errors[:child_error_id]).to include("cannot be the same as parent error")
    end
  end

  describe "scopes" do
    let!(:high_confidence_pattern) { create(:cascade_pattern, cascade_probability: 0.8, frequency: 5, last_detected_at: 1.day.ago) }
    let!(:low_confidence_pattern) { create(:cascade_pattern, cascade_probability: 0.5, frequency: 2, last_detected_at: 2.days.ago) }
    let!(:recent_pattern) { create(:cascade_pattern, last_detected_at: 1.hour.ago) }
    let!(:old_pattern) { create(:cascade_pattern, last_detected_at: 1.week.ago) }

    describe ".high_confidence" do
      it "returns patterns with cascade_probability >= 0.7" do
        results = described_class.high_confidence
        expect(results).to include(high_confidence_pattern)
        expect(results).not_to include(low_confidence_pattern)
      end
    end

    describe ".frequent" do
      it "returns patterns with frequency >= min_frequency" do
        results = described_class.frequent(3)
        expect(results).to include(high_confidence_pattern)
        expect(results).not_to include(low_confidence_pattern)
      end

      it "defaults to frequency >= 3" do
        results = described_class.frequent
        expect(results).to include(high_confidence_pattern)
        expect(results).not_to include(low_confidence_pattern)
      end
    end

    describe ".recent" do
      it "orders by last_detected_at desc" do
        results = described_class.recent
        expect(results.first).to eq(recent_pattern)
      end
    end

    describe ".by_parent" do
      it "returns patterns for a specific parent error" do
        results = described_class.by_parent(high_confidence_pattern.parent_error_id)
        expect(results).to include(high_confidence_pattern)
        expect(results).not_to include(low_confidence_pattern)
      end
    end

    describe ".by_child" do
      it "returns patterns for a specific child error" do
        results = described_class.by_child(high_confidence_pattern.child_error_id)
        expect(results).to include(high_confidence_pattern)
        expect(results).not_to include(low_confidence_pattern)
      end
    end
  end

  # hardening-1-0-rc2/REQ-124
  describe ".counted" do
    it "leaves out the patterns rc.2 wrote (hardening-1-0-rc2/REQ-124)" do
      counted = create(:cascade_pattern)
      create(:cascade_pattern, counted_until: nil)

      expect(described_class.counted).to eq([ counted ])
    end
  end

  describe ".counts_parents?" do
    it "is true once both columns are there, and false while either is missing (hardening-1-0-rc2/REQ-124)" do
      expect(described_class.counts_parents?).to be(true)

      %w[parent_occurrences counted_until].each do |missing|
        stub_column_names(described_class, without: [ missing ])
        expect(described_class.counts_parents?).to be(false)
      end
    end
  end

  describe "#strong_cascade?" do
    it "returns true for high probability and high frequency" do
      pattern = build(:cascade_pattern, cascade_probability: 0.8, frequency: 5)
      expect(pattern.strong_cascade?).to be true
    end

    it "returns false if probability is below 0.7" do
      pattern = build(:cascade_pattern, cascade_probability: 0.6, frequency: 5)
      expect(pattern.strong_cascade?).to be false
    end

    it "returns false if frequency is below 3" do
      pattern = build(:cascade_pattern, cascade_probability: 0.8, frequency: 2)
      expect(pattern.strong_cascade?).to be false
    end

    it "returns false if probability is nil" do
      pattern = build(:cascade_pattern, cascade_probability: nil, frequency: 5)
      expect(pattern.strong_cascade?).to be false
    end

    it "returns true at exactly 0.7 probability and 3 frequency" do
      pattern = build(:cascade_pattern, cascade_probability: 0.7, frequency: 3)
      expect(pattern.strong_cascade?).to be true
    end
  end

  # hardening-1-0-rc2/T103. What makes a cascade strong is set once, in
  # CascadeDetector, and the model reads it there: its two copies of 0.7 and 3
  # had left the detector's constants read by nothing.
  describe "the thresholds it reads from CascadeDetector" do
    before do
      stub_const("RailsErrorDashboard::Services::CascadeDetector::MIN_CASCADE_PROBABILITY", 0.5)
      stub_const("RailsErrorDashboard::Services::CascadeDetector::MIN_CASCADE_FREQUENCY", 2)
    end

    it "counts a pattern as high confidence from the detector's probability" do
      pattern = create(:cascade_pattern, cascade_probability: 0.6)

      expect(described_class.high_confidence).to include(pattern)
    end

    it "counts a pattern as strong from the detector's probability and frequency" do
      expect(build(:cascade_pattern, cascade_probability: 0.6, frequency: 2).strong_cascade?).to be true
      expect(build(:cascade_pattern, cascade_probability: 0.4, frequency: 2).strong_cascade?).to be false
    end
  end
end
