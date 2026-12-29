# frozen_string_literal: true

require "rails_helper"
require "open3"
require "tmpdir"

# hardening-1-0-rc2/REQ-105 (T87). On 2026-12-27 `rails new` failed for every
# chaos app, and each one carried on: nothing checked its status, `| tail -1`
# kept one line of what it printed, and every app said "App created" before
# failing later at the db:migrate guard, under the wrong step's name.
RSpec.describe "The chaos tests' app creation" do
  let(:script) { RailsErrorDashboard::Engine.root.join("bin/pre-release-test").to_s }
  let(:bash) { Open3.capture2("bash", "-c", "command -v bash").first.strip }

  # Runs one chaos target with the given commands first on PATH, each a shell
  # script body. Returns the output and the exit status.
  def run_target(target, commands)
    Dir.mktmpdir do |dir|
      bin = File.join(dir, "bin")
      Dir.mkdir(bin)
      commands.each do |name, body|
        File.write(File.join(bin, name), "#!/bin/sh\n#{body}\n")
        File.chmod(0o755, File.join(bin, name))
      end
      env = { "PATH" => "#{bin}:#{ENV.fetch('PATH')}", "RED_CHAOS_PINNED_RUBY" => "1" }
      output, status = Open3.capture2e(env, bash, script, target, chdir: dir)
      # A failed run keeps its test directory for debugging; this one's is ours.
      kept = output[%r{Test directory: \S*(/tmp/pre_release_test_\d+)}, 1]
      FileUtils.rm_rf(kept) if kept
      [ output, status ]
    end
  end

  # A `rails new` that creates the folder, as a real one does before it fails.
  let(:failing_rails) do
    <<~SH
      mkdir -p "$2"
      echo "      create  $2"
      echo "rails new: the first line of the failure"
      echo "rails new: the last line of the failure"
      exit 1
    SH
  end

  it "stops the app where rails new fails, shows all it printed, and fails the run" do
    output, status = run_target("full_sync", "rails" => failing_rails, "bundle" => "echo bundle was run; exit 0")

    expect(status).not_to be_success
    expect(output).to include("rails new: the first line of the failure", "rails new: the last line of the failure")
    expect(output).to include("rails new failed for full_sync_app")
    expect(output).not_to include("App created")
    expect(output).not_to include("bundle was run")
    expect(output).to include("SOME TESTS FAILED")
  end

  it "stops the app where bundle install fails, shows what it printed, and fails the run" do
    rails = "mkdir -p \"$2\" && touch \"$2/Gemfile\" && echo created"
    bundle = "echo 'bundle install: could not find a gem'; exit 7"

    output, status = run_target("full_sync", "rails" => rails, "bundle" => bundle)

    expect(status).not_to be_success
    expect(output).to include("bundle install: could not find a gem", "bundle install failed for full_sync_app")
    expect(output).not_to include("App created")
    expect(output).to include("SOME TESTS FAILED")
  end
end
