# frozen_string_literal: true

require "rails_helper"

RSpec.describe RailsErrorDashboard::Commands::UpsertCascadePattern do
  let(:patterns) { RailsErrorDashboard::CascadePattern }
  let(:parent_error) { create(:error_log, error_type: "DatabaseError") }
  let(:child_error) { create(:error_log, error_type: "NoMethodError") }
  let(:now) { Time.utc(2026, 12, 1, 12) }
  let(:counted_until) { now - 5.minutes }

  before { travel_to(now) }

  def tally(parent: parent_error, child: child_error, **changes)
    { parent_error_id: parent.id, child_error_id: child.id, frequency: 5, parent_occurrences: 10,
      total_delay_seconds: 150.0, counted_from: nil, **changes }
  end

  def store(*tallies)
    described_class.call(tallies, counted_until: counted_until)
  end

  describe ".call" do
    context "when pattern does not exist" do
      it "creates one with the run's counts, their share and how far they go (hardening-1-0-rc2/REQ-124)" do
        expect(store(tally)).to eq(created: 1, updated: 0)

        expect(patterns.sole).to have_attributes(
          parent_error_id: parent_error.id, child_error_id: child_error.id, frequency: 5, parent_occurrences: 10,
          cascade_probability: 0.5, avg_delay_seconds: 30.0, last_detected_at: now, counted_until: counted_until
        )
        expect(patterns.sole.created_at).to be_present
      end

      it "stores the share unrounded, so that 0.4998 isn't shown as half (hardening-1-0-rc2/REQ-124)" do
        store(tally(frequency: 1249, parent_occurrences: 2499))

        expect(patterns.sole.cascade_probability).to be < 0.5
        expect(patterns.sole.cascade_probability).to be_within(0.000001).of(1249 / 2499.0)
      end

      it "stores nothing when either error has been deleted (hardening-1-0-rc2/REQ-110)" do
        gone = create(:error_log, error_type: "GoneError")
        tallies = [ tally(parent: gone), tally(child: gone), tally ]
        gone.destroy!

        expect(store(*tallies)).to eq(created: 1, updated: 0)
        expect(patterns.pluck(:parent_error_id, :child_error_id)).to eq([ [ parent_error.id, child_error.id ] ])
      end
    end

    context "when pattern already exists" do
      let(:read_until) { now - 1.hour }
      let!(:existing_pattern) do
        create(:cascade_pattern, parent_error: parent_error, child_error: child_error, frequency: 3, parent_occurrences: 4,
                                 avg_delay_seconds: 25.0, cascade_probability: 0.75, last_detected_at: now - 1.hour,
                                 counted_until: read_until, created_at: now - 2.days, updated_at: now - 1.hour)
      end

      it "adds the run's counts to it, in one row (hardening-1-0-rc2/REQ-124)" do
        expect(store(tally(counted_from: read_until))).to eq(created: 0, updated: 1)

        # 3 times 25 seconds and 150 more, over 8; 8 of 14.
        expect(patterns.sole).to have_attributes(id: existing_pattern.id, frequency: 8, parent_occurrences: 14,
                                                 avg_delay_seconds: 28.125, last_detected_at: now, counted_until: counted_until,
                                                 created_at: now - 2.days)
        expect(patterns.sole.cascade_probability).to be_within(0.000001).of(8 / 14.0)
        expect(patterns.sole.updated_at).to be > now - 1.hour
      end

      it "adds the parent's occurrences alone when the child followed none, and keeps when it last did (hardening-1-0-rc2/REQ-124)" do
        store(tally(frequency: 0, parent_occurrences: 2, total_delay_seconds: 0.0, counted_from: read_until))

        expect(patterns.sole).to have_attributes(frequency: 3, parent_occurrences: 6, cascade_probability: 0.5,
                                                 avg_delay_seconds: 25.0, last_detected_at: now - 1.hour, counted_until: counted_until)
      end

      it "leaves it when it isn't the one the run read (hardening-1-0-rc2/REQ-124)" do
        before = existing_pattern.reload.attributes

        [ nil, read_until - 1, read_until + 0.000001 ].each do |read|
          expect(store(tally(counted_from: read))).to eq(created: 0, updated: 0)
        end
        expect(existing_pattern.reload.attributes).to eq(before)
      end

      it "starts it again when rc.2 wrote it (hardening-1-0-rc2/REQ-124)" do
        existing_pattern.update_columns(counted_until: nil, parent_occurrences: 0, cascade_probability: 2.0)

        expect(store(tally)).to eq(created: 1, updated: 0)

        expect(patterns.sole).to have_attributes(id: existing_pattern.id, frequency: 5, parent_occurrences: 10,
                                                 cascade_probability: 0.5, avg_delay_seconds: 30.0, counted_until: counted_until)
      end
    end
  end
end
