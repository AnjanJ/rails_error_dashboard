# frozen_string_literal: true

require "rails_helper"
require "rake"

RSpec.describe RailsErrorDashboard::Commands::BackfillEnvironments do
  let!(:application) { create(:application) }

  def legacy(environment_info:, environment: nil)
    create(:error_log, application: application, environment: environment,
           environment_info: environment_info&.to_json)
  end

  it "fills environment from environment_info.rails_env where it is NULL" do
    row = legacy(environment_info: { rails_env: "production", ruby_version: "3.4.5" })
    expect(described_class.call).to eq(updated: 1, left: 0)
    expect(row.reload.environment).to eq("production")
  end

  it "leaves rows without a rails_env untouched and still counts nothing for them" do
    no_info = legacy(environment_info: nil)
    no_env = legacy(environment_info: { ruby_version: "3.4.5" })
    expect(described_class.call).to eq(updated: 0, left: 0)
    expect(no_info.reload.environment).to be_nil
    expect(no_env.reload.environment).to be_nil
  end

  it "never overwrites a row that already has an environment" do
    row = legacy(environment_info: { rails_env: "production" }, environment: "staging")
    described_class.call
    expect(row.reload.environment).to eq("staging")
  end

  it "survives malformed environment_info JSON" do
    row = create(:error_log, application: application, environment: nil, environment_info: "{not json")
    expect { described_class.call }.not_to raise_error
    expect(row.reload.environment).to be_nil
  end

  it "truncates to the column limit" do
    row = legacy(environment_info: { rails_env: "e" * 80 })
    described_class.call
    expect(row.reload.environment.length).to eq(64)
  end

  # Pre-0.12 history, reopened, keeps group_window NULL. An open
  # NULL-environment error and an open "production" twin are two identities to
  # the unique index, until the backfill gives the first one "production".
  context "when an open error with the same group already has that environment" do
    def open_group(environment:, environment_info: nil)
      row = create(:error_log, application: application, error_hash: "backfill-twin-hash", resolved: false,
                   environment: environment, environment_info: environment_info&.to_json)
      row.update_columns(group_window: nil)
      row
    end

    let!(:twin) { open_group(environment: "production") }
    let!(:colliding) { open_group(environment: nil, environment_info: { rails_env: "production" }) }
    let!(:other) { legacy(environment_info: { rails_env: "staging" }) }

    it "leaves that error as it is, fills in the rest, and says how many it left (hardening-1-0-rc2/REQ-81)" do
      result = nil
      expect { result = described_class.call }.not_to raise_error

      expect(result).to eq(updated: 1, left: 1)
      expect(colliding.reload.environment).to be_nil
      expect(other.reload.environment).to eq("staging")
      expect(twin.reload.environment).to eq("production")
    end

    it "prints both counts from the rake task (hardening-1-0-rc2/REQ-81)" do
      Rails.application.load_tasks unless Rake::Task.task_defined?("rails_error_dashboard:backfill_environments")
      task = Rake::Task["rails_error_dashboard:backfill_environments"]
      task.reenable

      output = StringIO.new
      original = $stdout
      begin
        $stdout = output
        task.invoke
      ensure
        $stdout = original
      end

      expect(output.string).to include("backfilled environment on 1 error log(s)")
      expect(output.string).to include("left 1 error log(s) as they are: an open error with the same group already has that environment")
    end
  end
end
