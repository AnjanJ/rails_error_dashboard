# frozen_string_literal: true

require "spec_helper"
require "fileutils"
require "open3"
require "rbconfig"
require "tmpdir"

# bin/time-of-day-test runs the suite in a process whose clock starts at a
# chosen time (hardening-1-0-rc2/REQ-106). These run the script itself, on
# small spec files of their own. The examples that need a faked clock run on
# macOS with libfaketime installed; CI has neither, and there they skip.
RSpec.describe "bin/time-of-day-test" do
  let(:script) { File.expand_path("../../bin/time-of-day-test", __dir__) }
  let(:dir) { Dir.mktmpdir("time-of-day-test-spec") }
  let(:ran) { File.join(dir, "ran") }

  # Passes except in the first hour of the UTC day, and records that it ran.
  let(:hour_ago_spec) do
    path = File.join(dir, "hour_ago_spec.rb")
    File.write(path, <<~RUBY)
      RSpec.describe "an hour ago" do
        it "is today" do
          File.write(#{ran.inspect}, "ran")
          now = Time.now.utc
          expect((now - 3600).day).to eq(now.day)
        end
      end
    RUBY
    path
  end

  after { FileUtils.rm_rf(dir) }

  # The suite may itself be running under this script, so a child gets none of
  # the outer run's clock, and none of this run's database or rspec options.
  def run_script(*args, path: script, env: {})
    clean = %w[DYLD_INSERT_LIBRARIES DYLD_FORCE_FLAT_NAMESPACE FAKETIME FAKETIME_SHARED LIBFAKETIME
               DATABASE_URL SPEC_OPTS].to_h { |name| [ name, nil ] }
    output, status = Open3.capture2e(clean.merge(env), RbConfig.ruby, path, *args)
    [ output, status.exitstatus ]
  end

  # `--options` keeps the repository's .rspec, and so SimpleCov, out of it.
  def run_at(start)
    run_script("--at", start, "--options", File::NULL, hour_ago_spec)
  end

  def needs_libfaketime
    installed = %w[/opt/homebrew /usr/local].any? do |prefix|
      File.exist?("#{prefix}/opt/libfaketime/lib/faketime/libfaketime.1.dylib")
    end
    skip "macOS with libfaketime only" unless installed
  end

  it "refuses to run when libfaketime is missing (hardening-1-0-rc2/REQ-106)" do
    output, status = run_script("--options", File::NULL, hour_ago_spec, env: { "LIBFAKETIME" => File.join(dir, "none.dylib") })

    expect(output).to include("libfaketime is missing", "brew install libfaketime")
    expect(status).to eq(2)
    expect(File).not_to exist(ran)
  end

  it "refuses a start it can't read (hardening-1-0-rc2/REQ-106)" do
    [ "25:00:00", "2026-02-30 12:00:00", "noon", nil ].each do |start|
      output, status = run_script(*[ "--at", start ].compact)

      expect(output).to include("--at takes")
      expect(status).to eq(2)
    end
  end

  # SQL now() would come from the server's own clock and disagree with Ruby's.
  it "refuses a database server, whose clock it doesn't fake (hardening-1-0-rc2/REQ-106)" do
    output, status = run_script(hour_ago_spec, env: { "DATABASE_URL" => "postgres://localhost/none" })

    expect(output).to include("SQLite only")
    expect(status).to eq(2)
    expect(File).not_to exist(ran)
  end

  it "proves timed waits a day behind and a day ahead, then fails what depends on the hour (hardening-1-0-rc2/REQ-106)" do
    needs_libfaketime

    output, status = run_at("00:00:30")
    expect(output).to match(/a day behind.*: Thread#join\(0\.1\) took 0\.\d+ s/)
    expect(output).to match(/a day ahead.*: Thread#join\(0\.1\) took 0\.\d+ s/)
    expect(output).to match(/1 example, 1 failure.*FAILED  \d{4}-\d\d-\d\d 00:00:30 UTC/m)
    expect(status).to eq(1)

    output, status = run_at("12:00:00")
    expect(output).to match(/1 example, 0 failures.*passed  \d{4}-\d\d-\d\d 12:00:00 UTC/m)
    expect(status).to eq(0)
  end

  # Without the hook a wait ahead of the real clock lasts as long as the clock
  # is ahead: T95's first run sat at 0% CPU for 3.5 hours.
  it "runs no suite when a timed wait hangs ahead of the real clock (hardening-1-0-rc2/REQ-106)" do
    needs_libfaketime

    FileUtils.mkdir_p(File.join(dir, "bin"))
    hookless = File.join(dir, "bin", "time-of-day-test")
    source = File.read(script)
    File.write(hookless, source.sub("return pthread_cond_timedwait(c, m, &r);", "return pthread_cond_timedwait(c, m, abs);"))
    expect(File.read(hookless)).not_to eq(source)

    output, status = run_script("--options", File::NULL, hour_ago_spec, path: hookless)

    # Named in this order: the three starts a run without --at has.
    expect(output).to match(/Starts: \S+ 00:00:30, \S+ 00:59:59, \d{4}-12-31 23:59:59 UTC/)
    expect(output).to match(/a day ahead.*: hung/)
    expect(output).to include("No suite was run")
    expect(status).to eq(2)
    expect(File).not_to exist(ran)
  end
end
