# frozen_string_literal: true

require "rails_helper"
require "tmpdir"

# An engine's app/models/x.rb and the host's own were hashed as one file, so
# their crashes with the same class and message shared a group
# (hardening-1-0-rc2/REQ-171). Every example writes real crash files.
RSpec.describe RailsErrorDashboard::Services::CrashCapture, "an engine's app/ file" do
  let(:logs) { RailsErrorDashboard::ErrorLog }
  let(:generator) { RailsErrorDashboard::Services::ErrorHashGenerator }
  let(:application) { RailsErrorDashboard::Commands::FindOrCreateApplication.call }
  let(:file) { "app/models/invoice.rb" }

  around do |example|
    # The "z" keeps the name's random part from reading as a commit id.
    Dir.mktmpdir([ "red-engine-", "z" ]) do |tmp|
      @machine = File.realpath(tmp)
      example.run
    end
  end

  before do
    RailsErrorDashboard.reset_configuration!
    RailsErrorDashboard.configuration.crash_capture_path = File.join(@machine, "crashes")
    allow(RailsErrorDashboard::Services::ErrorBroadcaster).to receive(:available?).and_return(false)
    described_class.enable!
  end

  after do
    described_class.reset!
    RailsErrorDashboard.reset_configuration!
  end

  def add(*paths)
    paths.each do |path|
      full = File.join(@machine, path)
      FileUtils.mkdir_p(File.dirname(full))
      File.write(full, "")
    end
  end

  def run_as(root)
    FileUtils.mkdir_p(File.join(@machine, root))
    allow(Rails).to receive(:root).and_return(Pathname.new(File.join(@machine, root)))
  end

  # The app at `root` dies at those files, and its next boot imports it.
  def crash(root, *paths, boot: root)
    run_as(root)
    error = ArgumentError.new("crashed").tap { |e| e.set_backtrace(paths.map { "#{@machine}/#{_1}:3:in 'total'" }) }
    described_class.capture!(error)
    run_as(boot)
    described_class.import!
  end

  # The hash 1.0.0-rc.2 gave a crash in those files, spelled out.
  def rc2_hash(*files)
    frames = files.map { "#{_1}:total" }.join("|")
    generator.complete(Digest::SHA256.hexdigest("ArgumentError|crashed|#{frames}")[0..15], application.id)
  end

  def rc2_group(*files)
    logs.create!(application_id: application.id, error_type: "ArgumentError", message: "crashed", platform: "crash_capture",
      backtrace: files.map { "#{_1}:3:in 'total'" }.join("\n"), error_hash: rc2_hash(*files),
      occurred_at: 1.hour.ago, last_seen_at: 1.hour.ago, occurrence_count: 1)
  end

  def counts = logs.order(:id).pluck(:id, :occurrence_count)

  # The app's directory => the engine's
  layouts = {
    "in the app" => %w[shop shop/engines/bill],
    "in the app, in gems/" => %w[shop shop/gems/bill],
    "beside the app" => %w[mono/apps/web mono/engines/bill],
    "beside the app, in gems/" => %w[mono/apps/web mono/gems/bill],
    "beside the app in a release" => %w[releases/7/apps/web releases/7/engines/bill]
  }

  layouts.each do |where, (root, engine)|
    describe where do
      before { add("#{engine}/#{file}") }

      it "makes two groups with the host's file of the same name, whose hash is as it was (hardening-1-0-rc2/REQ-171)" do
        add("#{root}/#{file}")
        [ root, engine, root, engine ].each { |directory| crash(root, "#{directory}/#{file}") }

        expect(logs.order(:id).pluck(:occurrence_count)).to eq([ 2, 2 ])
        expect(logs.order(:id).first.error_hash).to eq(rc2_hash(file))
      end

      it "leaves a group from before to the host's file, whichever crashes first (hardening-1-0-rc2/REQ-171)" do
        add("#{root}/#{file}")
        group = rc2_group(file)
        [ engine, root, engine ].each { |directory| crash(root, "#{directory}/#{file}") }

        expect(counts).to eq([ [ group.id, 2 ], [ logs.maximum(:id), 2 ] ])
        expect(group.reload.error_hash).to eq(rc2_hash(file))
      end

      it "keeps its group from before when the host has no such file (hardening-1-0-rc2/REQ-171)" do
        group = rc2_group(file)
        2.times { crash(root, "#{engine}/#{file}") }

        expect(counts).to eq([ [ group.id, 3 ] ])
        expect(group.reload.error_hash).not_to eq(rc2_hash(file))
      end

      it "keeps the host's group when the engine is only further down (hardening-1-0-rc2/REQ-171)" do
        add("#{root}/app/jobs/bill_job.rb")
        group = rc2_group("app/jobs/bill_job.rb", file)
        2.times { crash(root, "#{root}/app/jobs/bill_job.rb", "#{engine}/#{file}") }

        expect(counts).to eq([ [ group.id, 3 ] ])
      end
    end
  end

  # A release directory's are in spec/integration/release_directory_spec.rb.
  describe "its lib/ file, beside the app" do
    let(:file) { "lib/client.rb" }

    { "in any directory" => "mono", "in Docker's /usr/src/app" => "usr/src/app" }.each do |where, directory|
      it "makes two groups with the host's file of the same name, whose hash is as it was, #{where} (hardening-1-0-rc2/REQ-171)" do
        root, engine = "#{directory}/apps/web", "#{directory}/engines/bill"
        add("#{root}/#{file}", "#{engine}/#{file}")
        [ root, engine, root, engine ].each { |from| crash(root, "#{from}/#{file}") }

        expect(logs.order(:id).pluck(:occurrence_count)).to eq([ 2, 2 ])
        expect(logs.order(:id).first.error_hash).to eq(rc2_hash(file))
      end
    end

    it "leaves a group from before to the host's file, whichever crashes first (hardening-1-0-rc2/REQ-171)" do
      add("mono/apps/web/#{file}")
      group = rc2_group(file)
      %w[engines/bill apps/web engines/bill].each { |from| crash("mono/apps/web", "mono/#{from}/#{file}") }

      expect(counts).to eq([ [ group.id, 2 ], [ logs.maximum(:id), 2 ] ])
      expect(group.reload.error_hash).to eq(rc2_hash(file))
    end

    it "keeps its group from before when the host has no such file (hardening-1-0-rc2/REQ-171)" do
      group = rc2_group(file)
      2.times { crash("mono/apps/web", "mono/engines/bill/#{file}") }

      expect(counts).to eq([ [ group.id, 3 ] ])
      expect(group.reload.error_hash).not_to eq(rc2_hash(file))
    end

    it "keeps the host's hash when its frame came through current/, in a lib/ below lib/ too (hardening-1-0-rc2/REQ-171)" do
      add("releases/1/#{file}", "releases/1/lib/pay/lib/api.rb")
      File.symlink(File.join(@machine, "releases/1"), File.join(@machine, "current"))
      { file => file, "lib/pay/lib/api.rb" => "lib/api.rb" }.each do |path, hashed|
        crash("releases/1", "current/#{path}")
        expect(logs.order(:id).last.error_hash).to eq(rc2_hash(hashed))
      end
    end
  end

  it "tells two engines apart, and an engine's file in an app/ below its own app/ (hardening-1-0-rc2/REQ-171)" do
    paths = %w[engines/bill/app/x.rb engines/pay/app/x.rb engines/bill/app/js/app/x.rb engines/pay/app/js/app/x.rb]
    paths.each { |path| 2.times { crash("shop", "shop/#{path}") } }

    expect(logs.pluck(:occurrence_count)).to eq([ 2, 2, 2, 2 ])
  end

  it "keeps the hash of every file in the host's own app/ (hardening-1-0-rc2/REQ-171)" do
    { "app/models/a.rb" => "app/models/a.rb", "app/js/app/b.rb" => "app/b.rb" }.each do |path, hashed|
      crash("shop", "shop/#{path}")
      expect(logs.order(:id).last.error_hash).to eq(rc2_hash(hashed))
    end
  end

  # build-411 isn't a name RED knows for a release's, and the second engine is
  # deployed on its own.
  it "is one group across deploys for an engine beside the app, whatever a deploy's directory is called (hardening-1-0-rc2/REQ-147, hardening-1-0-rc2/REQ-171)" do
    [ 411, 412 ].each { |build| crash("build-#{build}/apps/web", "build-#{build}/engines/bill/#{file}") }
    %w[20261230101010 20261231101010].each do |release|
      crash("web", "bill/releases/#{release}/app/models/shared.rb")
    end

    expect(logs.pluck(:occurrence_count)).to eq([ 2, 2 ])
  end

  it "keeps the host's hash when its frame came through current/, before and after current/ moved (hardening-1-0-rc2/REQ-171)" do
    add("releases/1/#{file}", "releases/2/#{file}")
    current = File.join(@machine, "current")
    %w[1 2].each do |target|
      FileUtils.rm_f(current)
      File.symlink(File.join(@machine, "releases", target), current)
      crash("releases/1", "current/#{file}", boot: "releases/2")
    end

    expect(logs.pluck(:error_hash, :occurrence_count)).to eq([ [ rc2_hash(file), 2 ] ])
  end

  it "keeps the host's hash when Rails.root is set to a symlink (hardening-1-0-rc2/REQ-171)" do
    add("build-1/#{file}")
    File.symlink(File.join(@machine, "build-1"), File.join(@machine, "current"))
    crash("current", "build-1/#{file}")

    expect(logs.sole.error_hash).to eq(rc2_hash(file))
  end

  it "imports a crash whose frames' paths can't be looked up (hardening-1-0-rc2/REQ-171)" do
    allow(File).to receive(:realpath).and_call_original
    allow(File).to receive(:realpath).with(a_string_ending_with("/odd")).and_raise(ArgumentError, "odd")
    crash("shop", "odd/#{file}", "#{"x" * 5_000}/#{file}")

    expect(logs.count).to eq(1)
    expect(Dir.children(RailsErrorDashboard.configuration.crash_capture_path)).to eq([])
  end
end
