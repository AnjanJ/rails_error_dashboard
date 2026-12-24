# frozen_string_literal: true

require 'rails_helper'

RSpec.describe RailsErrorDashboard::Commands::UpdateErrorStatus do
  describe '.call' do
    let(:error_log) { create(:error_log, status: 'new') }

    context 'with valid transition' do
      it 'updates the status' do
        result = described_class.call(error_log.id, status: 'in_progress')
        expect(result[:error].status).to eq('in_progress')
      end

      it 'returns success true' do
        result = described_class.call(error_log.id, status: 'in_progress')
        expect(result[:success]).to be true
      end

      it 'persists the status to the database' do
        described_class.call(error_log.id, status: 'in_progress')
        expect(error_log.reload.status).to eq('in_progress')
      end
    end

    context 'when transitioning to resolved' do
      let(:error_log) { create(:error_log, status: 'in_progress') }

      it 'auto-sets resolved to true' do
        described_class.call(error_log.id, status: 'resolved')
        expect(error_log.reload.resolved).to be true
      end

      # MTTR is computed from resolved_at. Resolving through the status
      # workflow left it nil, so those errors were missing from every MTTR figure.
      it 'stamps resolved_at' do
        described_class.call(error_log.id, status: 'resolved')
        expect(error_log.reload.resolved_at).to be_within(2.seconds).of(Time.current)
      end

      it 'is counted by MttrStats' do
        error_log.update_columns(occurred_at: 3.hours.ago)

        described_class.call(error_log.id, status: 'resolved')

        stats = RailsErrorDashboard::Queries::MttrStats.call(30)
        expect(stats[:total_resolved]).to eq(1)
        expect(stats[:overall_mttr]).to be_within(0.1).of(3.0)
      end

      it 'does not stamp resolved_at when the transition is refused' do
        fresh = create(:error_log, status: 'new')

        result = described_class.call(fresh.id, status: 'resolved')

        expect(result[:success]).to be false
        expect(fresh.reload.resolved_at).to be_nil
        expect(fresh.resolved).to be false
      end
    end

    context 'when transitioning out of resolved' do
      let(:error_log) { create(:error_log, status: 'in_progress') }

      it 'clears resolved and resolved_at' do
        described_class.call(error_log.id, status: 'resolved')
        expect(error_log.reload.resolved_at).to be_present

        described_class.call(error_log.id, status: 'new')

        error_log.reload
        expect(error_log.status).to eq('new')
        expect(error_log.resolved).to be false
        expect(error_log.resolved_at).to be_nil
      end
    end

    context 'when moving between two unresolved statuses' do
      it 'leaves resolved and resolved_at alone' do
        described_class.call(error_log.id, status: 'in_progress')

        error_log.reload
        expect(error_log.resolved).to be false
        expect(error_log.resolved_at).to be_nil
      end
    end

    context 'with a comment' do
      it 'creates a comment about the status change' do
        expect {
          described_class.call(error_log.id, status: 'in_progress', comment: 'Starting work')
        }.to change(RailsErrorDashboard::ErrorComment, :count).by(1)
      end

      it 'includes the status and comment in the comment body' do
        described_class.call(error_log.id, status: 'in_progress', comment: 'Starting work')
        comment = error_log.comments.last
        expect(comment.body).to include('in_progress')
        expect(comment.body).to include('Starting work')
      end

      # hardening-1-0-rc2/REQ-72: the assignee need not be who changed it.
      it 'writes the comment as System, not the assignee, when no actor is given' do
        error_log.update!(assigned_to: 'gandalf')
        described_class.call(error_log.id, status: 'in_progress', comment: 'test')
        expect(error_log.comments.last.author_name).to eq('System')
      end

      it "writes the comment in the actor's name when one is given (hardening-1-0-rc2/REQ-72)" do
        error_log.update!(assigned_to: 'gandalf')
        described_class.call(error_log.id, status: 'in_progress', comment: 'test', actor_name: 'a@x', actor_verified: true)
        expect(error_log.comments.last.author_name).to eq('a@x')
      end
    end

    # hardening-1-0-rc2/REQ-72: resolving through a status change records who
    # resolved it as ResolveError does, and the callbacks hear that name.
    context 'when a status change resolves the error' do
      let(:error_log) do
        create(:error_log, status: 'investigating', assigned_to: 'gandalf', resolved_by_name: 'Earlier Resolver')
      end

      before { allow(RailsErrorDashboard::Services::ResolutionCallbacks).to receive(:call).and_call_original }

      it "records the actor's name, verified, and gives it to the callbacks" do
        described_class.call(error_log.id, status: 'resolved', actor_name: 'a@x', actor_verified: true)

        expect(error_log.reload.attributes.values_at('resolved_by_name', 'resolved_by_verified')).to eq([ 'a@x', true ])
        expect(RailsErrorDashboard::Services::ResolutionCallbacks).to have_received(:call).with(error_log, resolved_by: 'a@x')
      end

      it "records no name without an actor, neither the assignee's nor an earlier resolution's" do
        described_class.call(error_log.id, status: 'resolved')

        expect(error_log.reload.attributes.values_at('resolved_by_name', 'resolved_by_verified')).to eq([ nil, false ])
        expect(RailsErrorDashboard::Services::ResolutionCallbacks).to have_received(:call).with(error_log, resolved_by: nil)
      end
    end

    context 'without a comment' do
      it 'does not create a comment' do
        expect {
          described_class.call(error_log.id, status: 'in_progress')
        }.not_to change(RailsErrorDashboard::ErrorComment, :count)
      end
    end

    context 'with invalid transition' do
      it 'returns success false for invalid transition' do
        result = described_class.call(error_log.id, status: 'resolved')
        expect(result[:success]).to be false
      end

      it 'does not change the status' do
        described_class.call(error_log.id, status: 'resolved')
        expect(error_log.reload.status).to eq('new')
      end

      it 'says the transition was the problem' do
        expect(described_class.call(error_log.id, status: 'resolved')[:reason]).to eq(:invalid_transition)
      end
    end

    context 'with a status that does not exist' do
      [ 'banana', '', nil, :resolved, { 'x' => 'resolved' }, [ 'in_progress' ] ].each do |status|
        it "fails with :unknown_status for #{status.inspect} and leaves the row alone" do
          result = described_class.call(error_log.id, status: status)

          expect(result[:success]).to be false
          expect(result[:reason]).to eq(:unknown_status)
          expect(result[:error]).to eq(error_log)
          expect(error_log.reload.status).to eq('new')
        end
      end
    end

    it 'raises ActiveRecord::RecordNotFound for invalid id' do
      expect {
        described_class.call(-1, status: 'in_progress')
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

    it "refuses a move to new, changes neither error, and names the open one (hardening-1-0-rc2/REQ-79)" do
      result = nil
      expect { result = described_class.call(resolved.id, status: "new", comment: "back again") }.not_to raise_error

      expect(result).to include(success: false, reason: :open_duplicate, open_error: open)
      expect(resolved.reload).to have_attributes(resolved: true, status: "resolved")
      expect(resolved.comments).to be_empty
      expect(open.reload).to have_attributes(resolved: false, status: "new")
    end

    # A caller's transaction stays usable after the refusal: on PostgreSQL a
    # unique violation outside a savepoint aborts it.
    it "leaves a transaction around it usable (hardening-1-0-rc2/REQ-79)" do
      RailsErrorDashboard::ErrorLog.transaction do
        described_class.call(resolved.id, status: "new")
        expect(RailsErrorDashboard::ErrorLog.where(error_hash: "twin-hash").count).to eq(2)
      end
    end
  end
end
