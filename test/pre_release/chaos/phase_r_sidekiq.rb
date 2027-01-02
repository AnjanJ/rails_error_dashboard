# frozen_string_literal: true

# ============================================================================
# CHAOS TEST PHASE R: A real Sidekiq process (hardening-1-0-rc2/REQ-190)
# A job that fails in Sidekiq is stored as its own error, once, whether or not
# Sidekiq retries it. Sidekiq's own signals (an interrupted iterable job, a job
# killed at shutdown) are not stored.
#
# bin/pre-release-test full_sidekiq runs it, on the Sidekiq in SIDEKIQ_VERSION.
# It needs Redis, and empties the database REDIS_URL names.
#
# Run with: bin/rails runner test/pre_release/chaos/phase_r_sidekiq.rb
# ============================================================================

require File.expand_path("../lib/test_harness.rb", __dir__)
require "fileutils"
require "sidekiq/api"

PreReleaseTestHarness.reset!
PreReleaseTestHarness.header("CHAOS TEST PHASE R: SIDEKIQ")

abort "REDIS_URL must name database 14, which this phase empties" unless ENV["REDIS_URL"].to_s.end_with?("/14")
abort "Another Sidekiq is using #{ENV['REDIS_URL']}" if Sidekiq::ProcessSet.new.size > 0

def mono = Process.clock_gettime(Process::CLOCK_MONOTONIC)

def wait_until(seconds)
  deadline = mono + seconds
  until (met = yield)
    return false if mono > deadline
    sleep 0.25
  end
  met
end

# A Sidekiq of this phase's own, stopped by its pid however the block ends.
# Yields a lambda that stops it, for the checks a stopped Sidekiq is part of.
#
# Eight threads, so every job of R1 runs at once, and a database pool larger
# than that, as Sidekiq asks of an app. With Rails' default of 5 the failing
# jobs' captures queued for connections, and on CI's slower runner some waited
# past capture_connection_timeout and were given up (logged once a minute, as
# REQ-20 designs), which made R1 fail there only.
SIDEKIQ_THREADS = 8

def with_sidekiq(log, env = {})
  env = { "RAILS_MAX_THREADS" => (SIDEKIQ_THREADS + 2).to_s }.merge(env)
  pid = Process.spawn(env, "bundle", "exec", "sidekiq", "-e", "production", "-c", SIDEKIQ_THREADS.to_s, "-t", "3",
    "-q", "critical", "-q", "default", "-q", "error_notifications", out: log, err: log, chdir: Rails.root.to_s)
  stop = lambda do
    next true unless pid
    Process.kill("TERM", pid)
    stopped = wait_until(30) { Process.wait(pid, Process::WNOHANG) }
    unless stopped
      Process.kill("KILL", pid)
      Process.wait(pid)
    end
    pid = nil
    stopped
  end
  unless wait_until(90) { Sidekiq::ProcessSet.new.any? { |process| process["pid"] == pid } }
    puts File.read(log).lines.last(20)
    raise "Sidekiq did not start"
  end
  yield stop
ensure
  stop&.call
end

# Uncached: another process writes the rows, and the runner's query cache would
# keep the first answer.
def rows = RailsErrorDashboard::ErrorLog.uncached { RailsErrorDashboard::ErrorLog.order(:id).to_a }
def row(type) = rows.find { |error| error.error_type == type }
def params_of(type) = JSON.parse(row(type)&.request_params.presence || "{}")
def app_frame(type) = row(type)&.backtrace.to_s.lines.find { |line| line.include?("app/jobs/chaos_sidekiq.rb") }.to_s
def reset_queue = Sidekiq.redis { |redis| redis.call("FLUSHDB") }
def started?(job) = Rails.root.join("tmp", "started_#{job}").exist?

jobs = ChaosSidekiq
version = Gem::Version.new(Sidekiq::VERSION)

PreReleaseTestHarness.section("R0: The app runs the Sidekiq asked for")
asked = ENV.fetch("SIDEKIQ_VERSION", "")
assert "R0: Sidekiq #{asked} (#{version}), Rails #{Rails.version}", "#{version}.".start_with?("#{asked}.")
puts ""

