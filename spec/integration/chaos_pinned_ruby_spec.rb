# frozen_string_literal: true

require "rails_helper"
require "open3"
require "tmpdir"

# hardening-1-0-rc2/REQ-105. The chaos tests build their apps in /tmp, where a
# version manager reads no .ruby-version and falls back to the machine's
# global Ruby. On 2026-12-27 that became a new Ruby with no rails gem, and
# `bin/pre-release-test all` failed at `rails new` before any test ran;
# lefthook passed only because it goes through bin/with-ruby. The script now
# puts itself under the pinned Ruby, however it is started.
RSpec.describe "The chaos tests' Ruby" do
  let(:script) { RailsErrorDashboard::Engine.root.join("bin/pre-release-test").to_s }
  let(:bash) { Open3.capture2("bash", "-c", "command -v bash").first.strip }

  # Runs the script from an empty directory with a `ruby` that reports a
  # version the repo doesn't pin and a `mise` that records each call and runs
  # what follows `--`. The target is unknown, so the script stops at its usage
  # line. Returns [output, the calls mise saw].
  def run_with_wrong_ruby(env = {})
    Dir.mktmpdir do |dir|
      bin = File.join(dir, "bin")
      Dir.mkdir(bin)
      log = File.join(dir, "mise.log")
      File.write(File.join(bin, "ruby"), "#!/bin/sh\nprintf 0.0.0\n")
      File.write(File.join(bin, "mise"), <<~SH)
        #!/bin/sh
        echo "$* (in $(pwd))" >> "#{log}"
        while [ "$1" != "--" ]; do shift; done
        shift
        exec "$@"
      SH
      File.chmod(0o755, File.join(bin, "ruby"), File.join(bin, "mise"))

      # The script needs a newer bash than macOS's /bin/bash, so start it with
      # the bash on the suite's PATH.
      path = "#{bin}:/usr/bin:/bin"
      output, = Open3.capture2e({ "PATH" => path }.merge(env), bash, script, "no_such_target", chdir: dir)
      calls = File.exist?(log) ? File.readlines(log, chomp: true) : []
      [ output, calls ]
    end
  end

  it "starts itself again under the pinned Ruby, from the gem's directory, once" do
    output, calls = run_with_wrong_ruby

    expect(calls.size).to eq(1)
    expect(calls.first).to start_with("exec -- ")
    expect(calls.first).to end_with("(in #{RailsErrorDashboard::Engine.root})")
    expect(output).to include("Usage: bin/pre-release-test")
  end

  it "runs once only when it is already under bin/with-ruby" do
    output, calls = run_with_wrong_ruby("RED_CHAOS_PINNED_RUBY" => "1")

    expect(calls).to be_empty
    expect(output).to include("Usage: bin/pre-release-test")
  end
end
