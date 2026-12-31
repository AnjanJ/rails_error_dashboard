# frozen_string_literal: true

require "rails_helper"
require "rake"

# The task deleted error logs with one unbounded delete_all and never touched
# their occurrences, comments or cascade patterns. Those rows reference the
# log through foreign keys, so the delete failed on any error that had them.
RSpec.describe "rails_error_dashboard:cleanup_resolved rake task" do
  before(:all) do
    Rails.application.load_tasks unless Rake::Task.task_defined?("rails_error_dashboard:cleanup_resolved")
  end

  let(:task) { Rake::Task["rails_error_dashboard:cleanup_resolved"] }

  around do |example|
    original = ENV["DAYS"]
    ENV["DAYS"] = "30"
    example.run
  ensure
    original ? ENV["DAYS"] = original : ENV.delete("DAYS")
  end

  before do
    task.reenable
  end

  def run_task(confirmation)
    allow($stdin).to receive(:gets).and_return("#{confirmation}\n")
    original = $stdout
    $stdout = StringIO.new
    task.invoke
    $stdout.string
  ensure
    $stdout = original
  end

  let!(:old_resolved) { create(:error_log, resolved: true, resolved_at: 60.days.ago) }
  let!(:recent_resolved) { create(:error_log, resolved: true, resolved_at: 1.day.ago) }

  it "deletes old resolved errors together with their occurrences, comments and cascade patterns" do
    create(:error_occurrence, error_log: old_resolved)
    create(:cascade_pattern, parent_error: old_resolved, child_error: recent_resolved)
    RailsErrorDashboard::ErrorComment.create!(error_log: old_resolved, author_name: "spec", body: "spec")

    output = run_task("y")

    expect(output).to include("Deleted: 1 errors")
    expect(RailsErrorDashboard::ErrorLog.exists?(old_resolved.id)).to be false
    expect(RailsErrorDashboard::ErrorOccurrence.where(error_log_id: old_resolved.id)).to be_empty
    expect(RailsErrorDashboard::ErrorComment.where(error_log_id: old_resolved.id)).to be_empty
    expect(RailsErrorDashboard::CascadePattern.where(parent_error_id: old_resolved.id)).to be_empty
  end

  it "keeps recent resolved errors and unresolved ones" do
    unresolved = create(:error_log, resolved: false)

    run_task("y")

    expect(RailsErrorDashboard::ErrorLog.exists?(recent_resolved.id)).to be true
    expect(RailsErrorDashboard::ErrorLog.exists?(unresolved.id)).to be true
  end

  it "deletes nothing unless confirmed" do
    output = run_task("n")

    expect(output).to include("Cleanup cancelled")
    expect(RailsErrorDashboard::ErrorLog.exists?(old_resolved.id)).to be true
  end

  # Errors are deleted 1,000 at a time, so those before a failure are gone.
  describe "when it fails part way" do
    let(:logs) { RailsErrorDashboard::ErrorLog }
    let(:retention) { RailsErrorDashboard::RetentionCleanupJob }
    let(:cache) { RailsErrorDashboard::Services::AnalyticsCacheManager }

    before do
      template = old_resolved.reload.attributes.except("id", *logs.columns.select(&:virtual?).map(&:name))
      logs.insert_all(Array.new(1_199) { |i| template.merge("error_hash" => format("%016x", i + 1)) })
      allow(cache).to receive(:clear)
    end

    # The dependents of the nth 1,000 errors can't be deleted.
    def fail_at(nth)
      claims = 0
      allow(retention).to receive(:claim).and_wrap_original { |original, batch| original.call(batch).tap { claims += 1 } }
      allow(retention).to receive(:delete_dependents_of).and_wrap_original do |original, ids|
        raise ActiveRecord::ConnectionFailed, "gone away" if claims == nth

        original.call(ids)
      end
    end

    # What the task printed, and how it ended.
    def run_failing_task
      allow($stdin).to receive(:gets).and_return("y\n")
      stdout, stderr = $stdout, $stderr
      $stdout, $stderr = StringIO.new, StringIO.new
      ended = begin
        task.invoke
      rescue SystemExit, StandardError => e
        e
      end
      [ $stdout.string, $stderr.string, ended ]
    ensure
      $stdout, $stderr = stdout, stderr
    end

    it "says how many errors went, clears the cache and exits with a failure (hardening-1-0-rc2/REQ-158)" do
      fail_at(2)

      output, errors, ended = run_failing_task

      expect(logs.count).to eq(201)
      expect(output).to include("Deleted: 1000 errors")
      expect(output).not_to include("Cleanup complete")
      expect(errors).to include("Cleanup failed: ActiveRecord::ConnectionFailed - gone away")
      expect(ended).to be_a(SystemExit).and have_attributes(status: 1)
      expect(cache).to have_received(:clear).once
    end

    it "says so when none went, and leaves the cache (hardening-1-0-rc2/REQ-158)" do
      fail_at(1)

      output, errors, ended = run_failing_task

      expect(logs.count).to eq(1_201)
      expect(output).to include("Deleted: 0 errors")
      expect(errors).to include("Cleanup failed: ActiveRecord::ConnectionFailed - gone away")
      expect(ended).to be_a(SystemExit).and have_attributes(status: 1)
      expect(cache).not_to have_received(:clear)
    end
  end
end
