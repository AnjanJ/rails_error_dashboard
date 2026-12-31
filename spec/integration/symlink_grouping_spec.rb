# frozen_string_literal: true

require "rails_helper"
require "open3"
require "tmpdir"

# One group whether an error arrives live (Ruby gives its frames' real paths)
# or with its backtrace as text (the paths as loaded), when its code is reached
# through a symlink (hardening-1-0-rc2/REQ-143).
RSpec.describe "Grouping through symlinks (hardening-1-0-rc2/REQ-143)" do
  let(:generator) { RailsErrorDashboard::Services::ErrorHashGenerator }
  let(:gate) { RailsErrorDashboard::Services::StormProtection::Gate }
  let(:config) { RailsErrorDashboard.configuration }
  let(:logs) { RailsErrorDashboard::ErrorLog }
  let(:context) { { controller_name: "symlinks", action_name: "show", platform: "Web" } }

  # A Capistrano-shaped host:
  #   current -> releases/1            what the app is started from
  #   releases/1/packs -> shared/packs a symlinked folder inside the app
  around do |example|
    Dir.mktmpdir("red-symlink-") do |tmp|
      @host = File.realpath(tmp)
      @release = File.join(@host, "releases/1")
      @current = File.join(@host, "current")
      FileUtils.mkdir_p([ File.join(@release, "app/services"), File.join(@release, "script"), File.join(@host, "shared/packs") ])
      File.symlink(File.join(@host, "shared/packs"), File.join(@release, "packs"))
      File.symlink(@release, @current)
      write("app/services/symlink_app_widget.rb", "SymlinkAppWidget")
      write("packs/symlink_pack_widget.rb", "SymlinkPackWidget")
      write("script/symlink_script_widget.rb", "SymlinkScriptWidget")
      example.run
    end
  end

  before do
    RailsErrorDashboard.reset_configuration!
    config.async_logging = false
    allow(Rails).to receive(:root).and_return(Pathname.new(@release))
    generator.send(:real_paths).clear if generator.respond_to?(:real_paths, true)
  end

  after do
    gate.reset!
    RailsErrorDashboard.reset_configuration!
  end

  def write(path, name)
    File.write(File.join(@release, path), <<~RUBY)
      module #{name}
        def self.explode
          raise ArgumentError, "widget 42 failed"
        end
      end
    RUBY
  end

  def live(name, file)
    silence_warnings { load file }
    Object.const_get(name).explode
  rescue ArgumentError => e
    e
  end

  def as_text(error, backtrace = error.backtrace)
    error.class.new(error.message).tap { _1.set_backtrace(backtrace) }
  end

  # What booting from `current` leaves: ENV["PWD"] is read when the gem loads.
  def started_from_current
    stub_const("#{generator}::BOOT_DIRECTORY", generator.send(:boot_directory, @current))
  end

  def pack_error = live("SymlinkPackWidget", File.join(@release, "packs/symlink_pack_widget.rb"))
  def script_error = live("SymlinkScriptWidget", File.join(@current, "script/symlink_script_widget.rb"))
  def app_error = live("SymlinkAppWidget", File.join(@release, "app/services/symlink_app_widget.rb"))

  def capture(error) = RailsErrorDashboard::Commands::LogError.call(error, context)

  def hash_for(frame)
    opaque = Digest::SHA256.hexdigest([ "ArgumentError", "widget N failed", frame, "symlinks", "show" ].join("|"))[0..15]
    generator.complete(opaque, logs.last.application_id)
  end

  describe "the stored group" do
    it "is one for a symlinked folder inside the app, and for its stored backtrace arriving again" do
      error = pack_error
      expect(error.backtrace.first).to start_with("#{@release}/packs/") # the fixture is the case at hand

      row = capture(error)
      again = capture(as_text(error))
      from_stored = capture(as_text(error, row.backtrace.split("\n")))

      expect([ again.id, from_stored.id ]).to eq([ row.id, row.id ])
      expect(row.reload.occurrence_count).to eq(3)
    end

    it "is one for a script loaded through the current/ symlink" do
      error = script_error
      expect(error.backtrace.first).to start_with("#{@current}/script/")

      row = capture(error)

      expect(capture(as_text(error)).id).to eq(row.id)
    end

    it "is still one after current/ moves to the next release under the running process" do
      started_from_current
      error = script_error
      row = capture(error)
      FileUtils.mkdir_p(File.join(@host, "releases/2"))
      File.unlink(@current)
      File.symlink(File.join(@host, "releases/2"), @current)

      expect(capture(as_text(error)).id).to eq(row.id)
    end

    it "is one through the async job" do
      config.async_logging = true
      error = pack_error

      ActiveJob::Base.queue_adapter = :test
      [ error, as_text(error) ].each { capture(_1) }
      jobs = ActiveJob::Base.queue_adapter.enqueued_jobs.select { _1["job_class"] == "RailsErrorDashboard::AsyncErrorLoggingJob" }
      expect(jobs.size).to eq(2)
      jobs.each { ActiveJob::Base.execute(_1.slice(*_1.keys.grep(String))) }

      expect(logs.where(controller_name: "symlinks").pluck(:occurrence_count)).to eq([ 2 ])
    end

    it "is one through the storm gate and its flush" do
      config.enable_storm_protection = true
      gate.reset!
      allow(gate.breaker).to receive_messages(record!: :open, episode_snapshot: nil)
      allow(gate).to receive(:maybe_flush!)
      error = pack_error
      row = capture_unprotected(error)

      [ error, as_text(error), as_text(error) ].each { gate.admit!(_1, context) }
      entries = gate.count_buffer.snapshot![:entries]
      expect(entries.map { _1["opaque_identity"] }.uniq.size).to eq(1)
      expect(entries.size).to eq(1) # the gate's key follows the same rule
      RailsErrorDashboard::Commands::FlushStormCounts.call(entries: entries)

      expect(logs.where(controller_name: "symlinks").pluck(:id, :occurrence_count)).to eq([ [ row.id, 4 ] ])
    end

    def capture_unprotected(error)
      config.enable_storm_protection = false
      capture(error)
    ensure
      config.enable_storm_protection = true
    end
  end

  # The frame each live capture has hashed since 1.0.0-rc.2, spelled out.
  describe "a live capture's hash, which doesn't change" do
    before { started_from_current if generator.respond_to?(:boot_directory, true) }

    it "is the path under Rails.root for app/" do
      expect(capture(app_error).error_hash).to eq(hash_for("app/services/symlink_app_widget.rb#explode"))
    end

    it "is the real path for a symlinked folder inside the app" do
      expect(capture(pack_error).error_hash).to eq(hash_for("#{@host}/shared/packs/symlink_pack_widget.rb#explode"))
    end

    it "is the path under Rails.root for a script loaded through current/" do
      expect(capture(script_error).error_hash).to eq(hash_for("script/symlink_script_widget.rb#explode"))
    end

    it "makes no filesystem call for a live frame" do
      error = pack_error
      capture(error)
      allow(File).to receive(:realpath).and_call_original

      generator.identities(error, context)

      expect(File).not_to have_received(:realpath)
    end
  end

  it "never resolves a client-reported path" do
    capture(app_error) # Rails.root's own real path is looked up once
    allow(File).to receive(:realpath).and_call_original
    path = "#{@release}/packs/symlink_pack_widget.rb"

    row = RailsErrorDashboard::ManualErrorReporter.report(
      error_type: "ArgumentError", message: "widget 42 failed", platform: "Web",
      backtrace: [ "#{path}:3:in 'explode'" ]
    )
    client = RailsErrorDashboard::ManualErrorReporter::SyntheticException.new(
      error_type: "ArgumentError", message: "widget 42 failed", backtrace: [ "#{path}:3:in 'explode'" ]
    )

    expect(row).to be_persisted
    expect(generator.send(:app_frame_v2, client)).to eq("packs/symlink_pack_widget.rb#explode")
    expect(generator.send(:first_kept_frame, client)).to eq("#{path}:3")
    expect(File).not_to have_received(:realpath)
  end

  it "reads the start directory when the gem loads, and only for a root it really is" do
    script = <<~RUBY
      require "rails_error_dashboard"
      ENV["PWD"] = "/elsewhere"
      File.unlink(ARGV[0])
      Rails.define_singleton_method(:root) { Pathname.new(ARGV[1]) }
      error = ArgumentError.new("boom")
      error.set_backtrace([ "\#{ARGV[0]}/script/symlink_script_widget.rb:3:in 'explode'" ])
      puts RailsErrorDashboard::Services::ErrorHashGenerator.send(:app_frame_v2, error)
    RUBY
    run = lambda do |root|
      File.symlink(@release, @current) unless File.symlink?(@current)
      lib = RailsErrorDashboard::Engine.root.join("lib").to_s
      output, status = Open3.capture2e({ "PWD" => @current }, RbConfig.ruby, "-I", lib, "-r", "rails/all", "-e", script, @current, root)
      expect(status).to be_success, output
      output.lines.last.chomp
    end

    expect(run.call(@release)).to eq("script/symlink_script_widget.rb#explode")
    expect(run.call(@host)).to eq("current/script/symlink_script_widget.rb#explode")
  end
end
