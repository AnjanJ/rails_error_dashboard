# frozen_string_literal: true

require "rails_helper"
require "net/http"
require "open3"
require "tmpdir"

# hardening-1-0-rc2/REQ-140 (T127). Every chaos run started its servers on the
# same ports, and before each start killed whatever held the port. Two
# `full_http` runs at once in two checkouts ended with one failing 21
# assertions: its server was killed, and its phases then ran against the other
# checkout's server. A program of the developer's own on the port was killed
# too. A server now takes a port the OS picks and is stopped by its own pid.
RSpec.describe "The chaos tests' servers" do
  let(:root) { RailsErrorDashboard::Engine.root }
  let(:library) { root.join("test/pre_release/lib/server.sh") }
  let(:scripts) { %w[bin/pre-release-test bin/full-integration-test].to_h { |path| [ path, root.join(path).read ] } }

  # Stands in for an app's bin/rails: `server -p PORT` binds the port, logs
  # what Puma logs, and answers every request with the app's folder and pid.
  let(:fake_rails) do
    <<~RUBY
      #!#{RbConfig.ruby}
      require "socket"
      abort "unexpected arguments: \#{ARGV}" unless ARGV[0, 2] == [ "server", "-p" ]
      trap("TERM") { exit!(0) }
      server = TCPServer.new("127.0.0.1", Integer(ARGV[2]))
      sleep Float(ENV.fetch("BOOT_SECONDS", "0"))
      $stdout.sync = true
      puts "=> Booting Puma", "* Listening on http://127.0.0.1:\#{server.addr[1]}", "Use Ctrl-C to stop"
      loop do
        client = server.accept
        client.readpartial(1024)
        body = "\#{File.basename(Dir.pwd)} \#{Process.pid}"
        client.write("HTTP/1.1 200 OK\\r\\nContent-Length: \#{body.size}\\r\\nConnection: close\\r\\n\\r\\n\#{body}")
        client.close
      end
    RUBY
  end

  around { |example| Dir.mktmpdir { |dir| @dir = dir; example.run } }

  # An app folder whose bin/rails is the given script.
  def create_app(name, rails = fake_rails)
    app = File.join(@dir, name)
    FileUtils.mkdir_p(File.join(app, "bin"))
    File.write(File.join(app, "bin/rails"), rails)
    File.chmod(0o755, File.join(app, "bin/rails"))
    app
  end

  # The shell a chaos script gives server.sh.
  def prelude
    <<~SH
      set -uo pipefail
      log_step() { :; }; log_success() { :; }; log_error() { echo "ERROR: $1"; }
      source "#{library}"
    SH
  end

  # In a process group of its own, killed with whatever it started if it takes
  # over a minute: a wait for a server that was never stopped would not end.
  def run_shell(body, env = {})
    env = { "SERVER_BOOT_TIMEOUT" => "30" }.merge(env)
    Open3.popen2e(env, "bash", "-c", prelude + body, pgroup: true) do |stdin, output, shell|
      stdin.close
      timed_out = shell.join(60).nil?
      Process.kill("KILL", -shell.pid) if timed_out
      raise "the shell was still running after a minute" if timed_out

      [ output.read, shell.value ]
    end
  end

  def alive?(pid)
    Process.kill(0, pid)
    true
  rescue Errno::ESRCH
    false
  end

  # A server that was sent TERM but not waited for takes a moment to go.
  def gone?(pid)
    100.times { alive?(pid) ? sleep(0.1) : (return true) }
    false
  end

  it "are started by one function in both scripts, on no fixed port" do
    expect(library.read.scan(/^[^#\n]*bin\/rails server.*$/)).to contain_exactly(a_string_including("server -p 0 "))
    scripts.each_value do |script|
      expect(script).to include('source "$GEM_DIR/test/pre_release/lib/server.sh"')
      expect(script).not_to match(/^[^#\n]*bin\/rails server/)
      expect(script).not_to match(/\b(?:309\d|310\d)\b/)
    end
    expect(scripts["bin/pre-release-test"].scan(/^  if ! start_server "\$app_dir"; then$/).size).to eq(2)
    expect(scripts["bin/full-integration-test"].scan(/^  if ! start_server "\$app_dir"; then$/).size).to eq(1)
  end

  it "are never stopped by looking up who holds a port" do
    [ library.read, *scripts.values ].each { |script| expect(script).not_to match(/\b(?:lsof|fuser|pkill|killall)\b/) }
  end

  it "keep every file of a run in a folder of its own" do
    folders = { "bin/pre-release-test" => "/tmp/pre_release_test_XXXXXX", "bin/full-integration-test" => "/tmp/integration_test_XXXXXX" }

    scripts.each do |path, script|
      expect(script).to include("TEST_DIR=$(mktemp -d #{folders.fetch(path)}) || exit 1\n")
      # A path under an app ("$app_dir"/tmp/...) is not the machine's /tmp.
      expect(script.scan(%r{(?<!["\w])/tmp/\w+})).to eq([ folders.fetch(path) ])
    end
  end

  it "run side by side in two runs, each run reaching and stopping only its own" do
    apps = [ create_app("first"), create_app("second") ]
    first_done = File.join(@dir, "first_done")
    ready = apps.map { |app| "#{app}/ready" }
    # Each run waits until both servers are up. The first stops its server;
    # the second then asks its own again.
    bodies = apps.each_with_index.map do |app, index|
      <<~SH
        start_server "#{app}" || exit 1
        touch "#{ready[index]}"
        for i in $(seq 300); do [ -e "#{ready[1 - index]}" ] && break; sleep 0.1; done
        echo "$SERVER_PORT $(curl -s "http://localhost:$SERVER_PORT/up")"
        #{index == 0 ? "" : %(for i in $(seq 300); do [ -e "#{first_done}" ] && break; sleep 0.1; done)}
        #{index == 0 ? "" : 'echo "$SERVER_PORT $(curl -s "http://localhost:$SERVER_PORT/up")"'}
        stop_server "$SERVER_PID"
        kill -0 "$SERVER_PID" 2>/dev/null && echo "still running"
        #{index == 0 ? %(touch "#{first_done}") : ""}
        exit 0
      SH
    end

    first, second = bodies.map { |body| Thread.new { run_shell(body).first.lines(chomp: true) } }.map(&:value)

    expect(first).to contain_exactly(match(/\A\d+ first \d+\z/))
    expect(second).to contain_exactly(match(/\A\d+ second \d+\z/), second.first).and(have_attributes(size: 2))
    expect(first.first[/\A\d+/]).not_to eq(second.first[/\A\d+/])
  end

  it "give an app's second server its own port, not the one in the first server's log" do
    app = create_app("twice")

    output, = run_shell(<<~SH, "BOOT_SECONDS" => "0.7")
      start_server "#{app}" && echo "$SERVER_PID $(curl -s "http://localhost:$SERVER_PORT/up")"
      # Left running: a port read from its log would be answered, by the wrong server.
      start_server "#{app}" && echo "$SERVER_PID $(curl -s "http://localhost:$SERVER_PORT/up")"
    SH

    expect(output.lines(chomp: true)).to match([ /\A(\d+) twice \1\z/, /\A(\d+) twice \1\z/ ])
    expect(output.lines.uniq.size).to eq(2)
  end

  it "are stopped however the run ends, and nothing else is" do
    app = create_app("left_running")
    bystander = Process.spawn(RbConfig.ruby, "-rsocket", "-e", 's = TCPServer.new("127.0.0.1", 0); sleep')

    %w[exit\ 3 kill\ -TERM\ $$ kill\ -INT\ $$].each do |ending|
      output, = run_shell(<<~SH)
        start_server "#{app}" && echo "$SERVER_PID"
        #{ending}
      SH
      pid = Integer(output[/\A\d+/])
      expect(gone?(pid)).to be(true), "the server outlived a run that ended with `#{ending}`"
    end
    expect(alive?(bystander)).to be(true)
  ensure
    Process.kill("KILL", bystander)
    Process.wait(bystander)
  end

  it "forget a stopped server's pid, which another process can have by then" do
    output, = run_shell(<<~SH)
      start_server "#{create_app("one")}"; one=$SERVER_PID
      start_server "#{create_app("two")}"; two=$SERVER_PID
      stop_server "$one"
      [ "${STARTED_PIDS[*]}" = "$two" ] && echo "only the second is left"
      stop_server "$two"
      echo "left: ${#STARTED_PIDS[@]}"
    SH

    expect(output).to eq("only the second is left\nleft: 0\n")
  end

  it "fail the start, with the log shown and no process left, when one dies or never listens" do
    dies = create_app("dies", "#!/bin/sh\necho 'boot failed: no such table'\nexit 1\n")
    hangs = create_app("hangs", "#!/bin/sh\ntrap '' TERM\necho 'still booting'\nwhile :; do sleep 0.2; done\n")

    output, = run_shell(%(start_server "#{dies}"; echo "status $? left ${#STARTED_PIDS[@]}"\n))
    expect(output).to include("ERROR: Server failed to start", "boot failed: no such table", "status 1 left 0")

    output, = run_shell(%(start_server "#{hangs}"; echo "status $? left ${#STARTED_PIDS[@]} pid $SERVER_PID"\n), "SERVER_BOOT_TIMEOUT" => "1")
    expect(output).to include("ERROR: Server failed to start", "still booting", "status 1 left 0")
    expect(gone?(Integer(output[/pid (\d+)/, 1]))).to be(true)
  end
end
