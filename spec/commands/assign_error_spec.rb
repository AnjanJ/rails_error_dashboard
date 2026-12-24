# frozen_string_literal: true

require 'rails_helper'

RSpec.describe RailsErrorDashboard::Commands::AssignError do
  describe '.call' do
    let(:error_log) { create(:error_log) }

    it 'assigns the error to the given user' do
      result = described_class.call(error_log.id, assigned_to: 'gandalf')[:error]
      expect(result.assigned_to).to eq('gandalf')
    end

    it 'sets assigned_at timestamp' do
      freeze_time do
        result = described_class.call(error_log.id, assigned_to: 'gandalf')[:error]
        expect(result.assigned_at).to be_within(1.second).of(Time.current)
      end
    end

    it 'auto-transitions status to in_progress' do
      result = described_class.call(error_log.id, assigned_to: 'gandalf')[:error]
      expect(result.status).to eq('in_progress')
    end

    it 'returns the updated error log' do
      result = described_class.call(error_log.id, assigned_to: 'gandalf')[:error]
      expect(result).to be_a(RailsErrorDashboard::ErrorLog)
      expect(result).to be_persisted
      expect(result.id).to eq(error_log.id)
    end

    it 'persists the changes to the database' do
      described_class.call(error_log.id, assigned_to: 'gandalf')
      expect(error_log.reload.assigned_to).to eq('gandalf')
    end

    it 'reports success with the record' do
      result = described_class.call(error_log.id, assigned_to: 'gandalf')
      expect(result[:success]).to be true
      expect(result[:error]).to eq(error_log)
    end

    it 'trims the name' do
      described_class.call(error_log.id, assigned_to: "  gandalf \n")
      expect(error_log.reload.assigned_to).to eq('gandalf')
    end

    it 'caps the name at 255 characters' do
      described_class.call(error_log.id, assigned_to: 'x' * 500)
      expect(error_log.reload.assigned_to.length).to eq(255)
    end

    [ '', '   ', "\t\n", nil, { 'a' => 'b' }, [ 'gandalf' ], 42 ].each do |name|
      it "fails with :blank_assignee for #{name.inspect} and changes nothing" do
        result = described_class.call(error_log.id, assigned_to: name)

        expect(result).to include(success: false, reason: :blank_assignee)
        error_log.reload
        expect(error_log.assigned_to).to be_nil
        expect(error_log.assigned_at).to be_nil
        expect(error_log.status).to eq('new')
      end
    end

    it 'raises ActiveRecord::RecordNotFound for invalid id' do
      expect {
        described_class.call(-1, assigned_to: 'gandalf')
      }.to raise_error(ActiveRecord::RecordNotFound)
    end
  end

  # Pre-0.12 duplicates: a group resolved before 20260915000001 merged the open
  # ones shares its identity with the open survivor.
  context "when an unresolved error already holds the resolved one's group identity" do
    let(:at) { Time.utc(2026, 11, 20, 12) }
    let!(:resolved) do
      create(:error_log, error_hash: "twin-hash", environment: "production", occurred_at: at,
                         resolved: true, status: "resolved", resolved_at: at + 1.hour)
    end
    let!(:open) do
      create(:error_log, application: resolved.application, error_hash: "twin-hash", environment: "production",
                         occurred_at: at, resolved: false, status: "new")
    end

    it "refuses, changes neither error, and names the open one (hardening-1-0-rc2/REQ-79)" do
      result = nil
      expect { result = described_class.call(resolved.id, assigned_to: "Ada") }.not_to raise_error

      expect(result).to include(success: false, reason: :open_duplicate, open_error: open)
      expect(resolved.reload).to have_attributes(resolved: true, status: "resolved", assigned_to: nil)
      expect(open.reload).to have_attributes(resolved: false, status: "new", assigned_to: nil)
    end

    # A caller's transaction stays usable after the refusal: on PostgreSQL a
    # unique violation outside a savepoint aborts it.
    it "leaves a transaction around it usable (hardening-1-0-rc2/REQ-79)" do
      RailsErrorDashboard::ErrorLog.transaction do
        described_class.call(resolved.id, assigned_to: "Ada")
        expect(RailsErrorDashboard::ErrorLog.where(error_hash: "twin-hash").count).to eq(2)
      end
    end
  end
end