begin
  reset_queue
  RailsErrorDashboard::ErrorLog.destroy_all

  failures = {
    "PlainArgument" => "ArgumentError", "PlainNoMethod" => "NoMethodError", "NoRetry" => "IOError",
    "RetriedOnce" => "EOFError", "OwnCause" => "FloatDomainError", "ReportedThenRaised" => "RangeError",
    "WarnedThenRaised" => "EncodingError", "InlineInside" => "ZeroDivisionError"
  }
  active = { "ActiveArgument" => "TypeError", "ActiveKey" => "KeyError" }
  jids = {}
  killed = %w[Killed KilledWithOwnError]
  killed << "Iterable" if version >= Gem::Version.new("7.3.0")

  with_sidekiq(Rails.root.join("log/sidekiq-sync.log").to_s, "RED_ASYNC" => "false") do |stop|
    failures.each_key { |job| jids[job] = jobs.const_get(job).perform_async }
    active.each_key { |job| jobs.const_get(job).perform_later(7) }
    jids["Missing"] = Sidekiq::Client.push("class" => "ChaosMissingJob", "args" => [], "retry" => false)

    PreReleaseTestHarness.section("R1: Every failure is its own group")
    # RetriedOnce ends in the dead set after its one retry, at most 11 seconds
    # later plus Sidekiq's poll.
    done = wait_until(60) { Sidekiq::DeadSet.new.size == 1 && Sidekiq::RetrySet.new.size == 8 && Sidekiq::Queue.all.sum(&:size).zero? }
    assert "R1: every job ran", done, "dead #{Sidekiq::DeadSet.new.size}, retries #{Sidekiq::RetrySet.new.size}"
    killed.each { |job| jobs.const_get(job).perform_async }
    assert "R1: the jobs for the shutdown are running", wait_until(30) { killed.all? { |job| started?(job) } }
    assert "R1: Sidekiq stopped on TERM", stop.call
  end
  failures.merge(active).each do |job, type|
    expected = job == "RetriedOnce" ? 2 : 1
    assert "R1: #{job} is stored as #{type}, #{expected} time(s)", row(type)&.occurrence_count == expected,
      "count #{row(type)&.occurrence_count.inspect}"
    # Ruby puts the class in a frame from 3.4.
    method = RUBY_VERSION >= "3.4" ? "#{job}#perform" : "perform"
    assert "R1: #{type}'s first app frame is #{job}'s", app_frame(type).include?(method), app_frame(type)
  end
  frames = failures.merge(active).values.map { |type| app_frame(type)[/chaos_sidekiq\.rb:\d+/] }
  assert "R1: no two have the same app frame", frames.compact.uniq.size == failures.size + active.size, frames.inspect
  assert "R1: no two have the same fingerprint", rows.map(&:error_hash).uniq.size == rows.size
  puts ""

  PreReleaseTestHarness.section("R2: A plain job's class, id, queue and retry count")
  failures.each do |job, type|
    params = params_of(type)
    assert "R2: #{job}", params.values_at("job_class", "job_id", "queue") == [ "ChaosSidekiq::#{job}", jids[job], "critical" ] &&
      params.key?("retry_count") && row(type).request_url == "Sidekiq: ChaosSidekiq::#{job}", params.inspect
  end
  assert "R2: the retried run has Sidekiq's retry count", params_of("EOFError")["retry_count"] == 0, params_of("EOFError").inspect
  active.each do |job, type|
    assert "R2: #{job} keeps Active Job's own details", params_of(type).values_at("job_class", "arguments") == [ "ChaosSidekiq::#{job}", [ 7 ] ],
      params_of(type).inspect
  end
  missing = params_of("NameError")
  assert "R2: a class that doesn't load is stored once, with its name and id",
    row("NameError")&.occurrence_count == 1 && missing.values_at("job_class", "job_id") == [ "ChaosMissingJob", jids["Missing"] ], missing.inspect
  puts ""

  PreReleaseTestHarness.section("R3: What Sidekiq puts back on the queue is not stored")
  queued = Sidekiq::Queue.new("critical").map { |job| job.klass.demodulize }
  # So R3 can't pass on jobs that were never interrupted.
  assert "R3: #{killed.join(', ')} went back on the queue", queued.sort == killed.sort, queued.inspect
  expected = (failures.values + active.values + [ "NameError" ]).sort
  # InlineInside runs NoRetry inline and rescues it: not a second IOError.
  assert "R3: nothing else is stored", rows.map(&:error_type).sort == expected, (rows.map(&:error_type) - expected).inspect
  puts ""

  PreReleaseTestHarness.section("R4: The same with async_logging on")
  reset_queue
  with_sidekiq(Rails.root.join("log/sidekiq-async.log").to_s, "RED_ASYNC" => "true") do |stop|
    jid = jobs::AsyncPlain.perform_async
    jobs::AsyncActive.perform_later(7)
    wait_until(30) { row("ThreadError") && row("FiberError") }
    stop.call
    assert "R4: a plain job", row("ThreadError")&.occurrence_count == 1 &&
      params_of("ThreadError").values_at("job_class", "job_id", "queue") == [ "ChaosSidekiq::AsyncPlain", jid, "critical" ],
      params_of("ThreadError").inspect
    assert "R4: an Active Job job", row("FiberError")&.occurrence_count == 1 &&
      params_of("FiberError")["job_class"] == "ChaosSidekiq::AsyncActive", params_of("FiberError").inspect
    assert "R4: nothing else is stored", rows.size == expected.size + 2, rows.map(&:error_type).inspect
  end
ensure
  reset_queue
end

# A failure here is usually seen on CI only, where the app is gone afterwards:
# print what RED logged in the Sidekiq processes, and what was stored.
if PreReleaseTestHarness.failed.positive?
  puts "DIAG: RED's own log lines in the Sidekiq processes:"
  %w[sidekiq-sync.log sidekiq-async.log].each do |name|
    path = Rails.root.join("log", name)
    next unless path.exist?

    lines = path.readlines.grep(/RailsErrorDashboard|ErrorReporter|LogError|capture|Capture/).last(40)
    puts "DIAG: -- #{name} (#{lines.size} lines)", *lines.map { |line| "DIAG:    #{line.chomp[0, 400]}" }
  end
  puts "DIAG: -- stored: #{rows.map { |error| [ error.error_type, error.occurrence_count ] }.inspect}"
end

exit PreReleaseTestHarness.summary("PHASE R")
