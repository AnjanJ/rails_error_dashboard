# frozen_string_literal: true

require "rails_helper"
require "tmpdir"

# An app below its release directory (a monorepo's apps/web), with code beside
# it: engines, path gems, scripts. Every deploy gives that directory a new name,
# which was part of the identity and of stored frames
# (hardening-1-0-rc2/REQ-147, REQ-154).
RSpec.describe "Code outside Rails.root in a release directory" do
  let(:processor) { RailsErrorDashboard::Services::BacktraceProcessor }
  let(:generator) { RailsErrorDashboard::Services::ErrorHashGenerator }
  let(:config) { RailsErrorDashboard.configuration }
  let(:logs) { RailsErrorDashboard::ErrorLog }
  let(:context) { { controller_name: "releases", action_name: "show", platform: "Web" } }

  # file => the module it defines, and its first stored frame
  outside = {
    "engines/bill/lib/bill/release_invoicer.rb" => "ReleaseInvoicer",
    "engines/bill/app/models/bill/release_charge.rb" => "ReleaseCharge",
    "libs/paylib/lib/release_paylib.rb" => "ReleasePaylib",
    "scripts/release_nightly.rb" => "ReleaseNightly",
    "lib/release_sync.rb" => "ReleaseSync"
  }
  layouts = {
    "releases/<timestamp>" => %w[releases/20261230101010 releases/20261231101010 releases/20270101101010],
    "releases/<number>" => %w[releases/12 releases/13 releases/14],
    "app-<commit>" => %w[app-1a2b3c4d app-9f8e7d6c app-77aa55bb]
  }

  around do |example|
    # The "z" keeps the name's random part from reading as a commit id.
    Dir.mktmpdir([ "red-release-", "z" ]) do |tmp|
      @host = File.realpath(tmp)
      example.run
    end
  end

  before do
    RailsErrorDashboard.reset_configuration!
    config.async_logging = false
    generator.send(:real_paths).clear
    allow(RailsErrorDashboard::Services::ErrorBroadcaster).to receive(:available?).and_return(false)
  end

  after { RailsErrorDashboard.reset_configuration! }

  # Runs what follows as the app of that release: Rails.root is its apps/web.
  define_method(:deploy) do |name|
    @release = File.join(@host, name)
    outside.each { |file, constant| write(file, constant) }
    write("apps/web/lib/release_sync.rb", "ReleaseAppSync")
    write("gems/pay/lib/release_pay.rb", "ReleasePay")
    allow(Rails).to receive(:root).and_return(Pathname.new(File.join(@release, "apps/web")))
  end

  def write(file, constant)
    path = File.join(@release, file)
    FileUtils.mkdir_p(File.dirname(path))
    File.write(path, <<~RUBY)
      module #{constant}
        def self.explode
          raise ArgumentError, "widget 42 failed"
        end
      end
    RUBY
  end

  def live(file, constant)
    silence_warnings { load File.join(@release, file) }
    Object.const_get(constant).explode
  rescue ArgumentError => e
    e
  end

  def as_text(error, backtrace = error.backtrace)
    error.class.new(error.message).tap { _1.set_backtrace(backtrace) }
  end

  def capture(error, **more) = RailsErrorDashboard::Commands::LogError.call(error, context.merge(more))

  def hash_for(frame)
    opaque = Digest::SHA256.hexdigest([ "ArgumentError", "widget N failed", frame, "releases", "show" ].join("|"))[0..15]
    generator.complete(opaque, logs.last.application_id)
  end

  def first_frame(row) = row.backtrace.lines.first[/\A.*?(?=:\d+:in)/]

  layouts.each do |layout, releases|
    it "keeps every group across deploys to #{layout}, live and as text, with no deploy path stored (hardening-1-0-rc2/REQ-147)" do
      files = outside.merge("apps/web/lib/release_sync.rb" => "ReleaseAppSync")
      ids = releases.map do |release|
        deploy(release)
        files.map do |file, constant|
          error = live(file, constant)
          row = capture(error)
          expect(capture(as_text(error)).id).to eq(row.id)
          expect(capture(as_text(error, [ "#{first_frame(row)}:3:in 'explode'" ])).id).to eq(row.id) # as stored
          row.id
        end
      end

      expect(ids.uniq.size).to eq(1)
      expect(ids.first.uniq.size).to eq(files.size) # nothing merged, the two lib/release_sync.rb included
      expect(logs.count).to eq(files.size)
      expect(logs.order(:id).map { first_frame(_1) }).to eq([ *outside.keys.map { "../../#{_1}" }, "lib/release_sync.rb" ])
      expect(logs.order(:id).map(&:error_hash)).to eq([ *outside.keys.map { hash_for("../../#{_1}#explode") }, hash_for("lib/release_sync.rb#explode") ])
      expect(logs.pluck(:backtrace).join).not_to include(@host)
    end
  end

  # The frames each has hashed since 1.0.0-rc.2, spelled out.
  it "leaves a live hash as it was where every deploy has the same path (hardening-1-0-rc2/REQ-147)" do
    %w[app shop-2024 build-412 blue v1.2.3 12345678 facade usr/src/app].each do |name|
      deploy(name)
      outside.each do |file, constant|
        expect(capture(live(file, constant)).error_hash).to eq(hash_for("#{@release}/#{file}#explode"))
      end
      expect(capture(live("apps/web/lib/release_sync.rb", "ReleaseAppSync")).error_hash).to eq(hash_for("lib/release_sync.rb#explode"))
    end
  end

  it "leaves an app that is itself the release alone (hardening-1-0-rc2/REQ-147)" do
    [ "/home/ab12cd34/shop/releases/2/", "/srv/releases/20261230101010/", "/srv/shop/current/", "/" ].each do |root|
      expect(processor.release_directories(root)).to eq([])
    end
    expect(processor.release_directories(nil)).to eq([])
  end

  it "never leaves a deploy's name below a directory that matches by chance (hardening-1-0-rc2/REQ-147)" do
    root = "/home/ab12cd34/app-9f8e7d6c/apps/web/"
    expect(processor.shorten_gem_path("/home/ab12cd34/app-9f8e7d6c/scripts/x.rb:1", root)).to eq("../../scripts/x.rb:1")
    expect(processor.shorten_gem_path("/home/ab12cd34/tools/x.rb:1", root)).to eq("../../../tools/x.rb:1")
    root = "/srv/releases/20261230101010/svc-1a2b3c4/web/"
    expect(processor.shorten_gem_path("/srv/releases/20261230101010/scripts/x.rb:1", root)).to eq("../../scripts/x.rb:1")
    root = "/home/ab12cd34/shop/releases/7/apps/web/"
    expect(processor.release_directories(root)).to eq([ [ "/home/ab12cd34/shop/releases/7/", "../../" ] ])
  end

  it "maps a release's file when the app is started in the release through current/, after current/ moved (hardening-1-0-rc2/REQ-147)" do
    deploy("releases/1")
    current = File.join(@host, "current")
    File.symlink(@release, current)
    stub_const("#{generator}::BOOT_DIRECTORY", generator.send(:boot_directory, current))
    File.unlink(current)
    FileUtils.mkdir_p(File.join(@host, "releases/2"))
    File.symlink(File.join(@host, "releases/2"), current)

    error = as_text(ArgumentError.new("x"), [ "#{current}/scripts/release_nightly.rb:3:in 'explode'" ])
    expect(generator.send(:app_frame_v2, error)).to eq("../../scripts/release_nightly.rb#explode")
  end

  describe "gems/ (hardening-1-0-rc2/REQ-147)" do
    it "stores a path gem in the release's gems/ as the app's file, and its identity is still its caller's" do
      deploy("releases/1")
      row = capture(live("gems/pay/lib/release_pay.rb", "ReleasePay"))

      expect(first_frame(row)).to eq("../../gems/pay/lib/release_pay.rb")
      expect(row.error_hash).not_to eq(hash_for("../../gems/pay/lib/release_pay.rb#explode"))
      deploy("releases/2")
      expect(capture(live("gems/pay/lib/release_pay.rb", "ReleasePay")).id).to eq(row.id)
    end

    it "takes a release in a folder named gems/ for the app's, and a bundle in it for gems" do
      deploy("gems/shop/releases/1")
      row = capture(live("scripts/release_nightly.rb", "ReleaseNightly"))

      expect(first_frame(row)).to eq("../../scripts/release_nightly.rb")
      expect(row.error_hash).to eq(hash_for("../../scripts/release_nightly.rb#explode"))
      bundled = "#{@release}/vendor/bundle/ruby/3.4.0/gems/rack-3.2.6/lib/rack.rb"
      expect(processor.shorten_gem_path("#{bundled}:1")).to eq("gems/rack-3.2.6/lib/rack.rb:1")
      expect(generator.send(:foreign_frame?, bundled)).to be(true)
    end
  end

  it "stores a job's frames against the root of the release that raised it (hardening-1-0-rc2/REQ-154)" do
    config.async_logging = true
    ActiveJob::Base.queue_adapter = :test
    deploy("releases/1")
    lines = [ "#{Rails.root}/config/report.rb:1:in 'x'", "#{@release}/scripts/release_nightly.rb:2:in 'y'" ]
    capture(as_text(ArgumentError.new("queued"), lines))
    job = ActiveJob::Base.queue_adapter.enqueued_jobs.sole
    deploy("releases/2")

    ActiveJob::Base.execute(job.slice(*job.keys.grep(String)))

    expect(logs.sole.backtrace.lines(chomp: true)).to eq([ "config/report.rb:1:in 'x'", "../../scripts/release_nightly.rb:2:in 'y'" ])
  end

  it "stores a job queued before the root travelled, or with an odd one, against the worker's (hardening-1-0-rc2/REQ-154)" do
    deploy("releases/1")
    data = { "class_name" => "ArgumentError", "message" => "old", "backtrace" => [ "#{Rails.root}/config/report.rb:1:in 'x'" ] }
    [ {}, { "_root" => 42 }, { "_root" => "/no/slash" } ].each_with_index do |extra, i|
      RailsErrorDashboard::AsyncErrorLoggingJob.new.perform(data.merge("message" => "old #{"x" * i}"), { "platform" => "Web" }.merge(extra))
      expect(logs.order(:id).last.backtrace).to eq("config/report.rb:1:in 'x'")
    end
  end

  it "creates a storm's row without the deploy path, and counts the next release on it (hardening-1-0-rc2/REQ-147)" do
    gate = RailsErrorDashboard::Services::StormProtection::Gate
    counted = lambda do |error|
      entry = gate.send(:gate_parts, error, context).transform_keys(&:to_s)
      now = Time.current.iso8601(6)
      RailsErrorDashboard::Commands::FlushStormCounts.call(entries: [ entry.merge("count" => 3, "first_seen_at" => now, "last_seen_at" => now) ])
    end
    files = { "scripts/release_nightly.rb" => "ReleaseNightly", "apps/web/lib/release_sync.rb" => "ReleaseAppSync" }

    %w[releases/1 releases/2].each do |release|
      deploy(release)
      files.each do |file, constant|
        error = live(file, constant)
        counted.call(error)
        counted.call(as_text(error))
      end
    end

    expect(logs.order(:id).pluck(:backtrace, :occurrence_count)).to eq([ [ "../../scripts/release_nightly.rb", 12 ], [ "lib/release_sync.rb", 12 ] ])
    expect(capture(live("scripts/release_nightly.rb", "ReleaseNightly")).id).to eq(logs.order(:id).first.id)
  end

  it "stores a cause's frames without the deploy path, in the request and through the queue alike (hardening-1-0-rc2/REQ-147)" do
    ActiveJob::Base.queue_adapter = :test
    deploy("releases/1")
    raised = lambda do |message|
      raise live("scripts/release_nightly.rb", "ReleaseNightly")
    rescue ArgumentError
      begin
        raise IOError, message
      rescue IOError => e
        e.cause.set_backtrace([ "#{@release}/scripts/release_nightly.rb:3:in 'explode'", "#{Rails.root}/config/report.rb:1:in 'x'",
          "/usr/local/bundle/gems/rack-3.2.6/lib/rack.rb:9:in 'call'", "/srv/gems/bad-1.0/lib/\xFF.rb:1" ])
        e
      end
    end

    capture(raised.call("sync"))
    config.async_logging = true
    capture(raised.call("async"))
    job = ActiveJob::Base.queue_adapter.enqueued_jobs.sole
    ActiveJob::Base.execute(job.slice(*job.keys.grep(String)))

    frames = logs.order(:id).map { JSON.parse(_1.exception_cause).sole["backtrace"] }
    expect(frames.first.first(3)).to eq([ "../../scripts/release_nightly.rb:3:in 'explode'", "config/report.rb:1:in 'x'", "gems/rack-3.2.6/lib/rack.rb:9:in 'call'" ])
    expect(frames.first).to eq(frames.last)
  end

  it "names a missing translation's call site without the deploy path (hardening-1-0-rc2/REQ-147)" do
    tracker = RailsErrorDashboard::Services::MissingTranslationTracker
    deploy("releases/1")
    caller_file = File.join(@release, "scripts/release_translate.rb")
    File.write(caller_file, "\nRELEASE_CALL_SITE.call\n")
    site = nil
    stub_const("RELEASE_CALL_SITE", -> { site = tracker.send(:host_call_site) })
    allow(Rails).to receive(:root).and_return(Pathname.new(File.join(@release, "apps/web")))
    # The lambda's own frame, in this spec, comes first: step over it.
    stub_const("#{tracker}::GEM_ROOTS", [ *tracker::GEM_ROOTS, "#{__dir__}/" ])

    load caller_file

    expect(site).to eq("../../scripts/release_translate.rb:2")
  end

  describe "a crash" do
    let(:crashes) { RailsErrorDashboard::Services::CrashCapture }

    before do
      config.crash_capture_path = File.join(@host, "crashes")
      crashes.enable!
    end

    after { crashes.reset! }

    def crash_in(release, line)
      deploy(release)
      crashes.capture!(as_text(ArgumentError.new("crashed"), [ line.sub("RELEASE", @release) ]))
    end

    it "keeps an engine's group from before frames kept its name, and across deploys (hardening-1-0-rc2/REQ-147)" do
      application = RailsErrorDashboard::Commands::FindOrCreateApplication.call
      stored = "lib/bill/release_invoicer.rb:3:in 'explode'"
      group = logs.create!(application_id: application.id, error_type: "ArgumentError", message: "crashed", backtrace: stored,
        platform: "crash_capture", occurred_at: 1.hour.ago, last_seen_at: 1.hour.ago, occurrence_count: 1,
        error_hash: generator.from_attributes(error_type: "ArgumentError", message: "crashed", backtrace: stored, application_id: application.id))

      [ 1, 2, 3 ].each do |number|
        crash_in("releases/#{number}", "RELEASE/engines/bill/lib/bill/release_invoicer.rb:3:in 'explode'")
        deploy("releases/#{number + 1}")
        crashes.import!
      end

      expect(logs.pluck(:id, :occurrence_count)).to eq([ [ group.id, 4 ] ])
      expect(group.reload.error_hash).to eq(generator.from_attributes(error_type: "ArgumentError", message: "crashed",
        backtrace: "../../engines/bill/lib/bill/release_invoicer.rb:3:in 'explode'", application_id: application.id))
    end

    it "leaves the host's group alone when the engine has a lib/ file of the same name (hardening-1-0-rc2/REQ-147)" do
      host = "RELEASE/apps/web/lib/release_sync.rb:3:in 'explode'"
      engine = "RELEASE/engines/bill/lib/release_sync.rb:3:in 'explode'"
      [ host, engine, host, engine ].each_with_index do |line, i|
        crash_in("releases/#{i + 1}", line)
        crashes.import!
      end

      expect(logs.order(:id).pluck(:backtrace, :occurrence_count)).to eq([
        [ "lib/release_sync.rb:3:in 'explode'", 2 ], [ "../../engines/bill/lib/release_sync.rb:3:in 'explode'", 2 ]
      ])
    end

    layouts.each do |layout, releases|
      it "is one group for a script beside the app on #{layout}, its file imported while the old release is still there (hardening-1-0-rc2/REQ-147, REQ-148)" do
        releases.each_cons(2) do |crashed, booted|
          crash_in(crashed, "RELEASE/scripts/release_nightly.rb:3:in 'explode'")
          deploy(booted)
          crashes.import!
        end

        expect(logs.pluck(:backtrace, :occurrence_count)).to eq([ [ "../../scripts/release_nightly.rb:3:in 'explode'", 2 ] ])
      end
    end

    it "leaves another app's file alone when only its release is named alike (hardening-1-0-rc2/REQ-148)" do
      crash_in("app-1a2b3c4d", "RELEASE/scripts/release_nightly.rb:3:in 'explode'")
      deploy("api-9f8e7d6c")

      crashes.import!

      expect([ logs.count, Dir.children(config.crash_capture_path).size ]).to eq([ 0, 1 ])
    end

    it "names an engine's file without the deploy path in a boot crash (hardening-1-0-rc2/REQ-147)" do
      deploy("releases/1")
      path = "#{@release}/engines/bill/app/models/bill/x.rb"
      error = Class.new(StandardError) { define_singleton_method(:name) { "Zeitwerk::NameError" } }
                   .new("expected file #{path} to define constant Bill::X, but didn't")

      expect(crashes.send(:boot_detail, error)).to include(file: "../../engines/bill/app/models/bill/x.rb")
    end
  end

  describe "the readers (hardening-1-0-rc2/REQ-147)" do
    let(:engine) { "../../engines/bill/lib/bill/release_invoicer.rb" }

    before { deploy("releases/1") }

    def parsed(path) = RailsErrorDashboard::Services::BacktraceParser.parse("#{path}:3:in 'explode'").first

    def source(path)
      reader = RailsErrorDashboard::Services::SourceCodeReader.new(path, 1)
      [ reader.read_lines(context: 1)&.first&.dig(:content), reader.error ]
    end

    def link(path)
      RailsErrorDashboard::Services::GithubLinkGenerator.new(
        repository_url: "https://github.com/o/r", file_path: path, line_number: 3, commit_sha: "abc"
      ).generate_link
    end

    it "calls such a frame the app's, and shows its path whole" do
      [ engine, "../../scripts/release_nightly.rb", "../../gems/pay/lib/release_pay.rb" ].each do |path|
        expect(parsed(path)).to include(category: :app, short_path: path)
      end
      expect(parsed("../../vendor/bundle/ruby/3.4.0/gems/rack-3.2.6/lib/rack.rb")[:category]).to eq(:gem)
    end

    it "shows the source of the file it names, in the release now deployed" do
      deploy("releases/2")
      expect(source(engine)).to eq([ "module ReleaseInvoicer", nil ])
      expect(source("../../lib/release_sync.rb")).to eq([ "module ReleaseSync", nil ])
      expect(source("lib/release_sync.rb")).to eq([ "module ReleaseAppSync", nil ])
      expect(source("../../gems/pay/lib/release_pay.rb")).to eq([ "module ReleasePay", nil ])
    end

    it "reads a file beside Rails.root only as a stored frame names it, not by a full path (host-safety-0-18/REQ-5)" do
      expect(source("#{@release}/scripts/release_nightly.rb")).to eq([ nil, "File not found or not readable" ])
    end

    it "shows the source of an app in a folder named gems/, and of a gem in its own gems/ (hardening-1-0-rc2/REQ-82)" do
      deploy("gems/shop/current")
      write("apps/web/gems/pay/lib/release_pay.rb", "ReleasePay")
      write("apps/web/gems/pay-1.0/lib/release_pay.rb", "ReleasePay")

      expect(source("lib/release_sync.rb")).to eq([ "module ReleaseAppSync", nil ])
      expect(source("gems/pay/lib/release_pay.rb")).to eq([ "module ReleasePay", nil ])
      expect(source("gems/pay-1.0/lib/release_pay.rb")).to eq([ nil, "Invalid or unsafe file path" ])
    end

    it "reads nothing outside the release, and only what it reads under Rails.root" do
      File.write(File.join(@host, "beside.rb"), "secret")
      { "config/database.yml" => "secret", ".git/hook.rb" => "secret", "vendor/bundle/ruby/3.4.0/gems/a-1.0/lib/a.rb" => "secret" }.each do |file, text|
        FileUtils.mkdir_p(File.dirname(File.join(@release, file)))
        File.write(File.join(@release, file), text)
        expect(source("../../#{file}")).to eq([ nil, "Invalid or unsafe file path" ])
      end
      [ "../../../../beside.rb", "../../../beside.rb", "../../scripts/../../../beside.rb", "../beside.rb" ].each do |path|
        expect(source(path)).to eq([ nil, "Invalid or unsafe file path" ])
      end
      allow(Rails).to receive(:root).and_return(Pathname.new(File.join(@host, "fixed/apps/web")))
      expect(source("../../../beside.rb")).to eq([ nil, "Invalid or unsafe file path" ])
    end

    it "links to its path in the repository" do
      expect(link(engine)).to eq("https://github.com/o/r/blob/abc/engines/bill/lib/bill/release_invoicer.rb#L3")
      expect(link("../../scripts/release_nightly.rb")).to eq("https://github.com/o/r/blob/abc/scripts/release_nightly.rb#L3")
      expect(link("#{@release}/scripts/release_nightly.rb")).to eq("https://github.com/o/r/blob/abc/scripts/release_nightly.rb#L3")
      expect(link("app/models/user.rb")).to eq("https://github.com/o/r/blob/abc/app/models/user.rb#L3")
    end
  end

  it "knows a release directory by its place or its name (hardening-1-0-rc2/REQ-147)" do
    found = %w[releases/20261230101010 releases/12 releases/v1 app-1a2b3c4d 20261230101010-1a2b3c4 202612301010 9f8e7d6c5b4a39281706f5e4d3c2b1a098765432]
    missed = %w[build-412 blue v1.2.3 app usr/src/app shop-2024 facade 12345678 0c4vfrn3c5kq0ghb8xv4mzfw2ki7ayrs-shop]

    expect(found.reject { processor.release_directories("/srv/#{_1}/apps/web/").any? }).to eq([])
    expect(missed.select { processor.release_directories("/srv/#{_1}/apps/web/").any? }).to eq([])
  end
end
