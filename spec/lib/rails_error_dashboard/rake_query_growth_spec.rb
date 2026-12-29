# frozen_string_literal: true

require "rails_helper"
require "rake"

# hardening-1-0-rc2/REQ-98, for the rake tasks that walk rows. Two of them
# wrote one UPDATE for every row they changed, and app_stats counted an
# application's errors again for every platform it printed.
RSpec.describe "Rake task query growth" do
  before(:all) { Rails.application.load_tasks unless Rake::Task.task_defined?("rails_error_dashboard:verify") }

  # Runs the task and returns what it printed.
  def run_task(name)
    task = Rake::Task["rails_error_dashboard:#{name}"]
    task.reenable
    original = $stdout
    $stdout = StringIO.new
    task.invoke
    $stdout.string
  ensure
    $stdout = original
  end

  # The UPDATEs of a run on one model's table.
  def updates_of(run, model)
    run.statements.grep(/\A\s*UPDATE \W?#{model.table_name}\W/)
  end

  describe "rails_error_dashboard:digest_session_ids" do
    let(:occurrences) { RailsErrorDashboard::ErrorOccurrence }
    let(:filter) { RailsErrorDashboard::Services::SensitiveDataFilter }
    let(:error_log) { create(:error_log) }

    # `count` occurrences shared between two raw session ids.
    def occurrences_of_two_sessions(count, tag)
      sessions = [ "#{tag}1".ljust(32, "a"), "#{tag}2".ljust(32, "b") ]
      Array.new(count) { |index| create(:error_occurrence, error_log: error_log, session_id: sessions[index % 2]) }
      sessions
    end

    it "writes once a session, for 3 occurrences of two sessions and for 9" do
      small_sessions = occurrences_of_two_sessions(3, "s")
      small_output = nil
      small = QueryGrowth.measure { small_output = run_task("digest_session_ids") }

      large_sessions = occurrences_of_two_sessions(9, "l")
      large_output = nil
      large = QueryGrowth.measure { large_output = run_task("digest_session_ids") }

      expect(updates_of(small, occurrences).size).to eq(2)
      expect(updates_of(large, occurrences).size).to eq(2)
      expect(QueryGrowth.lookup_difference(small, large)).to eq([])
      expect(small_output).to include("Session IDs digested: 3")
      expect(large_output).to include("Session IDs digested: 9")
      expect(occurrences.pluck(:session_id).tally).to eq(
        filter.digest_session_id(small_sessions[0]) => 2, filter.digest_session_id(small_sessions[1]) => 1,
        filter.digest_session_id(large_sessions[0]) => 5, filter.digest_session_id(large_sessions[1]) => 4
      )
    end

    it "counts every occurrence of a session it can't digest, and leaves them as they are" do
      sessions = occurrences_of_two_sessions(5, "f")
      allow(filter).to receive(:digest_session_id).and_call_original
      allow(filter).to receive(:digest_session_id).with(sessions[0]).and_return(nil)

      output = run_task("digest_session_ids")

      expect(output).to include("Session IDs digested: 2")
      expect(output).to include("Could not be digested (left unchanged): 3")
      expect(occurrences.where(session_id: sessions[0]).count).to eq(3)
    end
  end

  describe "the environment backfill" do
    let(:logs) { RailsErrorDashboard::ErrorLog }
    let(:backfill) { RailsErrorDashboard::Commands::BackfillEnvironments }
    let!(:application) { create(:application) }

    def legacy(rails_env, **attributes)
      create(:error_log, application: application, environment: nil,
             environment_info: { rails_env: rails_env }.to_json, **attributes)
    end

    it "writes one UPDATE an environment, for 3 rows and for 9" do
      3.times { |index| legacy(%w[production staging][index % 2]) }
      small = QueryGrowth.measure { expect(backfill.call).to eq(updated: 3, left: 0) }

      9.times { |index| legacy(%w[production staging][index % 2]) }
      large = QueryGrowth.measure { expect(backfill.call).to eq(updated: 9, left: 0) }

      expect(updates_of(small, logs).size).to eq(2)
      expect(updates_of(large, logs).size).to eq(2)
      expect(QueryGrowth.lookup_difference(small, large)).to eq([])
      expect(logs.group(:environment).count).to eq("production" => 7, "staging" => 5)
    end

    it "writes one UPDATE an environment in every batch of rows" do
      8.times { |index| legacy(%w[production staging][index % 2]) }

      run = QueryGrowth.measure { expect(backfill.call(batch_size: 4)).to eq(updated: 8, left: 0) }

      # Two batches of 4 rows, two environments in each.
      expect(updates_of(run, logs).size).to eq(4)
    end

    # Pre-0.12 history, reopened, keeps group_window NULL, so an open error
    # with no environment and an open "production" twin are two identities to
    # the unique index until the backfill gives the first one "production"
    # (REQ-81). The index then refuses the UPDATE of the whole environment.
    it "falls back to a row at a time for an environment whose UPDATE the unique index refuses" do
      twin = create(:error_log, application: application, error_hash: "rake-growth-twin", resolved: false, environment: "production")
      colliding = legacy("production", error_hash: "rake-growth-twin", resolved: false)
      [ twin, colliding ].each { |row| row.update_columns(group_window: nil) }
      others = Array.new(2) { legacy("production") }
      staging = Array.new(3) { legacy("staging") }

      run = QueryGrowth.measure { expect(backfill.call).to eq(updated: 5, left: 1) }

      expect(colliding.reload.environment).to be_nil
      expect(others.map { |row| row.reload.environment }).to eq(%w[production production])
      expect(staging.map { |row| row.reload.environment }).to eq(%w[staging staging staging])
      # production: the refused UPDATE, then one for each of its 3 rows. staging: one.
      expect(updates_of(run, logs).size).to eq(5)
    end

    it "tries a refused row once when it is the only one of its environment" do
      twin = create(:error_log, application: application, error_hash: "rake-growth-twin", resolved: false, environment: "production")
      colliding = legacy("production", error_hash: "rake-growth-twin", resolved: false)
      [ twin, colliding ].each { |row| row.update_columns(group_window: nil) }

      run = QueryGrowth.measure { expect(backfill.call).to eq(updated: 0, left: 1) }

      expect(updates_of(run, logs).size).to eq(1)
    end
  end

  describe "rails_error_dashboard:backfill_application" do
    let(:logs) { RailsErrorDashboard::ErrorLog }

    around do |example|
      saved = ENV["APP_NAME"]
      ENV["APP_NAME"] = "Backfilled"
      example.run
    ensure
      saved ? ENV["APP_NAME"] = saved : ENV.delete("APP_NAME")
    end

    before { allow($stdin).to receive(:gets).and_return("y\n") }

    # application_id has been NOT NULL since the migration that followed the
    # column, so a row without one can't be made here. The task's scope for
    # such rows is pointed at the rows of one error type instead; what the
    # task does with the rows it finds is its own.
    def orphans(count, error_type)
      count.times { create(:error_log, error_type: error_type) }
      allow(logs).to receive(:where).and_wrap_original do |original, *args, **options|
        conditions = args.first.is_a?(Hash) ? args.first : options
        conditions == { application_id: nil } ? original.call(error_type: error_type) : original.call(*args, **options)
      end
    end

    it "writes one UPDATE for its rows, for 3 rows and for 9" do
      orphans(3, "OrphanA")
      small_output = nil
      small = QueryGrowth.measure { small_output = run_task("backfill_application") }

      orphans(9, "OrphanB")
      large_output = nil
      large = QueryGrowth.measure { large_output = run_task("backfill_application") }

      expect(updates_of(small, logs).size).to eq(1)
      expect(updates_of(large, logs).size).to eq(1)
      expect(small_output).to include("Processed: 3 errors")
      expect(large_output).to include("Processed: 9 errors")
      backfilled = RailsErrorDashboard::Application.find_by!(name: "Backfilled")
      expect(logs.where(application_id: backfilled.id).group(:error_type).count).to eq("OrphanA" => 3, "OrphanB" => 9)
    end

    # Found while writing the example above: with an elapsed time that rounds
    # to 0.0 the rate was Infinity, and rounding it raised FloatDomainError
    # after every row had been written.
    it "finishes, without a rate, when the backfill takes no measurable time" do
      orphans(3, "OrphanD")

      output = freeze_time { run_task("backfill_application") }

      expect(output).to include("Backfill complete!", "Processed: 3 errors", "Time elapsed: 0.0 seconds")
      expect(output).not_to include("Rate:")
    end

    it "prints the rate when the backfill took a measurable time" do
      orphans(4, "OrphanE")
      # Two seconds pass while the rows are written.
      subscription = ActiveSupport::Notifications.subscribe("sql.active_record") do |*, payload|
        travel 2.seconds if payload[:sql].match?(/\A\s*UPDATE \W?#{logs.table_name}\W/)
      end

      output = freeze_time { run_task("backfill_application") }

      expect(output).to include("Processed: 4 errors", "Time elapsed: 2.0 seconds", "Rate: 2 errors/sec")
    ensure
      ActiveSupport::Notifications.unsubscribe(subscription)
    end

    it "changes nothing when the answer is not yes" do
      orphans(3, "OrphanC")
      allow($stdin).to receive(:gets).and_return("n\n")

      run = QueryGrowth.measure { expect(run_task("backfill_application")).to include("Backfill cancelled") }

      expect(updates_of(run, logs)).to eq([])
    end
  end

  describe "rails_error_dashboard:app_stats" do
    let(:logs) { RailsErrorDashboard::ErrorLog }

    def application_with_platforms(name, platforms)
      application = create(:application, name: name)
      platforms.each_with_index do |platform, index|
        (index + 1).times { create(:error_log, application: application, platform: platform, resolved: index.zero?, status: index.zero? ? "resolved" : "new") }
      end
      application
    end

    around do |example|
      saved = ENV.to_h.slice("APP_ID", "APP_NAME")
      example.run
    ensure
      ENV.delete("APP_ID")
      ENV.delete("APP_NAME")
      ENV.update(saved)
    end

    def stats_for(application)
      ENV["APP_NAME"] = application.name
      output = nil
      run = QueryGrowth.measure { output = run_task("app_stats") }
      [ run, output ]
    end

    it "asks the same of the database for an application with 2 platforms and one with 5" do
      small, small_output = stats_for(application_with_platforms("Two platforms", %w[iOS Android]))
      large, large_output = stats_for(application_with_platforms("Five platforms", %w[iOS Android Web API Desktop]))

      expect(QueryGrowth.lookup_difference(small, large)).to eq([])
      expect(small_output).to include("Total: 3", "Unresolved: 2", "Resolved: 1", "Resolution Rate: 33.3%",
                                      "Android: 2 (66.7%)", "iOS: 1 (33.3%)")
      expect(large_output).to include("Total: 15", "Unresolved: 14", "Resolved: 1", "Resolution Rate: 6.7%",
                                      "Desktop: 5 (33.3%)", "API: 4 (26.7%)", "Web: 3 (20.0%)", "Android: 2 (13.3%)", "iOS: 1 (6.7%)")
    end

    it "counts the application's errors once, and reads its recent errors once" do
      run, output = stats_for(application_with_platforms("Counted", %w[iOS Android Web]))

      total = QueryGrowth.shape(logs.where(application_id: 1).select("COUNT(*)").to_sql)
      expect(run.lookups_by_shape.select { |shape, _| shape.delete("`\"") == total.delete("`\"") }.values).to eq([ 1 ])
      # The five recent errors are loaded and printed, not first asked about.
      expect(run.lookups.grep(/\ASELECT 1 AS one/i)).to eq([])
      expect(output.scan(/^  • /).size).to eq(5)
    end

    it "prints the same for an application with no errors" do
      _, output = stats_for(create(:application, name: "Empty"))

      expect(output).to include("Total: 0", "Resolution Rate: N/A", "No errors logged yet")
      expect(output).not_to include("PLATFORM BREAKDOWN", "RECENT ERRORS")
    end
  end
end
