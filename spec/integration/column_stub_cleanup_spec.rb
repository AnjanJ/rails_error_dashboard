# frozen_string_literal: true

require "rails_helper"

# hardening-1-0-rc2/REQ-107. An example that pretends a column isn't migrated
# stubs a model's column_names, and Rails builds caches from column_names:
# ActiveRecord's attributes_builder keeps every attribute column_names didn't
# list as a default on every record loaded after it. Built under the stub,
# that cache outlived it, and two columns appeared on records that never
# selected them (latest_group_by_type_spec.rb:93 after audit_actor_spec's
# pre-migration example, seeds 63752 and 50647 on main, 2026-12-27).
# stub_column_names (spec/support/column_stubs.rb) throws those caches away
# once the stub is gone.
RSpec.describe "Stubbing a model's columns", order: :defined do
  let(:marks) { %w[resolved_by_verified muted_by_verified] }
  let(:application) { create(:application) }

  # Loading is what builds attributes_builder; a new record doesn't use it.
  it "loads a record while two columns are hidden, as a pre-migration example does" do
    RailsErrorDashboard::ErrorLog.reset_column_information
    stub_column_names(RailsErrorDashboard::ErrorLog, without: marks)

    id = create(:error_log, application: application).id
    RailsErrorDashboard::ErrorLog.find(id)

    expect(RailsErrorDashboard::ErrorLog.column_names & marks).to be_empty
  end

  it "leaves the next example's records with only the columns they select" do
    create(:error_log, application: application)

    loaded = RailsErrorDashboard::ErrorLog.select(:id, :error_type).first

    expect(loaded.attributes.keys).to match_array(%w[id error_type])
  end

  it "is the only way the specs stub a model's columns" do
    root = RailsErrorDashboard::Engine.root
    raw = Dir.glob(root.join("spec/**/*_spec.rb")).select { |path| File.read(path).match?(/receive\(:column_names\)/) }

    expect(raw.map { |path| Pathname(path).relative_path_from(root).to_s }).to be_empty
  end
end
