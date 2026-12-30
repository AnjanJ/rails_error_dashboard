# frozen_string_literal: true

require "rails_helper"
require "open3"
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

  # `rails new` for an app whose bin/rails answers only what the script asks
  # before its server: `runner CODE` runs CODE with the app's own initializer
  # loaded, and the server never starts, which ends the run there.
  let(:fake_rails) do
    <<~SH
      #!/bin/sh
      mkdir -p "$2/bin" "$2/config/initializers" "$2/config/environments"
      touch "$2/Gemfile"
      printf 'Rails.application.routes.draw do\\nend\\n' > "$2/config/routes.rb"
      cp "$FAKE_BIN_RAILS" "$2/bin/rails"
      chmod +x "$2/bin/rails"
    SH
  end
  let(:fake_bin_rails) do
    <<~RUBY
      #!#{RbConfig.ruby}
      case ARGV[0]
      when "server" then abort "no server in this spec"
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

  # Runs the separate_db target of a copy of the script, with GNU sed's -i.
  # The block can change the copy first.
  def run_separate_db
    Dir.mktmpdir do |dir|
      FileUtils.mkdir_p([ "#{dir}/gem/bin", "#{dir}/gem/test", "#{dir}/path" ])
      FileUtils.cp(root.join("bin/full-integration-test"), "#{dir}/gem/bin")
      FileUtils.cp_r(root.join("test/pre_release"), "#{dir}/gem/test")
      yield "#{dir}/gem" if block_given?
      { "sed" => gnu_sed, "rails" => fake_rails, "bundle" => "#!/bin/sh\n" }.each do |name, body|
        File.write("#{dir}/path/#{name}", body)
        File.chmod(0o755, "#{dir}/path/#{name}")
      end
      File.write("#{dir}/bin_rails", fake_bin_rails)
      env = { "PATH" => "#{dir}/path:#{ENV.fetch('PATH')}", "FAKE_BIN_RAILS" => "#{dir}/bin_rails" }

      output, status = Open3.capture2e(env, bash, "#{dir}/gem/bin/full-integration-test", "separate_db", chdir: dir)
      # A failed run keeps its test directory for debugging; this one's is ours.
      kept = output[%r{Test directory: \S*(/tmp/integration_test_\w+)}, 1]
      FileUtils.rm_rf(kept) if kept
      [ output, status ]
    end
  end

  it "runs with async_logging on where sed is GNU's, and says so" do
    output, = run_separate_db

    expect(output).to include("The app runs with async_logging: true")
    expect(output).not_to include("can't read")
    expect(output).to include("Starting Rails server") # and the run went on
  end

  it "fails the run, before any test, when async_logging could not be turned on" do
    output, status = run_separate_db do |gem|
      template = "#{gem}/test/pre_release/templates/full_separate_db_initializer.rb"
      File.write(template, File.read(template).sub("config.async_logging = false", "config.async_logging = !true"))
    end

    expect(output).to include("no `config.async_logging = false` line")
    expect(output).not_to include("Starting Rails server")
    expect(output).to match(/Apps failed: \S*1\b/).and include("SOME TESTS FAILED")
    expect(status).not_to be_success
  end

  it "fails the run, before any test, when the app has async_logging off all the same" do
    output, status = run_separate_db do |gem|
      File.write("#{gem}/test/pre_release/templates/full_separate_db_initializer.rb",
        "\nRailsErrorDashboard.configure { |config| config.async_logging = false }\n", mode: "a")
    end

    expect(output).to include("The app does not run with async_logging on")
    expect(output).not_to include("Starting Rails server")
    expect(output).to match(/Apps failed: \S*1\b/).and include("SOME TESTS FAILED")
    expect(status).not_to be_success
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
