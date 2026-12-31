# frozen_string_literal: true

require "rails_helper"

RSpec.describe RailsErrorDashboard::Commands::MuteError do
  describe ".call" do
    let(:error_log) { create(:error_log) }

    it "sets the muted flag to true" do
      result = described_class.call(error_log.id)
      expect(result.muted).to be true
    end

    it "sets muted_at timestamp" do
      freeze_time do
        result = described_class.call(error_log.id)
        expect(result.muted_at).to be_within(1.second).of(Time.current)
      end
    end

    it "sets muted_by when provided" do
      result = described_class.call(error_log.id, muted_by: "gandalf")
      expect(result.muted_by).to eq("gandalf")
    end

    it "sets muted_reason when provided" do
      result = described_class.call(error_log.id, reason: "known scanner noise")
      expect(result.muted_reason).to eq("known scanner noise")
    end

    # MySQL's string column holds 255 characters and refused the rest.
    it "keeps the whole of a long reason in the comment, and what the column holds in muted_reason (hardening-1-0-rc2/REQ-141)" do
      reason = "r" * 299 + "!"
      described_class.call(error_log.id, reason: reason)

      held = RailsErrorDashboard::ErrorLog.connection.adapter_name.match?(/mysql|trilogy/i) ? "r" * 255 : reason
      expect(error_log.reload.muted_reason).to eq(held)
      expect(error_log.comments.sole.body).to eq("Muted notifications: #{reason}")
    end

    it "creates a comment when reason is provided" do
      expect {
        described_class.call(error_log.id, reason: "expected error from bots")
      }.to change(RailsErrorDashboard::ErrorComment, :count).by(1)
    end

    it "sets comment body with mute details" do
      described_class.call(error_log.id, muted_by: "gandalf", reason: "known issue")
      comment = error_log.comments.last
      expect(comment.body).to include("Muted notifications")
      expect(comment.body).to include("known issue")
      expect(comment.author_name).to eq("gandalf")
    end

    it "uses System as comment author when muted_by is not provided" do
      error_log.update!(assigned_to: "aragorn")
      described_class.call(error_log.id, reason: "test")
      comment = error_log.comments.last
      # Does not fall back to assigned_to — the assignee may not be the person muting
      expect(comment.author_name).to eq("System")
    end

    it "does not create a comment when no reason is provided" do
      expect {
        described_class.call(error_log.id)
      }.not_to change(RailsErrorDashboard::ErrorComment, :count)
    end

    # The update is refused by a real validation: a row stored without its
    # error_type, which no update passes.
    it "leaves no comment when the error's update fails (hardening-1-0-rc2/REQ-128)" do
      error_log.update_columns(error_type: "")

      expect {
        described_class.call(error_log.id, reason: "known issue")
      }.to raise_error(ActiveRecord::RecordInvalid, /Error type/)

      expect(error_log.reload.muted).to be false
      expect(error_log.comments.count).to eq(0)
    end

    it "leaves none inside a caller's transaction that goes on (hardening-1-0-rc2/REQ-128)" do
      error_log.update_columns(error_type: "")

      RailsErrorDashboard::ErrorLog.transaction do
        expect {
          described_class.call(error_log.id, reason: "known issue")
        }.to raise_error(ActiveRecord::RecordInvalid, /Error type/)
      end

      expect(error_log.reload.muted).to be false
      expect(error_log.comments.count).to eq(0)
    end

    # A blank name passes the error and not the comment, on every database. A
    # long reason wouldn't do: MySQL refuses it at the error's muted_reason.
    it "leaves the error unmuted when the comment is refused (hardening-1-0-rc2/REQ-128)" do
      expect {
        described_class.call(error_log.id, muted_by: " ", reason: "known issue")
      }.to raise_error(ActiveRecord::RecordInvalid, /Author name/)

      expect(error_log.reload).to have_attributes(muted: false, muted_at: nil, muted_by: nil, muted_reason: nil)
      expect(error_log.comments.count).to eq(0)
    end

    # The suite's own transaction gives a plain `transaction` a savepoint; a
    # caller's doesn't, so only this one needs requires_new.
    it "leaves it so inside a caller's transaction that goes on (hardening-1-0-rc2/REQ-128)" do
      RailsErrorDashboard::ErrorLog.transaction do
        expect {
          described_class.call(error_log.id, muted_by: " ", reason: "known issue")
        }.to raise_error(ActiveRecord::RecordInvalid, /Author name/)
      end

      expect(error_log.reload).to have_attributes(muted: false, muted_at: nil, muted_by: nil, muted_reason: nil)
      expect(error_log.comments.count).to eq(0)
    end

    # As SnoozeError: on MySQL a comment's foreign key locks its error in share
    # mode, so two writers that each stored a comment first deadlocked over the
    # update (hardening-1-0-rc2/REQ-110).
    it "updates the error before it inserts the comment (hardening-1-0-rc2/REQ-128)" do
      id = error_log.id
      here = Thread.current
      writes = []
      record = lambda do |*, payload|
        next unless Thread.current == here

        writes << payload[:sql][/\A(?:UPDATE|INSERT INTO) \W?\w+/]&.delete('"`')
      end
      ActiveSupport::Notifications.subscribed(record, "sql.active_record") do
        described_class.call(id, reason: "known issue")
      end

      expect(writes.compact).to eq([
        "UPDATE #{RailsErrorDashboard::ErrorLog.table_name}",
        "INSERT INTO #{RailsErrorDashboard::ErrorComment.table_name}"
      ])
    end

    it "returns the updated error log" do
      result = described_class.call(error_log.id)
      expect(result).to be_a(RailsErrorDashboard::ErrorLog)
      expect(result.id).to eq(error_log.id)
    end

    it "persists the muted flag to the database" do
      described_class.call(error_log.id)
      expect(error_log.reload.muted).to be true
    end

    it "raises ActiveRecord::RecordNotFound for invalid id" do
      expect {
        described_class.call(-1)
      }.to raise_error(ActiveRecord::RecordNotFound)
    end
  end
end
