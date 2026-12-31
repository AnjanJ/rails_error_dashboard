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

  # What the job prunes by its own age, each with the job's method for it. The
  # preview named none of these, and with no error to delete the task returned
  # before the job, so they stayed.
  describe "the records that aren't errors" do
    def self.pruned
      {
        cleanup_diagnostic_dumps: "Diagnostic dumps",
        cleanup_swallowed_exceptions: "Swallowed exceptions",
        cleanup_missing_translations: "Missing translations",
        cleanup_rack_attack_events: "Rack Attack events",
        cleanup_storm_flush_batches: "Storm flush batches",
        cleanup_event_timing_gaps: "Event timing gaps"
      }
    end

    before do
      config.retention_days = 90
      config.enable_storm_protection = true
      config.enable_rack_attack_tracking = true
    end

    # A row of that kind, that old. The key tells two of a kind apart.
    def record(label, age, key: age.to_i.to_s)
      at = age.ago
      case label
      when "Diagnostic dumps"
        application = RailsErrorDashboard::Application.find_or_create_by!(name: "Shop")
        RailsErrorDashboard::DiagnosticDump.create!(application: application, dump_data: "{}", captured_at: at)
      when "Swallowed exceptions"
        create(:swallowed_exception, period_hour: at, raise_location: "app/a.rb:#{key}")
      when "Missing translations"
        RailsErrorDashboard::MissingTranslation.create!(locale: "en", translation_key: key, miss_count: 1,
          first_seen_at: at, last_seen_at: at)
      when "Rack Attack events"
        RailsErrorDashboard::RackAttackEvent.create!(rule: key, match_type: "throttle", period_hour: at, event_count: 1)
      when "Storm flush batches"
        RailsErrorDashboard::StormFlushBatch.create!(digest: key, applied_at: at)
      when "Event timing gaps"
        RailsErrorDashboard::EventTimingGap.create!(covered_from: at - 1.hour, covered_until: at)
      end
    end

    def left?(row) = row.class.exists?(row.id)

    # A new cleanup in the job needs its line in the preview.
    it "are all the job prunes (hardening-1-0-rc2/REQ-167)" do
      cleanups = RailsErrorDashboard::RetentionCleanupJob.private_instance_methods(false).grep(/\Acleanup_/)

      expect(cleanups).to match_array(self.class.pruned.keys)
    end

    pruned.each_value do |label|
      it "previews the #{label.downcase}, asks, and runs the job when only they have expired (hardening-1-0-rc2/REQ-167)" do
        old = record(label, 90.days + 1.hour)
        recent = record(label, 90.days - 1.hour)

        preview = run_task("n\n")
        expect(preview).to include("#{label} to delete: 1\n", "Errors to delete: 0\n", "Cleanup cancelled")
        (self.class.pruned.values - [ label ]).each { |other| expect(preview).to include("#{other} to delete: 0\n") }
        expect([ left?(old), left?(recent) ]).to eq([ true, true ])

        expect(run_task(nil)).to include("Cleanup cancelled")
        expect(left?(old)).to be(true)

        expect(run_task("y\n")).to include("Retention cleanup complete!", "Deleted: 1 #{label.downcase}\n")
        expect([ left?(old), left?(recent) ]).to eq([ false, true ])
      end

      it "asks nothing about #{label.downcase} that haven't expired, or without retention_days (hardening-1-0-rc2/REQ-167)" do
        record(label, 90.days - 1.hour)
        expect(run_task).to include("#{label} to delete: 0\n", "No errors unseen")

        config.retention_days = nil
        old = record(label, 400.days)
        expect(run_task).to include("Nothing to delete")
        expect($stdin).not_to have_received(:gets)
        expect(left?(old)).to be(true)
      end
    end

    it "previews them all beside an expired error, and deletes what it counted (hardening-1-0-rc2/REQ-167)" do
      expired_group
      labels = self.class.pruned.values
      labels.each { |label| 2.times { |number| record(label, 100.days + number.hours) } }

      output = run_task("y\n")

      expect(output).to include("Errors to delete: 1\n", *labels.map { |label| "#{label} to delete: 2\n" })
      expect(output).to include("Deleted: 1 errors", *labels.map { |label| "Deleted: 2 #{label.downcase}\n" })
    end

    # The dashboard still shows the 30 days a gap qualifies.
    it "counts a timing gap only once it is 30 days old, as the job does (hardening-1-0-rc2/REQ-167)" do
      config.retention_days = 7
      kept = record("Event timing gaps", 29.days)
      expect(run_task).to include("Event timing gaps to delete: 0\n", "No errors unseen")

      old = record("Event timing gaps", 31.days)
      expect(run_task("y\n")).to include("Event timing gaps to delete: 1\n")
      expect([ left?(kept), left?(old) ]).to eq([ true, false ])
    end

    { "Rack Attack events" => :enable_rack_attack_tracking=, "Storm flush batches" => :enable_storm_protection= }.each do |label, setting|
      it "doesn't count #{label.downcase} while their setting is off and the job keeps them (hardening-1-0-rc2/REQ-167)" do
        config.public_send(setting, false)
        old = record(label, 100.days)
        dump = record("Diagnostic dumps", 100.days)

        expect(run_task("y\n")).to include("#{label} to delete: 0\n", "Diagnostic dumps to delete: 1\n")
        expect([ left?(old), left?(dump) ]).to eq([ true, false ])
      end
    end

    # The job logs a cleanup that fails and goes on.
    it "says how many went, not how many it counted (hardening-1-0-rc2/REQ-167)" do
      record("Diagnostic dumps", 100.days)
      allow_any_instance_of(RailsErrorDashboard::RetentionCleanupJob).to receive(:cleanup_diagnostic_dumps)

      expect(run_task("y\n")).to include("Diagnostic dumps to delete: 1\n", "Deleted: 0 diagnostic dumps\n")
    end

    # Retention may run before the host has migrated.
    it "counts none where their table isn't there (hardening-1-0-rc2/REQ-167)" do
      record("Diagnostic dumps", 100.days)
      allow(RailsErrorDashboard::DiagnosticDump).to receive(:table_exists?).and_return(false)

      expect(run_task).to include("Diagnostic dumps to delete: 0\n", "No errors unseen")
    end
  end

  # Retention may run before the host has migrated.
  it "counts no patterns where their table isn't there (hardening-1-0-rc2/REQ-114)" do
    hidden_pattern
    allow(patterns).to receive(:table_exists?).and_return(false)

    expect(run_task).to include("Hidden cascade patterns to delete: 0", "Nothing to delete")
  end
end
