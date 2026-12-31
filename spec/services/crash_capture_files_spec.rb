# frozen_string_literal: true

require "rails_helper"
require "tmpdir"

# hardening-1-0-rc2/REQ-148. A crash file was Dir.tmpdir/red_crash_<pid>.json,
# written in place. Every app on a machine shares Dir.tmpdir, so the first one
# to boot imported the others' crashes into its own database; a boot that read
# a file during its write set the half aside; and a container's process is pid 1
# on every start, so its second crash replaced the first.
RSpec.describe RailsErrorDashboard::Services::CrashCapture, "crash files" do
  let(:config) { RailsErrorDashboard.configuration }
  let(:logs) { RailsErrorDashboard::ErrorLog }

  around do |example|
    Dir.mktmpdir("red_crash_files") { |dir| (@dir = File.realpath(dir)) && example.run }
  end

  before do
    RailsErrorDashboard.reset_configuration!
    described_class.reset!
    described_class.enable!
    @tmp = make_dir("tmp")
    allow(Dir).to receive(:tmpdir).and_return(@tmp)
    allow(RailsErrorDashboard::Services::ErrorBroadcaster).to receive(:available?).and_return(false)
  end

  after do
    described_class.reset!
    RailsErrorDashboard.reset_configuration!
  end

  def make_dir(path) = File.join(@dir, path).tap { |dir| FileUtils.mkdir_p(dir) }

  def files(dir = @tmp) = Dir.children(dir).sort

  def imported = logs.order(:error_type).pluck(:error_type, :occurrence_count).to_h

  # Runs the block as the app of that name, installed at that root.
  def as(name, root: nil)
    config.application_name = name
    allow(Rails).to receive(:root).and_return(Pathname(root)) if root
    yield
  end

  def crash(type, backtrace: [ "app/models/crash.rb:1:in 'load'" ])
    error = Class.new(StandardError) { define_singleton_method(:name) { type } }.new("crash")
    error.set_backtrace(backtrace)
    described_class.capture!(error)
  end

  # A file as versions before 1.0.0-rc.3 named and wrote it.
  def old_file(dir, name, type, root: nil)
    data = { exception_class: type, message: "crash", backtrace: [ "app/models/crash.rb:1:in 'load'" ],
      timestamp: Time.now.utc.iso8601, pid: 1, cause_chain: [], root: root }.compact
    File.join(dir, name).tap { |path| File.write(path, JSON.generate(data)) }
  end

  describe "with two apps on one machine" do
    it "imports only the crashes of the app that wrote them (hardening-1-0-rc2/REQ-148)" do
      as("Shop") { crash("ShopError") }
      as("Billing") { crash("BillingError") }

      as("Billing") { described_class.import! }
      expect([ imported, files.size ]).to eq([ { "BillingError" => 1 }, 1 ])

      as("Shop") { described_class.import! }
      expect([ imported, files ]).to eq([ { "BillingError" => 1, "ShopError" => 1 }, [] ])
      expect(logs.find_by(error_type: "ShopError").application.name).to eq("Shop")
    end

    it "tells apart names that read alike in a file name (hardening-1-0-rc2/REQ-148)" do
      names = [ "Shop", "shop", "Shop!", "Shop / EU", "Shop EU", "店", "駅", "a" * 200, "a" * 201 ]
      names.each_with_index { |name, number| as(name) { crash("Error#{number}") } }
      expect(files.size).to eq(names.size)

      # By error type: to MySQL "Shop" and "shop" are one application's name.
      names.each_with_index do |name, number|
        as(name) { described_class.import! }
        expect(imported).to eq((0..number).to_h { |own| [ "Error#{own}", 1 ] })
      end
      expect(files).to eq([])
    end

    it "keeps one app's environments apart (hardening-1-0-rc2/REQ-148)" do
      as("Shop") { crash("TestError") }
      allow(Rails).to receive(:env).and_return(ActiveSupport::EnvironmentInquirer.new("staging"))

      as("Shop") { described_class.import! }
      expect([ imported, files.size ]).to eq([ {}, 1 ])

      allow(Rails).to receive(:env).and_call_original
      as("Shop") { described_class.import! }
      expect(imported).to eq("TestError" => 1)
    end

    # "Api" and "Web" are module names more than one app has.
    it "leaves a crash of an app of the same name in another directory to that app (hardening-1-0-rc2/REQ-148)" do
      one = make_dir("one")
      two = make_dir("two")
      as("Api", root: one) { crash("OneError") }

      as("Api", root: two) { described_class.import! }
      expect([ imported, files.size ]).to eq([ {}, 1 ])

      as("Api", root: one) { described_class.import! }
      expect([ imported, files ]).to eq([ { "OneError" => 1 }, [] ])
    end

    it "keeps them apart in a crash_capture_path they share (hardening-1-0-rc2/REQ-148)" do
      config.crash_capture_path = make_dir("shared")
      as("Shop") { crash("ShopError") }

      as("Billing") { described_class.import! }

      expect([ imported, files(config.crash_capture_path).size ]).to eq([ {}, 1 ])
    end
  end

  # To a glob these characters are a pattern, and to it "[eu]" is one letter.
  describe "in a directory whose name has a glob's characters (hardening-1-0-rc2/REQ-151)" do
    [ "crashes [eu]", "crashes {eu}", "crashes *", "crashes ?", "crashes \\eu" ].each do |name|
      it "imports from #{name}, and from it only (hardening-1-0-rc2/REQ-148)" do
        config.crash_capture_path = make_dir(name)
        crash("NewError")
        old_file(config.crash_capture_path, "red_crash_1.json", "OldError")
        %w[e eu X].each { |other| old_file(make_dir("crashes #{other}"), "red_crash_2.json", "OtherError") }

        described_class.import!

        expect([ imported, files(config.crash_capture_path) ]).to eq([ { "NewError" => 1, "OldError" => 1 }, [] ])
      end
    end

    it "imports from such a Dir.tmpdir (hardening-1-0-rc2/REQ-148)" do
      allow(Dir).to receive(:tmpdir).and_return(make_dir("tmp [eu]"))
      crash("NewError")

      described_class.import!

      expect([ imported, files(Dir.tmpdir) ]).to eq([ { "NewError" => 1 }, [] ])
    end
  end

  describe "after a deploy" do
    it "imports a crash of an earlier release, still on disk (hardening-1-0-rc2/REQ-148)" do
      as("Shop", root: make_dir("shop/releases/1")) { crash("ShopError") }

      as("Shop", root: make_dir("shop/releases/2")) { described_class.import! }

      expect([ imported, files ]).to eq([ { "ShopError" => 1 }, [] ])
    end

    it "imports a crash of a directory that is gone (hardening-1-0-rc2/REQ-148)" do
      as("Shop", root: make_dir("staging")) { crash("ShopError") }
      FileUtils.rm_rf(File.join(@dir, "staging"))

      as("Shop", root: make_dir("current")) { described_class.import! }

      expect([ imported, files ]).to eq([ { "ShopError" => 1 }, [] ])
    end
  end

  describe "written whole" do
    # What a process that boots during the write sees.
    it "never shows a reader half a file (hardening-1-0-rc2/REQ-148)" do
      frames = Array.new(50) { |number| "app/#{'x' * 100_000}.rb:#{number}" }
      writer = fork do
        40.times { crash("ShopError", backtrace: frames) }
      ensure
        exit!(0)
      end

      reads = Hash.new(0)
      until Process.wait(writer, Process::WNOHANG)
        newest = Dir.glob(File.join(@tmp, "red_crash_*.json")).max
        reads[File.read(newest).end_with?("}") ? :whole : :half] += 1 if newest
      end

      expect(reads[:whole]).to be > 0
      expect([ reads[:half], files.size ]).to eq([ 0, 40 ])
    end

    # The disk fills up: the kernel takes 4,096 bytes and refuses the rest.
    it "leaves nothing when the write is cut short, and doesn't raise (hardening-1-0-rc2/REQ-148)" do
      frames = Array.new(50) { |number| "app/#{'x' * 1_000}.rb:#{number}" }
      result, out = IO.pipe
      writer = fork do
        $stderr.reopen(File::NULL)
        Signal.trap("XFSZ", "IGNORE")
        Process.setrlimit(:FSIZE, 4_096)
        out.write((crash("ShopError", backtrace: frames) && nil) || "returned")
      rescue Exception => e
        out.write("raised #{e.class}")
      ensure
        out.close
        exit!(0)
      end
      out.close
      Process.wait(writer)

      expect([ result.read, files ]).to eq([ "returned", [] ])
    end
  end

  # A crash's message and frames were readable by every user of the machine,
  # and the default directory is the temp directory they all share.
  describe "between users of one machine" do
    def mode(path) = format("%04o", File.stat(path).mode & 0o7777)

    around do |example|
      umask = File.umask
      example.run
    ensure
      File.umask(umask)
    end

    { "0022" => 0o022, "0000" => 0o000, "0077" => 0o077 }.each do |name, umask|
      it "writes a file only its owner can read, from before it has its name, under umask #{name} (hardening-1-0-rc2/REQ-162)" do
        File.umask(umask)
        unfinished = nil
        allow(File).to receive(:rename).and_wrap_original do |original, from, to|
          unfinished = mode(from)
          original.call(from, to)
        end

        crash("ShopError")

        expect([ unfinished, mode(File.join(@tmp, files.sole)) ]).to eq(%w[0600 0600])
        described_class.import!
        expect(imported).to eq("ShopError" => 1)
      end
    end

    it "keeps the mode of a file it sets aside (hardening-1-0-rc2/REQ-162)" do
      allow(RailsErrorDashboard::Commands::FindOrIncrementError).to receive(:call).and_raise(ArgumentError, "a bug")
      crash("ShopError")

      described_class.import!

      expect(files.sole).to end_with(".json.failed")
      expect(mode(File.join(@tmp, files.sole))).to eq("0600")
    end

    # A job worker that runs as another user than the web server lists its
    # files too. Set aside, no process would import them.
    it "leaves a file it may not read to the user who owns it (hardening-1-0-rc2/REQ-162)" do
      skip "this user can read any file" if Process.uid.zero?
      crash("WebError")
      file = File.join(@tmp, files.sole)
      File.chmod(0o000, file)
      allow(File).to receive(:owned?).with(file).and_return(false)
      allow(RailsErrorDashboard::Services::CaptureFailureLog).to receive(:report)

      described_class.import!

      expect(files).to eq([ File.basename(file) ])
      expect(RailsErrorDashboard::Services::CaptureFailureLog).not_to have_received(:report)

      File.chmod(0o600, file)
      described_class.import!
      expect([ imported, files ]).to eq([ { "WebError" => 1 }, [] ])
    end
  end

  describe "when the disk takes too long" do
    it "gives up after a second and leaves nothing (hardening-1-0-rc2/REQ-148)" do
      allow($stderr).to receive(:puts)
      allow(File).to receive(:rename) { sleep 5 }

      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      crash("ShopError")

      expect(Process.clock_gettime(Process::CLOCK_MONOTONIC) - started).to be_between(1, 3)
      expect(files).to eq([])
    end
  end

  describe "with one pid for every process, as in a container" do
    before { allow(Process).to receive(:pid).and_return(1) }

    it "keeps both of two crashes, even in the same moment (hardening-1-0-rc2/REQ-148)" do
      freeze_time do
        crash("FirstError")
        crash("SecondError")
      end
      expect(files.size).to eq(2)

      described_class.import!

      expect([ imported, files ]).to eq([ { "FirstError" => 1, "SecondError" => 1 }, [] ])
    end

    it "keeps both of two files set aside (hardening-1-0-rc2/REQ-148)" do
      allow(RailsErrorDashboard::Commands::FindOrIncrementError).to receive(:call).and_raise(ArgumentError, "a bug")

      %w[FirstError SecondError].each do |type|
        crash(type)
        described_class.import!
      end

      expect(files).to all(end_with(".json.failed"))
      types = files.map { |file| JSON.parse(File.read(File.join(@tmp, file)))["exception_class"] }
      expect(types).to contain_exactly("FirstError", "SecondError")
    end
  end

  describe "a file an earlier version wrote" do
    let(:root) { make_dir("shop") }

    it "is imported from Dir.tmpdir by the app whose directory it names, and left alone by others (hardening-1-0-rc2/REQ-148)" do
      old_file(@tmp, "red_crash_1.json", "ShopError", root: "#{root}/")
      old_file(@tmp, "red_crash_2.json", "BillingError", root: "#{make_dir('billing')}/")
      old_file(@tmp, "red_crash_3.json", "NobodyKnowsError")
      File.write(File.join(@tmp, "red_crash_4.json"), "{half")

      as("Shop", root: root) { described_class.import! }

      expect(imported).to eq("ShopError" => 1)
      expect(files).to eq(%w[red_crash_2.json red_crash_3.json red_crash_4.json])
    end

    it "is imported from the app's own crash_capture_path (hardening-1-0-rc2/REQ-148)" do
      config.crash_capture_path = make_dir("crashes")
      old_file(config.crash_capture_path, "red_crash_1.json", "ShopError")

      described_class.import!

      expect([ imported, files(config.crash_capture_path) ]).to eq([ { "ShopError" => 1 }, [] ])
    end

    it "is set aside beside one of the same name, and imported once .failed is taken off (hardening-1-0-rc2/REQ-148)" do
      config.crash_capture_path = make_dir("crashes")
      dir = config.crash_capture_path
      allow(RailsErrorDashboard::Commands::FindOrIncrementError).to receive(:call).and_raise(ArgumentError, "a bug")
      %w[FirstError SecondError ThirdError].each do |type|
        old_file(dir, "red_crash_1.json", type)
        described_class.import!
      end

      expect(files(dir).size).to eq(3)
      expect(files(dir)).to include("red_crash_1.json.failed").and all(end_with(".json.failed"))

      allow(RailsErrorDashboard::Commands::FindOrIncrementError).to receive(:call).and_call_original
      files(dir).each { |file| File.rename(File.join(dir, file), File.join(dir, file.delete_suffix(".failed"))) }
      described_class.import!

      expect([ imported.keys, files(dir) ]).to eq([ %w[FirstError SecondError ThirdError], [] ])
    end
  end
end
