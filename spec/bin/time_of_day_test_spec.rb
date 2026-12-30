# frozen_string_literal: true

require "spec_helper"
require "fileutils"
require "open3"
require "rbconfig"
require "socket"
require "tmpdir"
require "uri"

# bin/time-of-day-test runs the suite in a process whose clock starts at a
# chosen time (hardening-1-0-rc2/REQ-106). These run the script itself, on
# small spec files of their own. The examples that need a faked clock run on
# macOS with libfaketime installed (and PostgreSQL's or MySQL's programs, where
# they start a server); CI has none of it, and there they skip.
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

  # Passes when the server's now() is within a second of Ruby's, and records the
  # server it ran on.
  let(:clocks_spec) do
    path = File.join(dir, "clocks_spec.rb")
    File.write(path, <<~RUBY)
      require "uri"
      RSpec.describe "the server's clock" do
        it "is Ruby's" do
          url = ENV.fetch("DATABASE_URL")
          File.write(#{ran.inspect}, url)
          uri = URI(url)
          server =
            if uri.scheme == "postgres"
              require "pg"
              PG.connect(host: uri.host, port: uri.port, user: uri.user, dbname: "red_test")
                .exec("SELECT extract(epoch FROM now())").getvalue(0, 0)
            else
              require "trilogy"
              Trilogy.new(host: uri.host, port: uri.port, username: uri.user, database: "red_test")
                .query("SELECT unix_timestamp(now(6))").first.first
            end
          expect(Float(server)).to be_within(1).of(Time.now.to_f)
          expect(Time.now.utc.strftime("%F %T")).to match(/ 00:00:[345]/)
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

  def needs_programs(*names)
    missing = names.reject { |name| ENV["PATH"].split(":").any? { |path| File.executable?(File.join(path, name)) } }
    skip "needs #{missing.join(", ")}" if missing.any?
  end

  # A copy of the script, in a checkout's shape, with one line changed.
  def changed_script(from, to)
    FileUtils.mkdir_p(File.join(dir, "bin"))
    path = File.join(dir, "bin", "time-of-day-test")
    source = File.read(script)
    expect(source.scan(from).size).to eq(1)
    File.write(path, source.sub(from, to))
    path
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
  it "refuses a running database server, whose clock it can't fake (hardening-1-0-rc2/REQ-106)" do
    [ [], %w[--database postgresql], %w[--database mysql] ].each do |options|
      output, status = run_script(*options, hour_ago_spec, env: { "DATABASE_URL" => "postgres://localhost/none" })

      expect(output).to include("a server whose clock isn't faked", "--database postgresql")
      expect(status).to eq(2)
    end
    expect(File).not_to exist(ran)
  end

  it "refuses a database it doesn't know, or whose programs are missing (hardening-1-0-rc2/REQ-106)" do
    output, status = run_script("--database", "oracle", hour_ago_spec)
    expect(output).to include("--database takes sqlite, postgresql, mysql", "oracle")
    expect(status).to eq(2)

    { "postgresql" => "initdb, postgres, psql", "mysql" => "mysqld, mysql, mysql_tzinfo_to_sql" }.each do |name, programs|
      output, status = run_script("--database", name, hour_ago_spec, env: { "PATH" => dir })
      expect(output).to include("--database #{name} needs #{programs}")
      expect(status).to eq(2)
    end
    expect(File).not_to exist(ran)
  end

  { "postgresql" => %w[initdb postgres psql], "mysql" => %w[mysqld mysql mysql_tzinfo_to_sql] }.each do |name, programs|
    it "gives a #{name} server of its own the suite's clock, and stops it (hardening-1-0-rc2/REQ-106)" do
      needs_libfaketime
      needs_programs(*programs)

      output, status = run_script("--database", name, "--at", "00:00:30", "--options", File::NULL, clocks_spec)

      expect(output).to match(/SQL now\(\) is 0\.\d+ s from Time\.now, a sleep of 0\.1 s took 0\.\d+ s/)
      expect(output).to match(/1 example, 0 failures.*passed  \d{4}-\d\d-\d\d 00:00:30 UTC/m)
      expect(status).to eq(0)
      port = URI(File.read(ran)).port
      expect { TCPSocket.new("127.0.0.1", port).close }.to raise_error(Errno::ECONNREFUSED)
    end

    it "runs no suite when the #{name} server keeps the real clock (hardening-1-0-rc2/REQ-106)" do
      needs_libfaketime
      needs_programs(*programs)
      unfaked = changed_script("server.start(environment)", 'server.start({ "TZ" => "UTC" })')

      output, status = run_script("--database", name, "--at", "2026-02-28 12:00:00", "--options", File::NULL, clocks_spec, path: unfaked)

      expect(output).to match(/SQL now\(\) is \d{5,}\.\d+ s from Time\.now/)
      expect(output).to include("This suite wasn't run")
      expect(status).to eq(2)
      expect(File).not_to exist(ran)
    end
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

    hookless = changed_script("return pthread_cond_timedwait(c, m, &r);", "return pthread_cond_timedwait(c, m, abs);")

    output, status = run_script("--options", File::NULL, hour_ago_spec, path: hookless)

    # Named in this order: the three starts a run without --at has.
    expect(output).to match(/Starts: \S+ 00:00:30, \S+ 00:59:59, \d{4}-12-31 23:59:59 UTC/)
    expect(output).to match(/a day ahead.*: hung/)
    expect(output).to include("No suite was run")
    expect(status).to eq(2)
    expect(File).not_to exist(ran)
  end
end
