# frozen_string_literal: true

require "rails_helper"

# hardening-1-0-rc2/REQ-37: whether a resolver's or a muter's name came from
# config.dashboard_actor, kept beside the name. NULL is a name typed before
# the migration, which reads as unverified.
RSpec.describe "AddActorVerifiedToErrorLogs migration" do
  let(:migration_file) do
    Dir.glob(File.join(RailsErrorDashboard::Engine.root, "db/migrate/*_add_actor_verified_to_error_logs.rb")).first
  end
  let(:connection) { RailsErrorDashboard::ErrorLogsRecord.connection }

  def column(name)
    connection.columns(:rails_error_dashboard_error_logs).find { |c| c.name == name }
  end

  it "exists and is loadable (hardening-1-0-rc2/REQ-37)" do
    expect(migration_file).not_to be_nil
    require migration_file
    expect(defined?(AddActorVerifiedToErrorLogs)).to eq("constant")
  end

  it "adds two nullable booleans with no default, and none for the assignee (hardening-1-0-rc2/REQ-37)" do
    %w[resolved_by_verified muted_by_verified].each do |name|
      expect(column(name)).to have_attributes(type: :boolean, null: true, default: nil), "#{name} should be a nullable boolean"
    end
    expect(column("assigned_to_verified")).to be_nil
  end

  it "does nothing when run again (hardening-1-0-rc2/REQ-37)" do
    require migration_file

    expect {
      ActiveRecord::Migration.suppress_messages { AddActorVerifiedToErrorLogs.new.migrate(:up) }
    }.not_to raise_error
  end
end
