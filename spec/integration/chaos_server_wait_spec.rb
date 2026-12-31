# frozen_string_literal: true

require "rails_helper"
require "socket"
require "tempfile"

# hardening-1-0-rc2/REQ-105. The chaos tests start a Rails server in
# production mode and wait for it before they send requests. They waited a
# fixed 8 seconds and then failed the whole app with "Server failed to start",
# so on a loaded machine a server that was still booting failed a release
# check (2026-12-27, on rc.3's release head: 1 app of 7, with the server's log
# ending at "application starting in production"). They now wait until the
# server answers, its process has exited, or a deadline long enough for a slow
# machine has passed.
RSpec.describe "The chaos tests' wait for a server they started" do
  let(:library) { RailsErrorDashboard::Engine.root.join("test/pre_release/lib/server.sh").read }
  let(:function) { library[/^wait_for_server\(\) \{\n.*?^\}\n/m] }

  # Runs wait_for_server in a shell of its own, on a log that says Puma listens
  # on the port. Returns [exit status, seconds].
  # A wait that never returns is killed after a minute and reported as nil.
  def wait_for_server(port, pid, deadline)
    log = Tempfile.create("server_log")
    log.write("=> Booting Puma\n* Listening on http://0.0.0.0:#{port}\nUse Ctrl-C to stop\n")
    log.close
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    shell = Process.spawn("bash", "-c", "#{function}\nwait_for_server #{log.path} #{pid} #{deadline}", out: File::NULL, err: File::NULL)
    elapsed = -> { Process.clock_gettime(Process::CLOCK_MONOTONIC) - started }
    sleep 0.05 until Process.wait(shell, Process::WNOHANG) || elapsed.call > 60
    return [ $?.exitstatus, elapsed.call ] if $?&.pid == shell && $?.exited?

    Process.kill("KILL", shell)
    Process.wait(shell)
    [ nil, elapsed.call ]
  ensure
    File.delete(log.path)
  end

  # A port nothing listens on.
  def free_port
    server = TCPServer.new("127.0.0.1", 0)
    server.addr[1]
  ensure
    server&.close
  end

  # Answers every request on the port with 200, from `delay` seconds on.
  def serve_after(port, delay)
    Thread.new do
      sleep delay
      server = TCPServer.new("127.0.0.1", port)
      loop do
        client = server.accept
        client.readpartial(1024)
        client.write("HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nok")
        client.close
      end
    end
  end

  it "is one function, used for every server the chaos scripts start" do
    expect(function).to be_present
    expect(library.scan(/^\s+if ! wait_for_server "\$log" "\$SERVER_PID"; then$/).size).to eq(1)
    # No other readiness check is left beside it.
    scripts = %w[bin/pre-release-test bin/full-integration-test].map { |path| RailsErrorDashboard::Engine.root.join(path).read }
    expect([ library, *scripts ].join.scan(%r{curl [^\n]*/up\b}).size).to eq(1)
  end

  it "returns once a server that is slow to boot answers" do
    port = free_port
    server = serve_after(port, 1.5)

    status, seconds = wait_for_server(port, Process.pid, 30)

    expect(status).to eq(0)
    expect(seconds).to be_between(1.0, 20)
  ensure
    server&.kill
  end

  it "gives up at once when the server's process has exited" do
    pid = Process.spawn("true")
    Process.wait(pid)

    status, seconds = wait_for_server(free_port, pid, 30)

    expect(status).to eq(1)
    expect(seconds).to be < 10
  end

  it "gives up at its deadline when a live server never answers" do
    status, seconds = wait_for_server(free_port, Process.pid, 2)

    expect(status).to eq(1)
    # Never before the deadline: bash's SECONDS counts whole seconds, and
    # comparing it with -ge gave up as much as a second early (a 2-second
    # deadline ended after 1.1 seconds on rc.3's release head).
    expect(seconds).to be_between(2, 20)
  end

  it "waits long enough for a production boot on a loaded machine" do
    expect(library[/SERVER_BOOT_TIMEOUT:-(\d+)/, 1].to_i).to be >= 120
  end
end
