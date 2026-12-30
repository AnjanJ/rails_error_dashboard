# frozen_string_literal: true

require "rails_helper"
require "rake"

# Whatever the two retention settings are, the retention job finishes the deletes
# a stopped process left half done and deletes the cascade patterns the error page
# doesn't show. The task returned before it reached the job when both settings
# were blank, or when nothing had expired, and its preview named neither.
RSpec.describe "rails_error_dashboard:retention_cleanup, whatever the retention settings" do
  let(:config) { RailsErrorDashboard.configuration }
  let(:logs) { RailsErrorDashboard::ErrorLog }
  let(:occurrences) { RailsErrorDashboard::ErrorOccurrence }
  let(:patterns) { RailsErrorDashboard::CascadePattern }

  before(:all) do
    Rails.application.load_tasks unless Rake::Task.task_defined?("rails_error_dashboard:retention_cleanup")
  end

  before do
    config.retention_days = nil
    config.occurrence_retention_days = nil
  end

  after { RailsErrorDashboard.reset_configuration! }

  def run_task(answer = nil)
    task = Rake::Task["rails_error_dashboard:retention_cleanup"]
    task.reenable
    allow($stdin).to receive(:gets).and_return(answer)
    original = $stdout
    $stdout = StringIO.new
    task.invoke
    $stdout.string
  ensure
    $stdout = original
  end

  # A group whose delete stopped after claiming it.
  def claimed_group(**attributes)
    create(:error_log, **attributes).tap do |group|
      group.update_columns(error_hash: "deleting:#{group.id}")
      create(:error_occurrence, error_log: group, occurred_at: 40.days.ago)
    end
  end

  def hidden_pattern(**attributes)
    create(:cascade_pattern, cascade_probability: 0.1, last_detected_at: 31.days.ago, **attributes)
  end

  def expired_group = create(:error_log, occurred_at: 120.days.ago, last_seen_at: 120.days.ago)

  [ [ nil, nil ], [ 90, nil ], [ nil, 90 ], [ 90, 90 ] ].each do |days, occurrence_days|
    context "with retention_days #{days.inspect} and occurrence_retention_days #{occurrence_days.inspect}" do
      before do
        config.retention_days = days
        config.occurrence_retention_days = occurrence_days
      end

      it "previews and finishes a claimed delete (hardening-1-0-rc2/REQ-133)" do
        group = claimed_group
        live = create(:error_log)

        expect(run_task("n\n")).to include("Unfinished deletes to finish: 1", "Hidden cascade patterns to delete: 0", "Cleanup cancelled")
        expect(logs.exists?(group.id)).to be(true)

        expect(run_task("y\n")).to include("Retention cleanup complete!", "Deleted: 1 errors")
        expect(logs.ids).to eq([ live.id ])
        expect(occurrences.where(error_log_id: group.id)).to be_empty
      end

      it "previews and deletes the hidden cascade patterns, and keeps the others (hardening-1-0-rc2/REQ-114)" do
        hidden = hidden_pattern
        kept = [ hidden_pattern(last_detected_at: 29.days.ago), hidden_pattern(cascade_probability: 0.9) ]

        expect(run_task("n\n")).to include("Unfinished deletes to finish: 0", "Hidden cascade patterns to delete: 1", "Cleanup cancelled")
        expect(patterns.exists?(hidden.id)).to be(true)

        expect(run_task("y\n")).to include("Retention cleanup complete!", "Deleted: 1 hidden cascade patterns")
        expect(patterns.order(:id).ids).to eq(kept.map(&:id))
      end

      it "asks nothing when there is nothing to delete (hardening-1-0-rc2/REQ-114, REQ-133)" do
        hidden_pattern(cascade_probability: 0.9)

        output = run_task

        expect(output).to include("Unfinished deletes to finish: 0", "Hidden cascade patterns to delete: 0")
        expect(output).not_to include("Proceed with deletion?")
        expect($stdin).not_to have_received(:gets)
      end
    end
  end

  it "counts what goes with a group once, and deletes what it counted (hardening-1-0-rc2/REQ-114, REQ-133)" do
    config.retention_days = 90
    config.occurrence_retention_days = 30
    # Expired as well as claimed, with an occurrence old enough to go by itself.
    claimed = claimed_group(occurred_at: 120.days.ago, last_seen_at: 120.days.ago)
    expired = expired_group
    hidden_pattern(parent_error: claimed)
    hidden_pattern(child_error: expired)
    hidden_pattern
    create(:error_occurrence, error_log: create(:error_log), occurred_at: 40.days.ago)

    output = run_task("y\n")

    expect(output).to include("Errors to delete: 1\n", "Occurrences to delete: 1\n",
                              "Unfinished deletes to finish: 1\n", "Hidden cascade patterns to delete: 1\n")
    expect(output).to include("Deleted: 2 errors", "Deleted: 1 occurrences", "Deleted: 1 hidden cascade patterns")
    expect(logs.where(id: [ claimed.id, expired.id ])).to be_empty
    expect(patterns.count).to eq(0)
  end

  # Retention may run before the host has migrated.
  it "counts no patterns where their table isn't there (hardening-1-0-rc2/REQ-114)" do
    hidden_pattern
    allow(patterns).to receive(:table_exists?).and_return(false)

    expect(run_task).to include("Hidden cascade patterns to delete: 0", "Nothing to delete")
  end
end
