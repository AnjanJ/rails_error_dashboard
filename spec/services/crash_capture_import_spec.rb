# frozen_string_literal: true

require "rails_helper"
require "tmpdir"

# hardening-1-0-rc2/REQ-137. A process often dies because its database went
# down, and the next boot can meet the same outage. The import used to rename
# every crash file to .failed then, asking for a connection once per file, and
# the crashes were never recorded. Two processes booting together counted one
# crash twice.
RSpec.describe RailsErrorDashboard::Services::CrashCapture, "importing crash files" do
  let(:logs) { RailsErrorDashboard::ErrorLog }
  let(:lookup) { RailsErrorDashboard::Commands::FindOrCreateApplication }
  let(:writer) { RailsErrorDashboard::Commands::FindOrIncrementError }
  let(:day) { 24 * 60 * 60 }

  around do |example|
    Dir.mktmpdir("red_crash_import") { |dir| (@dir = dir) && example.run }
  end

  before do
    RailsErrorDashboard.reset_configuration!
    RailsErrorDashboard.configuration.crash_capture_path = @dir
    allow(RailsErrorDashboard::Services::ErrorBroadcaster).to receive(:available?).and_return(false)
  end

  after { RailsErrorDashboard.reset_configuration! }

  def path(number) = File.join(@dir, "red_crash_#{number}.json")

  def crash(number, type: "CrashError#{number}")
    JSON.generate(exception_class: type, message: "crash", backtrace: [ "app/models/crash.rb:#{number}:in 'load'" ],
      timestamp: Time.now.utc.iso8601, pid: number, ruby_version: RUBY_VERSION, cause_chain: [])
  end

  def crash_file(number, age: 0)
    File.write(path(number), crash(number))
    File.utime(Time.now - age, Time.now - age, path(number))
  end

  def import = described_class.import!

  def files = Dir.children(@dir).sort

  def imported = logs.order(:error_type).pluck(:error_type, :occurrence_count).to_h

  # What the failure log got: the site and the error's class.
  def failure_lines
    lines = []
    allow(RailsErrorDashboard::Services::CaptureFailureLog).to receive(:report).and_wrap_original do |original, site, error, *rest, &detail|
      lines << [ site, error.class ]
      original.call(site, error, *rest, &detail)
    end
    yield
    lines
  end

  kept = "Services::CrashCapture.import! (crash file kept for the next boot)"
  set_aside = "Services::CrashCapture.import! (crash file set aside as .failed)"

  # The last three are StatementInvalid, as a refused row is, but say the
  # connection is gone, the server stopped answering, or there is no database.
  no_connection = [ ActiveRecord::ConnectionNotEstablished, ActiveRecord::ConnectionTimeoutError,
    ActiveRecord::ConnectionFailed, ActiveRecord::AdapterTimeout, ActiveRecord::NoDatabaseError ]

  no_connection.each do |down|
    it "keeps 5 files through an outage, waits for one connection, and imports them on the next boot, after #{down} (hardening-1-0-rc2/REQ-137, hardening-1-0-rc2/REQ-161)" do
      5.times { |number| crash_file(number) }
      allow(RailsErrorDashboard::Application).to receive(:find_by).and_raise(down, "down")

      lines = failure_lines { import }

      expect(RailsErrorDashboard::Application).to have_received(:find_by).once
      expect(files).to eq(Array.new(5) { |number| "red_crash_#{number}.json" })
      expect(lines).to eq([ [ kept, down ] ])

      allow(RailsErrorDashboard::Application).to receive(:find_by).and_call_original
      import

      expect(imported).to eq(Array.new(5) { |number| [ "CrashError#{number}", 1 ] }.to_h)
      expect(files).to eq([])
    end
  end

  no_connection.each do |lost|
    it "stops where the connection was lost, and imports the rest on the next boot, after #{lost} (hardening-1-0-rc2/REQ-137, hardening-1-0-rc2/REQ-161)" do
      3.times { |number| crash_file(number) }
      writes = 0
      allow(writer).to receive(:call).and_wrap_original do |original, *args|
        writes += 1
        raise lost, "down" if writes == 2

        original.call(*args)
      end

      lines = failure_lines { import }
      expect([ writes, logs.count, files.size ]).to eq([ 2, 1, 2 ])
      expect(lines).to eq([ [ kept, lost ] ])

      import
      expect(imported.values).to eq([ 1, 1, 1 ])
      expect(files).to eq([])
    end
  end

  # Not a connection that can't be had: the next file may well be stored.
  [ ActiveRecord::StatementInvalid, ActiveRecord::LockWaitTimeout, ActiveRecord::Deadlocked ].each do |refusal|
    it "keeps the file the database refused with #{refusal}, and imports the others (hardening-1-0-rc2/REQ-137)" do
      3.times { |number| crash_file(number) }
      allow(writer).to receive(:call).and_wrap_original do |original, hash, attributes|
        raise refusal, "refused" if attributes[:error_type] == "CrashError1"

        original.call(hash, attributes)
      end

      lines = failure_lines { import }

      expect(files).to eq([ "red_crash_1.json" ])
      expect(imported.keys).to eq(%w[CrashError0 CrashError2])
      expect(lines).to eq([ [ kept, refusal ] ])
    end
  end

  it "sets aside a file the database still refuses after 7 days, and not before (hardening-1-0-rc2/REQ-137)" do
    crash_file(1, age: 7 * day - 600)
    crash_file(2, age: 7 * day + 600)
    allow(writer).to receive(:call).and_raise(ActiveRecord::StatementInvalid, "refused")

    lines = failure_lines { import }

    expect(files).to eq([ "red_crash_1.json", "red_crash_2.json.failed" ])
    expect(lines).to contain_exactly([ kept, ActiveRecord::StatementInvalid ], [ set_aside, ActiveRecord::StatementInvalid ])
  end

  # The database may have been down for longer than that, or the app stopped.
  [ ActiveRecord::StatementInvalid, ActiveRecord::ConnectionNotEstablished ].each do |refusal|
    it "sets aside, as written, a file already over 7 days old when #{refusal} first refuses it (hardening-1-0-rc2/REQ-137)" do
      crash_file(1, age: 7 * day + 600)
      written = [ File.binread(path(1)), File.mtime(path(1)) ]
      allow(RailsErrorDashboard::Application).to receive(:find_by).and_raise(refusal, "refused")

      import

      expect(files).to eq([ "red_crash_1.json.failed" ])
      expect([ File.binread("#{path(1)}.failed"), File.mtime("#{path(1)}.failed") ]).to eq(written)
    end
  end

  it "imports a file older than 7 days that the database takes (hardening-1-0-rc2/REQ-137)" do
    crash_file(1, age: 30 * day)

    import

    expect(imported).to eq("CrashError1" => 1)
    expect(files).to eq([])
  end

  it "sets aside at once a file that can't be parsed, or that fails for another reason, and imports the rest (hardening-1-0-rc2/REQ-137)" do
    File.write(path(1), "{not json")
    crash_file(2)
    crash_file(3)
    allow(writer).to receive(:call).and_wrap_original do |original, hash, attributes|
      raise ArgumentError, "a bug" if attributes[:error_type] == "CrashError2"

      original.call(hash, attributes)
    end

    lines = failure_lines { import }

    expect(files).to eq([ "red_crash_1.json.failed", "red_crash_2.json.failed" ])
    expect(imported).to eq("CrashError3" => 1)
    expect(lines).to contain_exactly([ set_aside, JSON::ParserError ], [ set_aside, ArgumentError ])
  end

  it "sets aside a file it can't open, and imports the rest" do
    skip "this user can read any file" if Process.uid.zero?
    crash_file(1)
    crash_file(2)
    File.chmod(0o000, path(1))

    import

    expect(files).to eq([ "red_crash_1.json.failed" ])
    expect(imported).to eq("CrashError2" => 1)
  end

  it "says what happened in one line at error, without the message (hardening-1-0-rc2/REQ-137)" do
    RailsErrorDashboard::Services::CaptureFailureLog.reset!
    written = []
    allow(RailsErrorDashboard::Logger).to receive(:error) { |line| written << line }
    crash_file(1)
    allow(writer).to receive(:call).and_raise(ActiveRecord::StatementInvalid, "Failing row contains a secret")

    import

    expect(written).to contain_exactly(/\ACapture failure in Services::CrashCapture\.import! \(crash file kept for the next boot\): ActiveRecord::StatementInvalid/)
    expect(written.sole).not_to include("secret")
  end

  # Another user's file in a temp directory with the sticky bit, or one in a
  # directory that is read-only. It is listed again at every boot.
  describe "a file it can read but not delete" do
    let(:ledger) { RailsErrorDashboard::StormFlushBatch }

    before { skip "this user can delete any file" if Process.uid.zero? }

    after { File.chmod(0o755, @dir) }

    not_deleted = "Services::CrashCapture.import! (crash file stored, but it can't be deleted)"

    it "is imported once, however often the app boots, and goes once it can be deleted (hardening-1-0-rc2/REQ-168)" do
      crash_file(1)
      crash_file(2, age: 8 * day)
      File.chmod(0o555, @dir)

      lines = failure_lines { 3.times { import } }

      expect(imported).to eq("CrashError1" => 1, "CrashError2" => 1)
      expect(files).to eq(%w[red_crash_1.json red_crash_2.json])
      expect(lines.uniq).to eq([ [ not_deleted, Errno::EACCES ] ])

      File.chmod(0o755, @dir)
      import
      expect(imported).to eq("CrashError1" => 1, "CrashError2" => 1)
      expect([ files, ledger.count ]).to eq([ [], 0 ])
    end

    it "is still imported once after retention has run (hardening-1-0-rc2/REQ-168)" do
      RailsErrorDashboard.configuration.retention_days = 7
      crash_file(1)
      File.chmod(0o555, @dir)
      import
      replayed = ledger.create!(digest: "a" * 64, applied_at: 8.days.ago)
      ledger.where.not(id: replayed.id).update_all(applied_at: 8.days.ago)

      RailsErrorDashboard::RetentionCleanupJob.new.perform
      import

      expect(imported).to eq("CrashError1" => 1)
      expect(ledger.exists?(replayed.id)).to be(false)
    end

    it "is told from the next crash under the same name, which is counted (hardening-1-0-rc2/REQ-168)" do
      crash_file(1)
      File.chmod(0o555, @dir)
      import
      File.write(path(1), JSON.generate(JSON.parse(crash(1)).merge("uptime_seconds" => 9)))

      2.times { import }

      expect(imported).to eq("CrashError1" => 2)
    end

    it "is told from another file with the same contents (hardening-1-0-rc2/REQ-168)" do
      crash_file(1)
      FileUtils.cp(path(1), path(2))
      File.chmod(0o555, @dir)

      2.times { import }

      expect(imported).to eq("CrashError1" => 2)
    end

    it "is stored where the ledger's table isn't there yet (hardening-1-0-rc2/REQ-168)" do
      allow(ledger).to receive(:table_exists?).and_return(false)
      crash_file(1)
      File.chmod(0o555, @dir)

      expect { import }.not_to raise_error
      expect(imported).to eq("CrashError1" => 1)
    end
  end

  it "counts a crash once when the process died between storing it and deleting its file (hardening-1-0-rc2/REQ-168)" do
    crash_file(1)
    allow(File).to receive(:delete).with(path(1)).and_raise(Interrupt)
    expect { import }.to raise_error(Interrupt)

    allow(File).to receive(:delete).and_call_original
    import

    expect(imported).to eq("CrashError1" => 1)
    expect(files).to eq([])
  end

  it "remembers nothing of a crash it couldn't store, and stores it on the next boot (hardening-1-0-rc2/REQ-168)" do
    crash_file(1)
    allow(writer).to receive(:call).and_raise(ActiveRecord::StatementInvalid, "refused")
    import
    expect(RailsErrorDashboard::StormFlushBatch.count).to eq(0)

    allow(writer).to receive(:call).and_call_original
    import
    expect(imported).to eq("CrashError1" => 1)
    expect([ files, RailsErrorDashboard::StormFlushBatch.count ]).to eq([ [], 0 ])
  end

  # On a file system without locks two processes can store one file.
  it "counts a crash once when another process stores it first (hardening-1-0-rc2/REQ-168)" do
    crash_file(1)
    allow_any_instance_of(File).to receive(:flock).and_raise(Errno::ENOTSUP)
    asked = 0
    allow(RailsErrorDashboard::StormFlushBatch).to receive(:exists?).and_wrap_original do |original, *args|
      asked += 1
      next original.call(*args) unless asked == 1

      # The other process commits, and is about to delete the file.
      RailsErrorDashboard::StormFlushBatch.create!(**args.first, applied_at: Time.current)
      create(:error_log, error_type: "CrashError1", occurrence_count: 1)
      false
    end

    lines = failure_lines { import }

    expect(asked).to eq(2)
    expect(imported).to eq("CrashError1" => 1)
    expect([ files, lines ]).to eq([ [], [] ])
  end

  describe "with another process importing" do
    # A second import that starts while the first one writes the row. A lock
    # belongs to the open file, so one process can stand for two.
    it "counts the crash once (hardening-1-0-rc2/REQ-137)" do
      crash_file(1)
      depth = 0
      allow(writer).to receive(:call).and_wrap_original do |original, *args|
        depth += 1
        import if depth == 1
        original.call(*args)
      end

      lines = failure_lines { import }

      expect(depth).to eq(1)
      expect(imported).to eq("CrashError1" => 1)
      expect(files).to eq([])
      expect(lines).to eq([])
    end

    it "leaves a file it holds, and takes it once it lets go (hardening-1-0-rc2/REQ-137)" do
      crash_file(1)

      File.open(path(1)) do |other|
        other.flock(File::LOCK_EX)
        import
        expect([ files, logs.count ]).to eq([ [ "red_crash_1.json" ], 0 ])
      end

      import
      expect(imported).to eq("CrashError1" => 1)
    end

    it "says nothing about a file it imported after the listing (hardening-1-0-rc2/REQ-137)" do
      crash_file(2)
      allow(Dir).to receive(:glob).and_call_original
      allow(Dir).to receive(:glob).with("red_crash_*.json", base: @dir).and_return(%w[red_crash_1.json red_crash_2.json])

      lines = failure_lines { import }

      expect(Dir).to have_received(:glob).with("red_crash_*.json", base: @dir)
      expect(imported).to eq("CrashError2" => 1)
      expect([ files, lines ]).to eq([ [], [] ])
    end

    # The other process deletes the file between this one's open and its lock.
    # A process that crashes then writes a new one at the same path.
    { "is gone" => nil, "is another crash's" => 7 }.each do |what, next_crash|
      it "leaves alone a file that #{what} by the time it is locked (hardening-1-0-rc2/REQ-137)" do
        crash_file(1)
        replaced = false
        allow_any_instance_of(File).to receive(:flock).and_wrap_original do |original, *args|
          unless replaced
            replaced = true
            File.delete(path(1))
            File.write(path(1), crash(next_crash)) if next_crash
          end
          original.call(*args)
        end

        lines = failure_lines { import }

        expect([ replaced, logs.count, lines ]).to eq([ true, 0, [] ])
        expect(files).to eq(next_crash ? [ "red_crash_1.json" ] : [])

        import
        expect(imported).to eq(next_crash ? { "CrashError7" => 1 } : {})
      end
    end

    it "imports without a lock on a file system that has none (hardening-1-0-rc2/REQ-137)" do
      crash_file(1)
      allow_any_instance_of(File).to receive(:flock).and_raise(Errno::ENOTSUP)

      import

      expect(imported).to eq("CrashError1" => 1)
      expect(files).to eq([])
    end
  end
end
