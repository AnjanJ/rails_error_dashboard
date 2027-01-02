# frozen_string_literal: true

require "spec_helper"
require "yaml"
require "tmpdir"
require "rbconfig"

# `bundle audit check --update` pulls ~/.local/share/ruby-advisory-db, one git
# checkout for every worktree and session on a machine. Two commits within a
# second of each other (two worktrees, 2027-01-02) ran two pulls at once; both
# wrote FETCH_HEAD, and both failed with "Cannot fast-forward to multiple
# branches", so both commits were refused. bin/audit takes a lock beside the
# database first, so the second waits for the first.
RSpec.describe "The commit hooks' bundle audit" do
  let(:root) { File.expand_path("../..", __dir__) }
  let(:config) { YAML.safe_load_file(File.join(root, "lefthook.yml"), aliases: false) }

  def audit_runs(node = config, found = [])
    case node
    when Hash then node.each { |key, value| key == "run" && value.include?("audit") ? found << value : audit_runs(value, found) }
    when Array then node.each { |value| audit_runs(value, found) }
    end
    found
  end

  it "goes through bin/audit wherever lefthook runs it" do
    runs = audit_runs
    expect(runs.size).to eq(3)
    runs.each do |run|
      commands = run.lines.reject { |line| line.strip.start_with?("#") }.join
      expect(commands).to include("bin/with-ruby bin/audit")
      expect(commands).not_to match(/bundle audit check/)
    end
  end

  describe "bin/audit" do
    around do |example|
      Dir.mktmpdir("red-audit") do |dir|
        @dir = dir
        example.run
      end
    end

    # A `bundle` of the spec's own, first on PATH, that records when it starts
    # and ends, what it was asked and whether it saw GIT_DIR, then exits with
    # FAKE_BUNDLE_EXIT.
    def fake_bundle(seconds: 0)
      bin = File.join(@dir, "bin")
      Dir.mkdir(bin) unless Dir.exist?(bin)
      path = File.join(bin, "bundle")
      File.write(path, <<~SH)
        #!/bin/sh
        echo "start $$ $* git_dir=${GIT_DIR:-none}" >> "#{@dir}/log"
        sleep #{seconds}
        echo "end $$" >> "#{@dir}/log"
        exit "${FAKE_BUNDLE_EXIT:-0}"
      SH
      File.chmod(0o755, path)
      bin
    end

    def audit(bin, env = {})
      env = { "PATH" => "#{bin}:#{ENV.fetch('PATH')}", "RED_AUDIT_LOCK" => File.join(@dir, "audit.lock") }.merge(env)
      Process.spawn(env, RbConfig.ruby, File.join(root, "bin/audit"), out: File::NULL, err: File::NULL)
    end

    def log
      File.readlines(File.join(@dir, "log"), chomp: true)
    end

    it "lets one run at a time update the database" do
      bin = fake_bundle(seconds: 0.5)
      pids = [ audit(bin), audit(bin) ]
      statuses = pids.map { |pid| Process.wait2(pid).last }

      expect(statuses).to all(be_success)
      expect(log.map { |line| line.split.first }).to eq(%w[start end start end])
    end

    it "asks bundler-audit to check and update" do
      Process.wait(audit(fake_bundle))

      expect(log.first).to include("audit check --update")
    end

    it "exits as bundler-audit does, so a vulnerable gem still stops the commit" do
      _, status = Process.wait2(audit(fake_bundle, "FAKE_BUNDLE_EXIT" => "1"))

      expect(status.exitstatus).to eq(1)
    end

    it "runs the update without the hook's GIT_DIR, which would point the pull at this repository" do
      Process.wait(audit(fake_bundle, "GIT_DIR" => File.join(root, ".git"), "GIT_INDEX_FILE" => "x", "GIT_WORK_TREE" => root))

      expect(log.first).to include("git_dir=none")
    end
  end
end
