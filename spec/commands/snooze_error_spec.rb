# frozen_string_literal: true

require 'rails_helper'

RSpec.describe RailsErrorDashboard::Commands::SnoozeError do
  describe '.call' do
    let(:error_log) { create(:error_log) }

    it 'sets the snoozed_until timestamp' do
      freeze_time do
        result = described_class.call(error_log.id, hours: 2)[:error]
        expect(result.snoozed_until).to be_within(1.second).of(2.hours.from_now)
      end
    end

    it 'creates a comment when reason is provided' do
      expect {
        described_class.call(error_log.id, hours: 1, reason: 'waiting for deploy')
      }.to change(RailsErrorDashboard::ErrorComment, :count).by(1)
    end

    it 'sets comment body with snooze details' do
      described_class.call(error_log.id, hours: 3, reason: 'known issue')
      comment = error_log.comments.last
      expect(comment.body).to include('Snoozed for 3 hours')
      expect(comment.body).to include('known issue')
    end

    # hardening-1-0-rc2/REQ-72: the assignee need not be who snoozed it.
    it 'writes the comment as System, not the assignee, when no actor is given' do
      error_log.update!(assigned_to: 'gandalf')
      described_class.call(error_log.id, hours: 1, reason: 'test')
      expect(error_log.comments.last.author_name).to eq('System')
    end

    it "writes the comment in the actor's name when one is given (hardening-1-0-rc2/REQ-72)" do
      error_log.update!(assigned_to: 'gandalf')
      described_class.call(error_log.id, hours: 1, reason: 'test', actor_name: 'a@x')
      expect(error_log.comments.last.author_name).to eq('a@x')
    end

    it 'does not create a comment when no reason is provided' do
      expect {
        described_class.call(error_log.id, hours: 1)
      }.not_to change(RailsErrorDashboard::ErrorComment, :count)
    end

    # hardening-1-0-rc2/REQ-110. On MySQL the comment's foreign key locks the
    # error it points at in share mode, so two writers that each stored a
    # comment first both waited to update the error, and one was ended as a
    # deadlock. The update takes the error's lock before anything else does.
    it 'updates the error before it inserts the comment (hardening-1-0-rc2/REQ-110)' do
      id = error_log.id
      here = Thread.current
      writes = []
      record = lambda do |*, payload|
        next unless Thread.current == here

        writes << payload[:sql][/\A(?:UPDATE|INSERT INTO) \W?\w+/]&.delete('"`')
      end
      ActiveSupport::Notifications.subscribed(record, 'sql.active_record') do
        described_class.call(id, hours: 1, reason: 'waiting for deploy')
      end

      expect(writes.compact).to eq([
        "UPDATE #{RailsErrorDashboard::ErrorLog.table_name}",
        "INSERT INTO #{RailsErrorDashboard::ErrorComment.table_name}"
      ])
    end

    it 'leaves the error as it was when the comment is refused (hardening-1-0-rc2/REQ-110)' do
      expect {
        described_class.call(error_log.id, hours: 1, reason: 'x' * 10_001)
      }.to raise_error(ActiveRecord::RecordInvalid)

      expect(error_log.reload.snoozed_until).to be_nil
      expect(error_log.comments.count).to eq(0)
    end

    it "leaves it so inside a caller's transaction that goes on (hardening-1-0-rc2/REQ-110)" do
      RailsErrorDashboard::ErrorLog.transaction do
        expect {
          described_class.call(error_log.id, hours: 1, reason: 'x' * 10_001)
        }.to raise_error(ActiveRecord::RecordInvalid)
      end

      expect(error_log.reload.snoozed_until).to be_nil
    end

    it 'returns the updated error log' do
      result = described_class.call(error_log.id, hours: 2)[:error]
      expect(result).to be_a(RailsErrorDashboard::ErrorLog)
      expect(result.id).to eq(error_log.id)
    end

    it 'persists the snoozed_until to the database' do
      described_class.call(error_log.id, hours: 4)
      expect(error_log.reload.snoozed_until).to be_present
    end

    it 'reports success with the record' do
      result = described_class.call(error_log.id, hours: 2)
      expect(result[:success]).to be true
      expect(result[:error]).to eq(error_log)
    end

    it 'accepts the hours as a numeric string' do
      expect(described_class.call(error_log.id, hours: '24')[:success]).to be true
      expect(error_log.reload.snoozed_until).to be_within(1.minute).of(24.hours.from_now)
    end

    it 'accepts the maximum' do
      expect(described_class.call(error_log.id, hours: described_class::MAX_SNOOZE_HOURS)[:success]).to be true
    end

    [ -100_000, -1, 0, 721, 10**12, 1.5, 'abc', '', '1.5', nil, { 'a' => 1 }, [ 24 ] ].each do |hours|
      it "fails with :invalid_hours for #{hours.inspect} and writes nothing" do
        result = nil
        expect {
          result = described_class.call(error_log.id, hours: hours, reason: 'should not be saved')
        }.not_to change(RailsErrorDashboard::ErrorComment, :count)

        expect(result).to include(success: false, reason: :invalid_hours)
        expect(result[:error]).to eq(error_log)
        expect(error_log.reload.snoozed_until).to be_nil
      end
    end

    it 'raises ActiveRecord::RecordNotFound for invalid id' do
      expect {
        described_class.call(-1, hours: 1)
      }.to raise_error(ActiveRecord::RecordNotFound)
    end
  end
end
