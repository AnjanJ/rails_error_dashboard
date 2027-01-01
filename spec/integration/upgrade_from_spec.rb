# frozen_string_literal: true

require "rails_helper"
require "open3"
require "tmpdir"

# hardening-1-0-rc2/REQ-178 (T171). The upgrade test started from `gem list -r`,
# which lists stable releases only, and refused any version but N.N.N. So every
# release candidate's Upgrade Path upgraded 0.18.1, and no run upgraded an rc.2
# app to rc.3, the upgrade rc.2's testers take. It now also starts from the
# newest prerelease while one is newer than the newest stable release.
RSpec.describe "The upgrade test's starting version" do
  let(:root) { RailsErrorDashboard::Engine.root }
  let(:library) { root.join("test/pre_release/lib/upgrade_from.sh") }
  let(:script) { root.join("bin/pre-release-test") }

  around { |example| Dir.mktmpdir("red_upgrade_from") { |dir| @dir = dir; example.run } }

  # A `gem` ahead of the real one on PATH. `gem list -r --exact NAME` prints
  # `stable`; with --prerelease it prints `prerelease`, as RubyGems does: the
  # newest first, and nothing at all when a lookup fails. Each stub is in a
  # folder of its own, so two in one example don't overwrite each other.
  def stub_gem(stable:, prerelease:)
    listing = ->(versions) { versions ? "echo 'rails_error_dashboard (#{versions})'" : ":" }
    bin = Dir.mktmpdir("bin", @dir)
    File.write(File.join(bin, "gem"), <<~SH)
      #!/bin/sh
      [ "$1 $2 $3" = "list -r --exact" ] || { echo "unexpected: $*" >&2; exit 64; }
      case " $* " in
        *" --prerelease "*) #{listing.call(prerelease)} ;;
        *) #{listing.call(stable)} ;;
      esac
    SH
    File.chmod(0o755, File.join(bin, "gem"))
    { "PATH" => "#{bin}:#{ENV.fetch('PATH')}" }
  end

  def run_library(body, env)
    Open3.capture2e(env, "bash", "-c", "set -uo pipefail\nsource '#{library}'\n#{body}")
  end

  describe "the newest prerelease" do
    it "is the start while it is newer than the newest stable release (hardening-1-0-rc2/REQ-178)" do
      env = stub_gem(stable: "0.18.1", prerelease: "1.0.0.pre.rc.3, 1.0.0.pre.rc.2, 1.0.0.pre.rc.1")
      output, status = run_library("latest_prerelease_version", env)

      expect([ output, status.exitstatus ]).to eq([ "1.0.0.pre.rc.3\n", 0 ])
    end

    it "is no start once a stable release has passed it (hardening-1-0-rc2/REQ-178)" do
      env = stub_gem(stable: "1.0.0", prerelease: "1.0.0.pre.rc.3, 1.0.0.pre.rc.2")
      output, status = run_library("latest_prerelease_version", env)

      expect([ output, status.exitstatus ]).to eq([ "", 0 ])
    end

    it "is the start again for the next release's candidates (hardening-1-0-rc2/REQ-178)" do
      env = stub_gem(stable: "1.0.0", prerelease: "1.1.0.pre.rc.1, 1.0.0.pre.rc.3")
      output, status = run_library("latest_prerelease_version", env)

      expect([ output, status.exitstatus ]).to eq([ "1.1.0.pre.rc.1\n", 0 ])
    end

    # `gem list -r` exits 0 and prints nothing when it can't reach RubyGems.
    # The gem has had prereleases since 1.0.0.pre.rc.1, so an empty listing is
    # a failed lookup, never "nothing to upgrade from".
    it "fails when either lookup comes back empty (hardening-1-0-rc2/REQ-178)" do
      [ stub_gem(stable: "0.18.1", prerelease: nil), stub_gem(stable: nil, prerelease: "1.0.0.pre.rc.3") ].each do |env|
        output, status = run_library("latest_prerelease_version", env)

        expect([ output, status.exitstatus ]).to eq([ "", 1 ])
      end
    end
  end

  it "keeps the newest stable release as the default start (hardening-1-0-rc2/REQ-178)" do
    env = stub_gem(stable: "0.18.1", prerelease: "1.0.0.pre.rc.3")
    output, status = run_library("latest_published_version", env)

    expect([ output, status.exitstatus ]).to eq([ "0.18.1\n", 0 ])
  end

  it "accepts a release or a prerelease in RubyGems' spelling as the start (hardening-1-0-rc2/REQ-178)" do
    checks = %w[0.1.38 0.18.1 1.0.0 1.0.0.pre.rc.2 1.1.0.pre.beta.1 latest 1.0 1.0.0-rc.2 1.0.0.rc2 1.0.0.pre.rc]
    body = checks.map { |version| "valid_upgrade_from_version '#{version}' && echo '#{version} yes' || echo '#{version} no'" }.join("\n")
    output, _status = run_library(body, {})

    expect(output.lines(chomp: true).to_h { |line| line.split }).to eq(
      "0.1.38" => "yes", "0.18.1" => "yes", "1.0.0" => "yes", "1.0.0.pre.rc.2" => "yes", "1.1.0.pre.beta.1" => "yes",
      "latest" => "no", "1.0" => "no", "1.0.0-rc.2" => "no", "1.0.0.rc2" => "no", "1.0.0.pre.rc" => "no"
    )
  end

  describe "bin/pre-release-test" do
    let(:text) { script.read }

    # Runs the script as CI does, minus the re-exec under the pinned Ruby.
    def run_script(target, env)
      output, status = Open3.capture2e(env.merge("RED_CHAOS_PINNED_RUBY" => "1"), "bash", script.to_s, target, chdir: root.to_s)
      kept = output[/Test directory preserved for debugging: \S*?(\/tmp\/pre_release_test_\w+)/, 1]
      FileUtils.rm_rf(kept) if kept
      [ output.gsub(/\e\[[\d;]*m/, ""), status ]
    end

    it "takes its starting versions from the library (hardening-1-0-rc2/REQ-178)" do
      expect(text).to include('source "$GEM_DIR/test/pre_release/lib/upgrade_from.sh"')
      expect(text).to include('valid_upgrade_from_version "$from_version"')
      expect(text).not_to match(/^latest_published_version\(\)/)
      expect(text).not_to include('=~ ^[0-9]+\.[0-9]+\.[0-9]+$')
    end

    it "runs the prerelease upgrade on its own and in the release audit (hardening-1-0-rc2/REQ-178)" do
      expect(text).to match(/^  full_upgrade_prerelease\)\n    test_full_upgrade_prerelease\n    ;;$/)
      audit = text[/^  release_audit\)\n(.*?)^    ;;$/m, 1]
      expect(audit.lines.map(&:strip)).to include("test_full_upgrade", "test_full_upgrade_prerelease")
      expect(text[/^    echo "Usage: .*"$/]).to include("|full_upgrade_prerelease|")
    end

    it "says there is nothing to upgrade from, and passes, when no prerelease is newer (hardening-1-0-rc2/REQ-178)" do
      output, status = run_script("full_upgrade_prerelease", stub_gem(stable: "1.0.0", prerelease: "1.0.0.pre.rc.3"))

      expect(status.exitstatus).to eq(0), output
      expect(output).to include("No prerelease is newer than v1.0.0, the latest release: nothing to upgrade from")
      expect(output).not_to include("Creating")
    end

    it "fails when it can't look the versions up (hardening-1-0-rc2/REQ-178)" do
      output, status = run_script("full_upgrade_prerelease", stub_gem(stable: "0.18.1", prerelease: nil))

      expect(status.exitstatus).to eq(1), output
      expect(output).to include("Could not look up the latest prerelease on RubyGems")
    end

    it "refuses a start that isn't a published version's spelling (hardening-1-0-rc2/REQ-178)" do
      env = stub_gem(stable: "0.18.1", prerelease: "1.0.0.pre.rc.3").merge("UPGRADE_FROM_VERSION" => "1.0.0-rc.3")
      output, status = run_script("full_upgrade", env)

      expect(status.exitstatus).to eq(1), output
      expect(output).to include("UPGRADE_FROM_VERSION must be a published version like 0.1.38 or 1.0.0.pre.rc.3, not '1.0.0-rc.3'")
    end
  end
end
