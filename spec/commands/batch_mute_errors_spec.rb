# frozen_string_literal: true

require "rails_helper"

# audit-fixes-0-16-0/REQ-12: a single mute with a reason leaves a comment in
# the error's thread; muting the same errors in bulk left none, so the reason
# was only in muted_reason.
RSpec.describe RailsErrorDashboard::Commands::BatchMuteErrors do
  let(:errors) { create_list(:error_log, 2) }

  it "adds the single mute's comment to each error when there is a reason" do
    described_class.call(errors.map(&:id), muted_by: "ops", reason: "noisy deploy")

    errors.each do |error|
      comments = error.reload.comments.map { |c| [ c.author_name, c.body ] }
      expect(comments).to eq([ [ "ops", "Muted notifications: noisy deploy" ] ])
    end
  end

  it "adds no comment without a reason" do
    described_class.call(errors.map(&:id), muted_by: "ops")

    expect(errors.sum { |error| error.reload.comments.count }).to eq(0)
  end

  # A blank name passes the error and not the comment, on every database.
  describe "a comment that is refused (hardening-1-0-rc2/REQ-128)" do
    let(:ids) { errors.map(&:id) }

    def expect_nothing_stored
      expect(errors.map(&:reload)).to all(
        have_attributes(muted: false, muted_at: nil, muted_by: nil, muted_reason: nil)
      )
      expect(RailsErrorDashboard::ErrorComment.where(error_log_id: ids).count).to eq(0)
    end

    it "leaves its error unmuted" do
      result = described_class.call(ids, muted_by: " ", reason: "known issue")

      expect(result).to include(success: false, count: 0, failed_ids: ids.sort)
      expect(result[:failures].values).to all(match(/Author name/))
      expect_nothing_stored
    end

    # The suite's own transaction gives a plain `transaction` a savepoint; a
    # caller's doesn't, so only this one needs requires_new.
    it "leaves it so inside a caller's transaction that goes on" do
      RailsErrorDashboard::ErrorLog.transaction do
        described_class.call(ids, muted_by: " ", reason: "known issue")
      end

      expect_nothing_stored
    end

    # A statement the database refuses aborts a PostgreSQL transaction unless a
    # savepoint holds it.
    it "costs neither the other errors nor the caller's transaction, when the database refuses it" do
      refused, muted = ids.sort
      refusal = lambda do |comment|
        next unless comment.error_log_id == refused

        comment.class.connection.execute("SELECT no_such_column FROM #{comment.class.table_name}")
      end
      RailsErrorDashboard::ErrorComment.before_create(refusal)

      begin
        result = RailsErrorDashboard::ErrorLog.transaction { described_class.call(ids, muted_by: "ops", reason: "known issue") }
      ensure
        RailsErrorDashboard::ErrorComment.skip_callback(:create, :before, refusal)
      end

      expect(result).to include(success: false, count: 1, failed_ids: [ refused ])
      expect(RailsErrorDashboard::ErrorLog.where(id: ids, muted: true).pluck(:id)).to eq([ muted ])
      expect(RailsErrorDashboard::ErrorComment.where(error_log_id: ids).pluck(:error_log_id)).to eq([ muted ])
    end
  end

  # As MuteError: the error's row lock comes before the share lock the
  # comment's foreign key takes on MySQL, and one transaction holds one error,
  # taken in id order (hardening-1-0-rc2/REQ-128).
  it "writes each error and then its comment, in id order, one transaction each" do
    ids = errors.map(&:id).sort
    # PostgreSQL reads a small table in the order its rows were last written, so
    # without an ORDER BY the lower id would now come last.
    errors.min_by(&:id).update_columns(occurrence_count: 2)
    here = Thread.current
    seen = []
    record = lambda do |*, payload|
      next unless Thread.current == here

      statement = payload[:sql][/\A(?:SAVEPOINT|RELEASE SAVEPOINT|(?:UPDATE|INSERT INTO) \W?\w+)/]&.delete('"`')
      seen << statement if statement
    end
    muted = []
    allow(RailsErrorDashboard::PluginRegistry).to receive(:dispatch) { |_, rows| muted = rows.map(&:id) }

    ActiveSupport::Notifications.subscribed(record, "sql.active_record") do
      described_class.call(ids.reverse, reason: "known issue")
    end

    one_error = [
      "SAVEPOINT",
      "UPDATE #{RailsErrorDashboard::ErrorLog.table_name}",
      "INSERT INTO #{RailsErrorDashboard::ErrorComment.table_name}",
      "RELEASE SAVEPOINT"
    ]
    expect(seen).to eq(one_error * 2)
    expect(muted).to eq(ids)
  end

  it "tells the plugins after the last transaction has ended" do
    before = RailsErrorDashboard::ErrorLog.connection.open_transactions
    during = nil
    allow(RailsErrorDashboard::PluginRegistry).to receive(:dispatch) do
      during = RailsErrorDashboard::ErrorLog.connection.open_transactions
    end

    described_class.call(errors.map(&:id), reason: "known issue")

    expect(during).to eq(before)
  end
end
