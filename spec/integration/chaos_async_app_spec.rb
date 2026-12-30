# frozen_string_literal: true

require "rails_helper"
require "open3"
require "socket"
require "tmpdir"

# hardening-1-0-rc2/REQ-144 (T136). bin/full-integration-test calls its second
# app "Separate DB - Async", and turned async_logging on with `sed -i ''`,
# which only BSD sed takes. GNU sed read the expression as a file name, said
# "can't read s/config.async_logging = false/...", and the script went on: on
# CI the app always ran sync, and passed.
RSpec.describe "The integration test's separate-database app" do
  let(:root) { RailsErrorDashboard::Engine.root }
  let(:bash) { Open3.capture2("bash", "-c", "command -v bash").first.strip }

  # GNU sed's reading of -i on any machine: a backup suffix is part of the
  # option, so in `sed -i '' EXPRESSION FILE` the script is '' and EXPRESSION
  # is a file. Anything else goes to the machine's own sed.
  let(:gnu_sed) do
    <<~SH
      #!/bin/sh
      if [ "$1" = "-i" ] && [ -z "$2" ]; then
        echo "sed: can't read $3: No such file or directory" >&2
        exit 2
      fi
      exec /usr/bin/env PATH=/usr/bin:/bin sed "$@"
    SH
  end

  # `rails new` for an app whose bin/rails does only what the script asks:
  # `runner CODE` runs CODE with the app's own initializer loaded, and `server`
  # answers /up. The step named in FAIL_STEP prints 40 lines and exits 9.
  let(:fake_rails) do
    <<~SH
      #!/bin/sh
      mkdir -p "$2/bin" "$2/config/initializers" "$2/config/environments"
      #{fail_if("rails new")}
      touch "$2/Gemfile"
      printf 'Rails.application.routes.draw do\\nend\\n' > "$2/config/routes.rb"
      cp "$FAKE_BIN_RAILS" "$2/bin/rails"
      chmod +x "$2/bin/rails"
    SH
  end
  let(:fake_bin_rails) do
    <<~RUBY
      #!#{RbConfig.ruby}
      if ENV["FAIL_STEP"] == ARGV[0, 2].join(" ").sub(" rails_error_dashboard:install", "")
        (1..40).each { |line| puts "failing step, line \#{line}." }
        exit 9
      end
      case ARGV[0]
      when "server"
        require "socket"
        trap("TERM") { exit!(0) }
        server = TCPServer.new("127.0.0.1", 0)
        $stdout.sync = true
        puts "* Listening on http://127.0.0.1:\#{server.addr[1]}"
        loop do
          client = server.accept
          client.readpartial(1024)
          client.write("HTTP/1.1 200 OK\\r\\nContent-Length: 0\\r\\nConnection: close\\r\\n\\r\\n")
          client.close
        end
      when "runner"
        exit if ARGV[1] == "-" # the seed data
        require "pathname"
        module Rails
          def self.root = Pathname.new(Dir.pwd)
        end
        module RailsErrorDashboard
          Settings = Class.new do
            def method_missing(name, *args) = name.end_with?("=") ? (values[name.to_s.chomp("=")] = args.first) : values[name.to_s]
            def respond_to_missing?(*) = true
            def values = (@values ||= {})
          end
          def self.configuration = (@configuration ||= Settings.new)
          def self.configure = yield(configuration)
        end
        load "./config/initializers/rails_error_dashboard.rb"
        eval(ARGV[1])
      end
    RUBY
  end
  let(:fake_bundle) { "#!/bin/sh\n#{fail_if("bundle install")}\n" }

  def fail_if(step)
    %(if [ "$FAIL_STEP" = "#{step}" ]; then for i in $(seq 40); do echo "failing step, line $i."; done; exit 9; fi)
  end

  # Runs one target of a copy of the script, with GNU sed's -i. The copy's
  # HTTP tests only note who they were told writes the captures. The block can
  # change the copy first. Returns the output, the status and that note.
  def run_script(target, fail_step: nil)
    Dir.mktmpdir do |dir|
      FileUtils.mkdir_p([ "#{dir}/gem/bin", "#{dir}/gem/test", "#{dir}/path" ])
      FileUtils.cp(root.join("bin/full-integration-test"), "#{dir}/gem/bin")
      FileUtils.cp_r(root.join("test/pre_release"), "#{dir}/gem/test")
      File.write("#{dir}/gem/test/pre_release/chaos/integration_tests.rb", <<~RUBY)
        File.write("#{dir}/writer", ENV["CAPTURE_WRITER"].to_s)
        puts "RESULTS: 1 passed, 0 failed"
      RUBY
      yield "#{dir}/gem" if block_given?
      { "sed" => gnu_sed, "rails" => fake_rails, "bundle" => fake_bundle }.each do |name, body|
        File.write("#{dir}/path/#{name}", body)
        File.chmod(0o755, "#{dir}/path/#{name}")
      end
      File.write("#{dir}/bin_rails", fake_bin_rails)
      env = { "PATH" => "#{dir}/path:#{ENV.fetch('PATH')}", "FAKE_BIN_RAILS" => "#{dir}/bin_rails",
              "FAIL_STEP" => fail_step, "SERVER_BOOT_TIMEOUT" => "30" }

      output, status = Open3.capture2e(env, bash, "#{dir}/gem/bin/full-integration-test", target, chdir: dir)
      # A failed run keeps its test directory for debugging; this one's is ours.
      kept = output[%r{Test directory: \S*(/tmp/integration_test_\w+)}, 1]
      FileUtils.rm_rf(kept) if kept
      [ output, status, (File.read("#{dir}/writer") if File.exist?("#{dir}/writer")) ]
    end
  end

  def expect_failed_before_its_server(output, status)
    expect(output).not_to include("Starting Rails server")
    expect(output).to match(/Apps failed: \S*1\b/).and include("SOME TESTS FAILED")
    expect(status).not_to be_success
  end

  it "runs with async_logging on where sed is GNU's, and says so" do
    output, status, = run_script("separate_db")

    expect(output).to include("The app runs with async_logging: true")
    expect(output).not_to include("can't read")
    expect(output).to include("ALL TESTS PASSED")
    expect(status).to be_success
  end

  it "fails the run, before any test, when async_logging could not be turned on" do
    output, status = run_script("separate_db") do |gem|
      template = "#{gem}/test/pre_release/templates/full_separate_db_initializer.rb"
      File.write(template, File.read(template).sub("config.async_logging = false", "config.async_logging = !true"))
    end

    expect(output).to include("no `config.async_logging = false` line")
    expect_failed_before_its_server(output, status)
  end

  it "fails the run, before any test, when the app has async_logging off all the same" do
    output, status = run_script("separate_db") do |gem|
      File.write("#{gem}/test/pre_release/templates/full_separate_db_initializer.rb",
        "\nRailsErrorDashboard.configure { |config| config.async_logging = false }\n", mode: "a")
    end

    expect(output).to include("The app does not run with async_logging on")
    expect_failed_before_its_server(output, status)
  end

  # hardening-1-0-rc2/REQ-105 for this script: each of these was piped to
  # `tail` or `head` with its status unread, so the app went on without it.
  steps = [ "rails new", "bundle install", "generate", "db:migrate", "runner -" ]
  { "shared_db" => steps, "separate_db" => steps + [ "db:migrate:error_dashboard" ] }.each do |target, target_steps|
    target_steps.each do |step|
      it "stops the #{target} app where `#{step}` fails, and shows all it printed" do
        output, status = run_script(target, fail_step: step)

        expect(output).to include("failing step, line 1.", "failing step, line 40.")
        expect(output).to match(/#{target}_app: .+ failed \(exit 9\)/)
        expect_failed_before_its_server(output, status)
      end
    end
  end

  # The setting says async; these say who wrote the rows.
  describe "captures" do
    let(:types) { %w[NoMethodError ZeroDivisionError TypeError RuntimeError JSON::ParserError] }

    # The HTTP tests' own lines about the writer, against a server that gives
    # every path the answer of /test/capture_writers.
    def writer_lines(expected, rows)
      server = TCPServer.new("127.0.0.1", 0)
      body = rows.to_json
      thread = Thread.new do
        loop do
          client = server.accept
          client.readpartial(4096)
          client.write("HTTP/1.1 200 OK\r\nContent-Length: #{body.bytesize}\r\nConnection: close\r\n\r\n#{body}")
          client.close
        end
      end
      output, = Open3.capture2e({ "PORT" => server.addr[1].to_s, "CAPTURE_WRITER" => expected }, RbConfig.ruby,
        root.join("test/pre_release/chaos/integration_tests.rb").to_s)
      output.lines.grep(/row written by/).map(&:strip)
    ensure
      thread&.kill
      server&.close
    end

    it "are expected from the job in the separate-database app, and from the request in the shared one" do
      expect(run_script("separate_db").last).to eq("job")
      expect(run_script("shared_db").last).to eq("request")
    end

    it "pass when each error's row was written by the expected one" do
      lines = writer_lines("job", types.map { |type| { error_type: type, writer: "job" } })

      expect(lines.size).to eq(5)
      expect(lines).to all(start_with("\u2713"))
    end

    it "fail for a row the request wrote, and for a row that is not there" do
      rows = types.drop(1).map { |type| { error_type: type, writer: type == "TypeError" ? "request" : "job" } }

      failed = writer_lines("job", rows).grep(/FAIL/)

      expect(failed).to contain_exactly(a_string_including("NoMethodError"), a_string_including("TypeError"))
    end
  end

  it "is one of scripts that edit files in place only in a way both seds take" do
    scripts = Dir[root.join("bin/*"), root.join("test/pre_release/**/*")].select { |path| File.file?(path) }
    expect(scripts).to include(root.join("bin/full-integration-test").to_s, root.join("bin/pre-release-test").to_s)

    in_place = scripts.flat_map do |path|
      # sed_i is the one place that asks which sed this is.
      code = File.read(path).sub(/^sed_i\(\) \{\n.*?^\}\n/m, "")
      code.lines.grep(/^[^#]*\bsed\s+(?:-\w+\s+)*(?:-\w*i|--in-place)/).map { |line| "#{path}: #{line.strip}" }
    end
    expect(in_place).to eq([])
  end
end
