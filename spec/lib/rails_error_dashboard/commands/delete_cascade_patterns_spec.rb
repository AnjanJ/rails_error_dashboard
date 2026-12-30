# frozen_string_literal: true

require "rails_helper"

# hardening-1-0-rc2/REQ-114. Nothing deleted the patterns the error page never
# shows: those under its lowest probability, and those rc.2 wrote.
RSpec.describe RailsErrorDashboard::Commands::DeleteCascadePatterns do
  let(:patterns) { RailsErrorDashboard::CascadePattern }

  def pattern(probability, detected)
    create(:cascade_pattern, cascade_probability: probability, last_detected_at: detected)
  end

  describe ".hidden" do
    it "deletes the patterns the error page doesn't show, undetected for 30 days, and keeps every other (hardening-1-0-rc2/REQ-114)" do
      hidden = pattern(0.499, 31.days.ago)
      unscored = pattern(nil, 31.days.ago)
      kept = {
        "at exactly 0.5, 31 days" => pattern(0.5, 31.days.ago),
        "under 0.5, 29 days" => pattern(0.499, 29.days.ago),
        "no probability, 29 days" => pattern(nil, 29.days.ago),
        "0.9, 400 days" => pattern(0.9, 400.days.ago)
      }

      expect(described_class.hidden).to eq(2)

      expect(patterns.where(id: [ hidden.id, unscored.id ])).to be_empty
      expect(kept.select { |_name, row| patterns.exists?(row.id) }.keys).to eq(kept.keys)
    end

    it "deletes what rc.2 wrote, whatever its probability, undetected for 30 days (hardening-1-0-rc2/REQ-114)" do
      old = [ 2.0, 0.9, 0.1, nil ].map { |probability| pattern(probability, 31.days.ago) }
      recent = pattern(0.9, 29.days.ago)
      patterns.update_all(counted_until: nil)
      counted = pattern(0.9, 31.days.ago)

      expect(described_class.hidden).to eq(old.size)
      expect(patterns.order(:id).ids).to eq([ recent.id, counted.id ])
    end

    # Retention runs whether or not the host has migrated.
    it "deletes by probability alone before the migration has run (hardening-1-0-rc2/REQ-114)" do
      hidden = pattern(0.1, 31.days.ago)
      shown = pattern(0.9, 31.days.ago)
      patterns.where(id: shown.id).update_all(counted_until: nil)
      stub_column_names(patterns, without: %w[parent_occurrences counted_until])
      reads = []
      recorder = ->(*, payload) { reads << payload[:sql] if payload[:sql].include?(patterns.table_name) && payload[:name] != "SCHEMA" }

      expect(ActiveSupport::Notifications.subscribed(recorder, "sql.active_record") { described_class.hidden }).to eq(1)

      expect(patterns.ids).to eq([ shown.id ])
      expect(patterns.exists?(hidden.id)).to be(false)
      expect(reads.grep(/counted_until/)).to be_empty
    end

    it "deletes below what the error page shows by default, whatever that is (hardening-1-0-rc2/REQ-114)" do
      stub_const("RailsErrorDashboard::Queries::ErrorCascades::DEFAULT_MIN_PROBABILITY", 0.6)
      below = pattern(0.55, 31.days.ago)
      at = pattern(0.6, 31.days.ago)
      RailsErrorDashboard.configuration.enable_error_cascades = true

      shown = [ below, at ].map { |row| row.parent_error.error_cascades[:children].size }
      described_class.hidden

      expect(shown).to eq([ 0, 1 ])
      expect(patterns.where(id: [ below.id, at.id ]).ids).to eq([ at.id ])
    ensure
      RailsErrorDashboard.reset_configuration!
    end

    it "deletes them 1,000 at a time (hardening-1-0-rc2/REQ-114)" do
      errors = Array.new(35) { |index| create(:error_log, error_type: "Hidden#{index}") }.map(&:id)
      now = Time.current
      rows = errors.permutation(2).first(1_001).map do |parent_id, child_id|
        { parent_error_id: parent_id, child_error_id: child_id, frequency: 3, cascade_probability: 0.1,
          last_detected_at: 31.days.ago, created_at: now, updated_at: now }
      end
      patterns.insert_all(rows)
      deletes = 0
      counter = ->(*, payload) { deletes += 1 if payload[:sql].match?(/\ADELETE FROM .?#{patterns.table_name}/) }

      deleted = ActiveSupport::Notifications.subscribed(counter, "sql.active_record") { described_class.hidden }

      expect([ deleted, deletes, patterns.count ]).to eq([ 1_001, 2, 0 ])
    end

    it "deletes nothing where the table isn't there (hardening-1-0-rc2/REQ-114)" do
      allow(patterns).to receive(:table_exists?).and_return(false)
      hidden = pattern(0.1, 31.days.ago)

      expect(described_class.hidden).to eq(0)
      expect(patterns.exists?(hidden.id)).to be(true)
    end
  end
end
