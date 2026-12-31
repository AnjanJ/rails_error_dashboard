# frozen_string_literal: true

require "rails_helper"
require "tmpdir"

# hardening-1-0-rc2/REQ-176. A crash is stored under the environment that raised
# it. The import left the column empty, so a crash was in every environment's
# group and in none's filter. Every example writes real crash files.
RSpec.describe RailsErrorDashboard::Services::CrashCapture, "a crash's environment" do
  let(:config) { RailsErrorDashboard.configuration }
  let(:logs) { RailsErrorDashboard::ErrorLog }

  around do |example|
    Dir.mktmpdir("red_crash_environment") { |dir| (@dir = dir) && example.run }
  end

  before do
    RailsErrorDashboard.reset_configuration!
    config.crash_capture_path = @dir
    described_class.reset!
    described_class.enable!
    allow(RailsErrorDashboard::Services::ErrorBroadcaster).to receive(:available?).and_return(false)
  end

  after do
    described_class.reset!
    RailsErrorDashboard.reset_configuration!
  end

  def crash_in(environment)
    config.environment = environment
    error = ArgumentError.new("crashed")
    error.set_backtrace([ "app/models/crash.rb:1:in 'load'" ])
    described_class.capture!(error)
  end

  def import_in(environment)
    config.environment = environment
    described_class.import!
  end

  def file = Dir[File.join(@dir, "red_crash_*.json")].sole

  # The crash file as a version that didn't record this wrote it, or damaged.
  def rewrite
    data = JSON.parse(File.read(file))
    yield data
    File.write(file, JSON.generate(data))
  end

  def counts = logs.order(:id).pluck(:environment, :occurrence_count)

  it "is the one that crashed, not the one that imports it (hardening-1-0-rc2/REQ-176)" do
    crash_in("uat")
    expect(JSON.parse(File.read(file))["environment"]).to eq("uat")

    import_in("production")
    expect(counts).to eq([ [ "uat", 1 ] ])
  end

  it "is Rails.env when config.environment isn't set, as for every other capture (hardening-1-0-rc2/REQ-176)" do
    crash_in(nil)
    import_in(nil)
    RailsErrorDashboard::Commands::LogError.call(ArgumentError.new("live"), {})

    expect(counts).to eq([ [ Rails.env.to_s, 1 ], [ Rails.env.to_s, 1 ] ])
  end

  it "makes one group per environment, and the filter finds each (hardening-1-0-rc2/REQ-176)" do
    %w[uat production uat].each { |environment| crash_in(environment) }
    import_in("production")

    expect(counts).to contain_exactly([ "uat", 2 ], [ "production", 1 ])
    %w[uat production].each do |environment|
      found = RailsErrorDashboard::Queries::ErrorsList.call(environment: environment)
      expect(found.map(&:environment)).to eq([ environment ])
    end
  end

  it "takes over the group stored before environments were, with its count (hardening-1-0-rc2/REQ-176)" do
    crash_in("uat")
    import_in("uat")
    logs.sole.update_columns(environment: nil)

    crash_in("uat")
    import_in("uat")
    expect(counts).to eq([ [ "uat", 2 ] ])
  end

  { "names none, as before 1.0.0-rc.3" => ->(data) { data.delete("environment") },
    "names a blank one" => ->(data) { data["environment"] = " " },
    "names something that isn't text" => ->(data) { data["environment"] = { "a" => 1 } } }.each do |what, change|
    it "is the importing process's when the file #{what} (hardening-1-0-rc2/REQ-176)" do
      crash_in("uat")
      rewrite(&change)
      import_in("production")

      expect(counts).to eq([ [ "production", 1 ] ])
    end
  end

  it "fits its column, and repeats count on one group (hardening-1-0-rc2/REQ-176)" do
    2.times { crash_in("e" * 300) }
    import_in("production")

    expect(counts).to eq([ [ "e" * 64, 2 ] ])
  end

  it "is left out while the column isn't migrated (hardening-1-0-rc2/REQ-176)" do
    allow(logs).to receive(:column_names).and_return(logs.column_names - [ "environment" ])
    crash_in("uat")
    import_in("uat")

    expect(counts).to eq([ [ nil, 1 ] ])
  end

  it "is on the public API page (hardening-1-0-rc2/REQ-176)" do
    grouping = RailsErrorDashboard::Engine.root.join("docs/PUBLIC_API.md").read[/^## Grouping\n.*?(?=^## )/m].squish

    expect(grouping).to include(
      "A crash belongs to the environment that raised it, which its file records (from 1.0.0-rc.3)",
      "a file from an earlier version names none, so its crash gets the environment of the process that imports it"
    )
  end
end
