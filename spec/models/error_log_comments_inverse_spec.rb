# frozen_string_literal: true

require "rails_helper"

# hardening-1-0-rc2/REQ-100. `has_many :comments` names its foreign key, which
# turns off Rails' automatic inverse on 7.2, 8.0 and 8.1. A comment built
# through `error.comments` then didn't know its error, and validating its
# required `belongs_to :error_log` loaded the error again: one SELECT for every
# audit comment a mute, a snooze, a status change or a batch mute wrote.
RSpec.describe "A comment created through its error", type: :model do
  let(:commands) { RailsErrorDashboard::Commands }

  # The SELECTs on the error table that a block runs.
  def error_selects
    QueryGrowth.measure { yield }.statements.grep(/\ASELECT\b.*rails_error_dashboard_error_logs/m)
  end

  it "knows its error without asking the database for it" do
    error = create(:error_log)

    selects = error_selects { @comment = error.comments.create!(author_name: "Ada", body: "seen") }

    expect(selects).to eq([])
    expect(@comment.error_log).to equal(error)
    expect(@comment).to be_persisted
  end

  it "is still refused without an error" do
    comment = RailsErrorDashboard::ErrorComment.new(author_name: "Ada", body: "seen")

    expect(comment).not_to be_valid
    expect(comment.errors[:error_log]).not_to be_empty
  end

  # Each command loads the error it acts on: one SELECT. Nothing after that.
  {
    "MuteError" => ->(commands, error) { commands::MuteError.call(error.id, muted_by: "Ada", reason: "noise") },
    "SnoozeError" => ->(commands, error) { commands::SnoozeError.call(error.id, hours: 2, reason: "deploying", actor_name: "Ada") },
    "UpdateErrorStatus" => lambda do |commands, error|
      commands::UpdateErrorStatus.call(error.id, status: "investigating", comment: "looking", actor_name: "Ada")
    end,
    "AddErrorComment" => ->(commands, error) { commands::AddErrorComment.call(error.id, author_name: "Ada", body: "seen") }
  }.each do |name, command|
    it "costs #{name} one SELECT on the errors, the one that loads the error" do
      error = create(:error_log)

      selects = error_selects { command.call(commands, error) }

      expect(selects.size).to eq(1)
      expect(error.comments.reload.size).to eq(1)
    end
  end

  it "costs a batch mute with a reason one SELECT on the errors, for five errors" do
    errors = create_list(:error_log, 5)

    selects = error_selects { commands::BatchMuteErrors.call(errors.map(&:id), muted_by: "Ada", reason: "noise") }

    expect(selects.size).to eq(1)
    expect(RailsErrorDashboard::ErrorComment.where(error_log_id: errors.map(&:id)).count).to eq(5)
    expect(errors.map { |error| error.reload.muted }).to all(be(true))
  end
end
