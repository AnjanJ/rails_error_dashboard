# frozen_string_literal: true

require "rails_helper"
require "rake"

# NOTE is held to what its column holds, as the dashboard's note is: 255
# characters on MySQL, any length on PostgreSQL and SQLite. A longer one ended
# the task on MySQL with the database's error (hardening-1-0-rc2/REQ-141).
RSpec.describe "rake rails_error_dashboard:diagnostic_dump", type: :task do
  before(:all) do
    Rails.application.load_tasks unless Rake::Task.task_defined?("rails_error_dashboard:diagnostic_dump")
  end

  let(:task) { Rake::Task["rails_error_dashboard:diagnostic_dump"] }
  let(:dumps) { RailsErrorDashboard::DiagnosticDump }
  let(:config) { RailsErrorDashboard.configuration }

  around do |example|
    note = ENV["NOTE"]
    enabled = config.enable_diagnostic_dump
    config.enable_diagnostic_dump = true
    example.run
  ensure
    ENV["NOTE"] = note
    config.enable_diagnostic_dump = enabled
  end

  before { allow(RailsErrorDashboard::Services::DiagnosticDumpGenerator).to receive(:call).and_return({ pid: 1 }) }

  # What it printed, what it wrote to stderr, and its exit status (0 when it
  # ran to its end).
  def run_task(note)
    ENV["NOTE"] = note
    out, err = $stdout, $stderr
    $stdout, $stderr = StringIO.new, StringIO.new
    status = 0
    begin
      task.reenable
      task.invoke
    rescue SystemExit => e
      status = e.status
    end
    [ $stdout.string, $stderr.string, status ]
  ensure
    $stdout, $stderr = out, err
  end

  def refusal(limit)
    "Note: the text is too long. The limit is #{limit} characters. Nothing was saved.\n"
  end

  it "stores a note of 255 characters whole (hardening-1-0-rc2/REQ-141)" do
    out, err, status = run_task("n" * 255)

    expect([ err, status ]).to eq([ "", 0 ])
    expect(out).to include("Diagnostic dump saved to database.")
    expect(dumps.pluck(:note)).to eq([ "n" * 255 ])
  end

  it "stores a dump without a note" do
    expect(run_task(nil).last).to eq(0)
    expect(dumps.pluck(:note)).to eq([ nil ])
  end

  if ENV["DATABASE_URL"].to_s.match?(/mysql|trilogy/)
    it "refuses a note of 256 characters with the dashboard's message, and fails (hardening-1-0-rc2/REQ-141)" do
      out, err, status = run_task("n" * 256)

      expect(err).to eq(refusal(255))
      expect(status).to eq(1)
      expect(out).not_to include("saved to database")
      expect(dumps.count).to eq(0)
    end
  else
    it "stores a note of 70,000 characters whole (hardening-1-0-rc2/REQ-141)" do
      expect(run_task("n" * 70_000).last).to eq(0)
      expect(dumps.pluck(:note)).to eq([ "n" * 70_000 ])
    end
  end

  # The column says, not the adapter: the same on every database.
  it "reads the limit from the column (hardening-1-0-rc2/REQ-141)" do
    column = SimpleDelegator.new(dumps.columns_hash["note"])
    column.define_singleton_method(:limit) { 40 }
    allow(dumps).to receive(:columns_hash).and_return(dumps.columns_hash.merge("note" => column))

    expect(run_task("n" * 41)).to eq([ "", refusal(40), 1 ])
    expect(run_task("n" * 40).last).to eq(0)
    expect(dumps.pluck(:note)).to eq([ "n" * 40 ])
  end
end
