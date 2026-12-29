# frozen_string_literal: true

require "rails_helper"
require "open3"
require "json"

# hardening-1-0-rc2/REQ-102. RED's models run the same statements whatever
# `load_defaults` the host is on.
#
# Rails chooses how a required `belongs_to` is validated when the association
# is defined, from `active_record.belongs_to_required_validates_foreign_key`.
# `load_defaults 7.1` turns it off; a host on older defaults has it on, and
# there the parent's presence is validated on every save, by loading it.
# Measured 2026-12-26 before the fix: one more SELECT for a recurring
# capture, for each row of a batch action and for each group a storm flush
# reopened. RED's models validate as under current defaults for every host
# (ErrorLogsRecord.belongs_to).
RSpec.describe "A host on older load_defaults" do
  PROBE = File.expand_path("../fixtures/host_load_defaults_probe.rb", __dir__)

  # The probe's report for one boot of the dummy app, in a process of its own.
  def probe(mode)
    env = { "DATABASE_URL" => nil, "RAILS_ENV" => "test" }
    output, status = Bundler.with_original_env { Open3.capture2e(env, RbConfig.ruby, "-S", "bundle", "exec", "ruby", PROBE, mode) }
    raise "the #{mode} probe failed:\n#{output.lines.last(15).join}" unless status.success?

    JSON.parse(output.lines.last)
  end

  before(:all) do
    @old = probe("old")
    @new = probe("new")
  end

  let(:operations) { @new.keys - %w[mode validates_foreign_key reopened resolved] }

  it "boots the two probes with the setting on and off" do
    expect(@old).to include("mode" => "old", "validates_foreign_key" => true)
    expect(@new).to include("mode" => "new", "validates_foreign_key" => false)
  end

  it "reads the same rows for every operation as a host on current defaults" do
    expect(operations.size).to eq(9)
    differing = operations.reject { |operation| @old[operation] == @new[operation] }

    expect(differing.to_h { |operation| [ operation, { "old" => @old[operation], "new" => @new[operation] } ] }).to eq({})
  end

  it "does the same work in both" do
    expect(@old.slice("reopened", "resolved")).to eq("reopened" => 3, "resolved" => 6)
    expect(@new.slice("reopened", "resolved")).to eq("reopened" => 3, "resolved" => 6)
  end

  it "reads no application for a batch action, and one for a capture" do
    expect(@old["batch resolve of 5"]).to eq("error_logs" => 1)
    expect(@old["a recurring error"]["applications"]).to eq(1)
  end

  # What the validation still does, in this process.
  describe "a required parent" do
    let(:error) { create(:error_log) }

    it "is still required: an error with no application is not valid" do
      orphan = RailsErrorDashboard::ErrorLog.new(error.attributes.except("id", "application_id"))

      expect(orphan).not_to be_valid
      expect(orphan.errors[:application]).to eq([ "must exist" ])
    end

    it "is checked when its key changes: an application that isn't there is refused" do
      error.application_id = RailsErrorDashboard::Application.maximum(:id) + 1_000

      expect(error).not_to be_valid
      expect(error.errors[:application]).to eq([ "must exist" ])
    end

    it "is not read again when the row is saved with its key unchanged" do
      loaded = RailsErrorDashboard::ErrorLog.find(error.id)

      run = QueryGrowth.measure { loaded.update!(resolution_comment: "unchanged key") }

      expect(run.lookups).to eq([])
    end

    it "is required of every model that names one, and of none that calls it optional" do
      required = {
        RailsErrorDashboard::ErrorLog => %i[application], RailsErrorDashboard::ErrorComment => %i[error_log],
        RailsErrorDashboard::ErrorOccurrence => %i[error_log], RailsErrorDashboard::ErrorOccurrenceContext => %i[error_occurrence error_log],
        RailsErrorDashboard::CascadePattern => %i[parent_error child_error], RailsErrorDashboard::DiagnosticDump => %i[application]
      }
      optional = {
        RailsErrorDashboard::EventCount => %i[error_log], RailsErrorDashboard::MissingTranslation => %i[application],
        RailsErrorDashboard::SwallowedException => %i[application], RailsErrorDashboard::RackAttackEvent => %i[application]
      }
      presence = ->(model, name) { model.validators_on(name).grep(ActiveRecord::Validations::PresenceValidator) }

      required.each { |model, names| names.each { |name| expect(presence.call(model, name).size).to eq(1), "#{model}##{name}" } }
      optional.each { |model, names| names.each { |name| expect(presence.call(model, name)).to eq([]), "#{model}##{name}" } }
      # And none is left out of the two lists.
      # RED's own models only: `descendants` also holds any subclass another
      # example made of one, for as long as Ruby keeps it.
      models = RailsErrorDashboard::ErrorLogsRecord.descendants.select do |model|
        model.name.to_s.start_with?("RailsErrorDashboard::") && model.name.safe_constantize.equal?(model)
      end
      named = models.flat_map do |model|
        model.reflect_on_all_associations(:belongs_to).reject { |association| association.name == :user }.map { |association| [ model, association.name ] }
      end
      expect(named).to match_array((required.to_a + optional.to_a).flat_map { |model, names| names.map { |name| [ model, name ] } })
    end
  end
end
