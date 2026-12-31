# frozen_string_literal: true

require "rails_helper"
require "tmpdir"

# hardening-1-0-rc2/REQ-174. Every capture route gives a row its error_hash.
# Only a row the host's own code inserts without one is hashed by ErrorLog's
# callback, which reads a path from its last app/ on.
RSpec.describe "What the public API page says about a row inserted without a hash" do
  let(:application) { create(:application) }

  def inserted(file, line)
    RailsErrorDashboard::ErrorLog.create!(application: application, error_type: "ArgumentError", message: "no total",
      backtrace: "#{file}:#{line}:in 'total'", occurred_at: line.days.ago)
  end

  it "says it is grouped by the older rule, and what that merges (hardening-1-0-rc2/REQ-174)" do
    grouping = RailsErrorDashboard::Engine.root.join("docs/PUBLIC_API.md").read[/^## Grouping\n.*?(?=^## )/m].squish

    expect(grouping).to include(
      "A row your own code inserts with `ErrorLog.create!` and no `error_hash` is grouped by an older rule",
      "reads each path from its last `app/` on",
      "an engine's `app/models/invoice.rb` counts as your app's file of that name"
    )
  end

  it "is right about the engine's file and the app's (hardening-1-0-rc2/REQ-174)" do
    engine = inserted("/srv/shop/engines/bill/app/models/invoice.rb", 1)
    host = inserted("/srv/shop/app/models/invoice.rb", 2)
    other = inserted("/srv/shop/app/models/receipt.rb", 3)

    expect(engine.error_hash).to eq(host.error_hash)
    expect(other.error_hash).not_to eq(host.error_hash)
  end
end

# hardening-1-0-rc2/REQ-174. A crash is hashed from its file on the next boot, by
# ErrorHashGenerator.from_attributes, not by the default recipe.
# spec/services/crash_capture_engines_spec.rb has every engine layout.
RSpec.describe "What the public API page says about how a crash is grouped" do
  let(:logs) { RailsErrorDashboard::ErrorLog }

  around do |example|
    Dir.mktmpdir([ "red-crash-docs-", "z" ]) do |tmp|
      @root = File.join(File.realpath(tmp), "shop")
      example.run
    end
  end

  before do
    RailsErrorDashboard.reset_configuration!
    RailsErrorDashboard.configuration.crash_capture_path = File.join(@root, "crashes")
    FileUtils.mkdir_p(@root)
    allow(Rails).to receive(:root).and_return(Pathname.new(@root))
    allow(RailsErrorDashboard::Services::ErrorBroadcaster).to receive(:available?).and_return(false)
    RailsErrorDashboard::Services::CrashCapture.enable!
  end

  after do
    RailsErrorDashboard::Services::CrashCapture.reset!
    RailsErrorDashboard.reset_configuration!
  end

  def crash(*files, message: "crashed", line: 3)
    error = ArgumentError.new(message)
    error.set_backtrace(files.map { |file| "#{@root}/#{file}:#{line}:in 'total'" })
    RailsErrorDashboard::Services::CrashCapture.capture!(error)
    RailsErrorDashboard::Services::CrashCapture.import!
  end

  def counts = logs.order(:id).pluck(:occurrence_count)

  it "names its parts, the engine, the older form and custom_fingerprint (hardening-1-0-rc2/REQ-174)" do
    grouping = RailsErrorDashboard::Engine.root.join("docs/PUBLIC_API.md").read[/^## Grouping\n.*?(?=^## )/m].squish

    expect(grouping).to include(
      "A crash that `enable_crash_capture` imports on the next boot has a recipe of its own",
      "its first three frames outside gems and Ruby's library",
      "An engine's frame keeps the engine's name (from 1.0.0-rc.3)",
      "looks for one under the form used before 1.0.0-rc.3",
      "unless your app has a file of the name that form gave the engine's",
      "`custom_fingerprint` isn't called for a crash"
    )
  end

  it "is right about the three frames, the line number and the message (hardening-1-0-rc2/REQ-174)" do
    crash("app/a.rb", "app/b.rb", "app/c.rb", "app/d.rb", message: "order 12345")
    crash("app/a.rb", "app/b.rb", "app/c.rb", "app/e.rb", message: "order 67890", line: 9)
    expect(counts).to eq([ 2 ])

    crash("app/a.rb", "app/b.rb", "app/x.rb", "app/d.rb", message: "order 12345")
    expect(counts).to eq([ 2, 1 ])
  end

  it "is right about the engine's name and the older form (hardening-1-0-rc2/REQ-174)" do
    older = RailsErrorDashboard::Services::ErrorHashGenerator.from_attributes(
      error_type: "ArgumentError", message: "crashed", backtrace: "app/x.rb:3:in 'total'",
      application_id: RailsErrorDashboard::Commands::FindOrCreateApplication.call.id
    )
    crash("app/x.rb")
    group = logs.sole
    expect(group.error_hash).to eq(older)

    crash("engines/bill/app/x.rb")
    expect(counts).to eq([ 2 ])
    expect(group.reload.error_hash).not_to eq(older)

    group.update_columns(error_hash: older)
    FileUtils.mkdir_p(File.join(@root, "app"))
    File.write(File.join(@root, "app/x.rb"), "")
    crash("engines/bill/app/x.rb")
    expect(counts).to eq([ 2, 1 ])
  end

  it "is right that custom_fingerprint isn't called (hardening-1-0-rc2/REQ-174)" do
    calls = 0
    RailsErrorDashboard.configuration.custom_fingerprint = ->(*) { (calls += 1) && "one group" }
    crash("app/a.rb")
    crash("app/b.rb")

    expect(calls).to eq(0)
    expect(counts).to eq([ 1, 1 ])
  end
end
