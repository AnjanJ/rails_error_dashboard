# frozen_string_literal: true

require "spec_helper"
require "yaml"
require "open3"

# Guards the least-privilege shape of the GitHub Actions workflows and of the
# bundle the release job installs (spec: .shipkit/specs/_shipped/ci-least-privilege).
#
# WHY THIS EXISTS: GitHub evaluates these files only when they run, and a
# permission mistake in them shows up as nothing at all. A job silently keeps
# a permission it never needed, or a whole workflow fails at startup and stops
# opening release PRs (the smoke-test wiring did exactly that once). These
# examples read the files as data, so a change that widens a job's token or
# drops a guard fails here, on every PR, instead of on the next release.
RSpec.describe "GitHub Actions workflows" do
  def repo_root
    File.expand_path("../..", __dir__)
  end

  # Psych reads the `on:` key as the boolean true (YAML 1.1); nothing below
  # needs the triggers except where it says so.
  def workflow(name)
    YAML.safe_load_file(File.join(repo_root, ".github/workflows", name), aliases: false)
  end

  def jobs(name)
    workflow(name).fetch("jobs")
  end

  # The permissions a job's token gets: its own block if it has one, else the
  # workflow's. nil means neither declares any, so the repository default applies.
  def effective_permissions(name, job_id)
    wf = workflow(name)
    job = wf.fetch("jobs").fetch(job_id)
    job.key?("permissions") ? job["permissions"] : wf["permissions"]
  end

  # [job_id, step] for every step of every job. A job that calls a reusable
  # workflow has no steps of its own.
  def steps(name)
    jobs(name).flat_map { |job_id, job| Array(job["steps"]).map { |step| [ job_id, step ] } }
  end

  # A repository whose HEAD is one commit past origin/main, adding `path`.
  # Git's hook variables are unset: this spec also runs inside the
  # pre-commit hook, where they point at the real repository.
  # +path+ is one changed file, or several.
  def repo_changing(path)
    dir = Dir.mktmpdir("red_changes_gate")
    git = lambda do |*args|
      out, status = Open3.capture2e(git_env, "git", "-c", "user.name=spec", "-c", "user.email=spec@example.com",
        "-c", "commit.gpgsign=false", *args, chdir: dir)
      raise "git #{args.join(' ')} failed: #{out}" unless status.success?
    end
    git.call("init", "-q", "-b", "main")
    git.call("commit", "-q", "--allow-empty", "-m", "base")
    git.call("update-ref", "refs/remotes/origin/main", "HEAD")
    Array(path).each do |changed|
      FileUtils.mkdir_p(File.join(dir, File.dirname(changed)))
      File.write(File.join(dir, changed), "change\n")
    end
    git.call("add", "--all")
    git.call("commit", "-q", "-m", "change")
    dir
  end

  def git_env
    { "GIT_DIR" => nil, "GIT_WORK_TREE" => nil, "GIT_INDEX_FILE" => nil }
  end

  # Runs a step of ci.yml's changes job the way a runner would and returns what
  # it wrote to $GITHUB_OUTPUT.
  def changes_step_output(step_id, changed:, **env)
    step = jobs("ci.yml").fetch("changes").fetch("steps").find { |candidate| candidate["id"] == step_id }
    dir = repo_changing(changed)
    output_file = File.join(dir, "github_output")
    env = git_env.merge(env.transform_keys(&:to_s), "BASE_REF" => "main", "GITHUB_OUTPUT" => output_file)
    log, status = Open3.capture2e(env, "bash", "-eo", "pipefail", "-c", step.fetch("run"), chdir: dir)
    expect(status).to be_success, log
    File.read(output_file).strip
  ensure
    FileUtils.rm_rf(dir) if dir
  end

  # Values a PR author or a dispatcher chooses. Expanded inside `run:`, they
  # become part of the script itself; read from an env var, they stay data.
  UNTRUSTED_EXPRESSION = /\$\{\{[^}]*\b(?:github\.(?:head_ref|base_ref|event\.)|inputs\.)/

  # The workflows this spec holds to least privilege.
  def hardened_workflows
    %w[ci.yml test.yml smoke-test-demo.yml release.yml deploy-benchmark.yml upgrade-matrix.yml]
  end

  describe "every hardened workflow" do
    it "declares the token permissions of every job in the file itself (ci-least-privilege/REQ-1)" do
      undeclared = hardened_workflows.flat_map do |name|
        jobs(name).keys.select { |job_id| effective_permissions(name, job_id).nil? }.map { |job_id| "#{name}:#{job_id}" }
      end

      expect(undeclared).to eq([])
    end

    it "persists no credentials from any checkout (ci-least-privilege/REQ-11)" do
      persisting = hardened_workflows.flat_map do |name|
        steps(name)
          .select { |_job_id, step| step["uses"].to_s.start_with?("actions/checkout@") }
          .reject { |_job_id, step| step.dig("with", "persist-credentials") == false }
          .map { |job_id, _step| "#{name}:#{job_id}" }
      end

      expect(persisting).to eq([])
    end

    it "expands no ref, event or input value inside a run script (ci-least-privilege/REQ-12)" do
      expanding = hardened_workflows.flat_map do |name|
        steps(name)
          .select { |_job_id, step| step["run"].to_s.match?(UNTRUSTED_EXPRESSION) }
          .map { |job_id, step| "#{name}:#{job_id}:#{step['name']}" }
      end

      expect(expanding).to eq([])
    end
  end

  describe "every workflow" do
    # A tag can be moved to other code; a commit SHA can't. Dependabot's
    # github-actions updates keep the pins current, and the audit job's zizmor
    # checks each pin against the tag named in its comment.
    it "pins every action it uses to a full commit SHA (test-gaps-0-17/REQ-19)" do
      names = Dir[File.join(repo_root, ".github/workflows/*.yml")].map { |path| File.basename(path) }.sort
      unpinned = names.flat_map do |name|
        references = steps(name).map { |_job_id, step| step["uses"] }.compact + jobs(name).values.map { |job| job["uses"] }.compact
        references.reject { |ref| ref.start_with?("./") || ref.match?(/@\h{40}\z/) }.map { |ref| "#{name}: #{ref}" }
      end

      expect(names).to include("ci.yml", "test.yml", "pages.yml", "release.yml", "smoke-test-demo.yml")
      expect(unpinned).to eq([])
    end
  end

  describe "ci.yml and test.yml" do
    it "give every job read access to the repository and nothing else (ci-least-privilege/REQ-2)" do
      %w[ci.yml test.yml].each do |name|
        jobs(name).each_key do |job_id|
          expect(effective_permissions(name, job_id)).to eq({ "contents" => "read" }), "#{name}:#{job_id}"
        end
      end
    end
  end

  # hardening-1-0-rc2/REQ-123 (T94). Gemfile.lock isn't committed, so each run
  # resolves the newest gems, as a host installing RED does. A gem release that
  # breaks the suite showed only at the next push (Cuprite 0.21, run
  # 45803437179); a daily run on main shows it within a day.
  describe "test.yml: the daily run" do
    let(:triggers) { workflow("test.yml").then { |file| file["on"] || file[true] } }

    it "runs the suite on main once a day, resolving gems afresh (hardening-1-0-rc2/REQ-123)" do
      crons = Array(triggers["schedule"]).map { |entry| entry["cron"] }

      expect(crons.size).to eq(1)
      minute, hour, day, month, weekday = crons.first.split
      expect([ minute, hour ]).to all(match(/\A\d+\z/))
      expect([ day, month, weekday ]).to eq(%w[* * *])
      expect(File.read(File.join(repo_root, ".gitignore"))).to match(%r{^/?Gemfile\.lock$})
    end
  end

  # 1.0's floors are Rails 7.2 and Ruby 3.3 (decision 0003), so CI runs every
  # supported Ruby against every supported Rails, and nothing older. Each Ruby
  # is a series, so setup-ruby takes its latest patch: ubuntu-26.04 builds
  # only those, and a pinned patch stops setting up when the next one ships.
  describe "test.yml: the test matrix" do
    let(:test_job) { jobs("test.yml").fetch("test") }
    let(:matrix) { test_job.fetch("strategy").fetch("matrix") }

    it "runs Ruby 3.3, 3.4 and 4.0 against Rails 7.2, 8.0 and 8.1, and nothing else (release-1-0-rc1/REQ-2)" do
      aggregate_failures do
        expect(matrix.keys).to contain_exactly("ruby", "rails")
        expect(matrix.fetch("ruby")).to eq(%w[3.3 3.4 4.0])
        expect(matrix.fetch("rails")).to eq(%w[7.2 8.0 8.1])
        expect(matrix.fetch("ruby").product(matrix.fetch("rails")).size).to eq(9)
      end
    end

    it "names each Ruby by its series, never a patch release (release-1-0-rc1/REQ-2)" do
      expect(matrix.fetch("ruby")).to all(match(/\A\d+\.\d+\z/))
      expect(test_job.fetch("steps").find { |step| step["name"] == "Set up Ruby" }.dig("with", "ruby-version"))
        .to eq("${{ matrix.ruby }}")
    end

    # main's ruleset requires these rows by name.
    it "names each row by its Ruby series and Rails series (release-1-0-rc1/REQ-2)" do
      expect(test_job.fetch("name")).to eq("Ruby ${{ matrix.ruby }} / Rails ${{ matrix.rails }}")
    end
  end

  # The adapter rows prove the databases the docs name. MariaDB's row runs the
  # oldest MariaDB they say RED supports.
  describe "test.yml: the adapter rows" do
    let(:adapter_job) { jobs("test.yml").fetch("adapter-test") }

    it "keeps the PostgreSQL and MySQL rows main's ruleset requires, and adds MySQL 8.0 and MariaDB (hardening-1-0-rc2/REQ-83)" do
      expect(adapter_job.dig("strategy", "matrix", "adapter")).to eq(%w[postgresql mysql mysql-8.0 mariadb])
      expect(adapter_job.fetch("name")).to eq("${{ matrix.adapter }} / Ruby 3.4 / Rails 8.1")
    end

    it "runs MariaDB's row on the oldest MariaDB the README and the quickstart name (hardening-1-0-rc2/REQ-83)" do
      image = adapter_job.dig("services", "mariadb", "image")
      version = image[/'mariadb:(\d+\.\d+)'/, 1]

      expect(image).to eq("${{ matrix.adapter == 'mariadb' && 'mariadb:#{version}' || '' }}")
      %w[README.md docs/QUICKSTART.md _getting_started/quickstart.md].each do |page|
        expect(File.read(File.join(repo_root, page))).to include("MariaDB #{version} or later"), page
      end
    end

    it "runs MySQL 8.0's row on the oldest MySQL the README and the quickstart name (hardening-1-0-rc2/REQ-83)" do
      version = adapter_job.dig("services", "mysql", "image")[/matrix\.adapter == 'mysql-[\d.]+' && 'mysql:(\d+\.\d+)'/, 1]

      expect(version).not_to be_nil
      %w[README.md docs/QUICKSTART.md _getting_started/quickstart.md].each do |page|
        expect(File.read(File.join(repo_root, page))).to include("MySQL #{version} or later"), page
      end
    end

    it "starts each database's service only on its own row, so two never take port 3306 (hardening-1-0-rc2/REQ-83)" do
      expect(adapter_job.dig("services", "mysql", "image"))
        .to eq("${{ (matrix.adapter == 'mysql' && 'mysql:8.4') || (matrix.adapter == 'mysql-8.0' && 'mysql:8.0') || '' }}")
      expect(adapter_job.dig("services", "mariadb", "ports")).to eq(adapter_job.dig("services", "mysql", "ports"))
    end
  end

  # The upgrade-path test runs only when it can catch something. A job skipped
  # by its `if` shows as Skipped and counts as passing for a required check; a
  # job that skips all its own steps shows as a pass that ran nothing.
  describe "ci.yml: the upgrade gate" do
    let(:ci_jobs) { jobs("ci.yml") }

    def decide(head_ref:, changed:)
      changes_step_output("decide", changed: changed, "HEAD_REF" => head_ref)
    end

    it "skips the upgrade job at the job level, on the changes job's answer (test-gaps-0-17/REQ-14)" do
      upgrade = ci_jobs.fetch("upgrade")

      expect(Array(upgrade["needs"])).to eq([ "changes" ])
      expect(upgrade["if"]).to eq("needs.changes.outputs.upgrade == 'true'")
      expect(ci_jobs.dig("changes", "outputs", "upgrade")).to eq("${{ steps.decide.outputs.run }}")
      expect(upgrade.fetch("steps").map { |step| step["if"] }.compact).to eq([])
    end

    # The ruleset requires the job by this name, so the second upgrade is a step
    # of the same job, not a job of its own.
    it "upgrades from the newest release and from the newest prerelease, under its required name (hardening-1-0-rc2/REQ-178)" do
      upgrade = ci_jobs.fetch("upgrade")

      expect(upgrade["name"]).to eq("Upgrade Path (published → this branch)")
      expect(upgrade.fetch("steps").filter_map { |step| step["run"] }).to include(
        "bin/pre-release-test full_upgrade", "bin/pre-release-test full_upgrade_prerelease"
      )
    end

    it "says no for a pull request that changes no migration (test-gaps-0-17/REQ-14)" do
      expect(decide(head_ref: "fix/something", changed: "lib/something.rb")).to eq("run=false")
    end

    it "says yes for a pull request that changes a migration (test-gaps-0-17/REQ-15)" do
      expect(decide(head_ref: "fix/something", changed: "db/migrate/20990101000000_x.rb")).to eq("run=true")
    end

    # Otherwise a change that breaks the upgrade test is first run on the
    # release pull request, where it stops the release.
    it "says yes for a pull request that changes the upgrade test itself (hardening-1-0-rc2/REQ-178)" do
      %w[bin/pre-release-test test/pre_release/lib/upgrade_from.sh test/pre_release/chaos/phase_j_upgrade_verification.rb].each do |path|
        expect(decide(head_ref: "fix/something", changed: path)).to eq("run=true"), path
      end
      expect(decide(head_ref: "fix/something", changed: "bin/pre-release-test-notes.md")).to eq("run=false")
    end

    # hardening-1-0-rc2/T93. `git diff | grep -q` under pipefail: grep stops at
    # its first match, git dies writing the rest (SIGPIPE), and the pipeline
    # fails, so a matching pull request read as "no". It takes a diff longer
    # than the pipe holds, after the match; shellcheck 0.12 warns (SC2337).
    it "says yes for a pull request whose migration comes before thousands of other changes (test-gaps-0-17/REQ-15)" do
      many = [ "db/migrate/20990101000000_x.rb", *Array.new(8_000) { |n| "zz/#{'long_directory_name/' * 2}file_#{n}.rb" } ]

      expect(decide(head_ref: "fix/something", changed: many)).to eq("run=true")
      expect(changes_step_output("capture", changed: [ "benchmark/a.rb", *many.drop(1) ])).to eq("run=true")
    end

    it "says yes for a release pull request (test-gaps-0-17/REQ-15)" do
      expect(decide(head_ref: "release-please--branches--main--components--rails_error_dashboard",
        changed: "CHANGELOG.md")).to eq("run=true")
    end
  end

  # Fails CI when RED goes over a budget. It runs on every push to main, and on
  # the pull requests that change what it measures.
  describe "ci.yml: the benchmark job" do
    let(:benchmark) { jobs("ci.yml").fetch("benchmark") }

    def run_step
      benchmark.fetch("steps").find { |step| step["run"].to_s.include?("bin/benchmark") }
    end

    it "reads the repository and nothing else, with its actions pinned (overhead-benchmark/REQ-8)" do
      references = benchmark.fetch("steps").filter_map { |step| step["uses"] }

      expect(effective_permissions("ci.yml", "benchmark")).to eq({ "contents" => "read" })
      expect(references).to include(a_string_starting_with("actions/checkout@"), a_string_starting_with("ruby/setup-ruby@"))
      expect(references).to all(match(/@\h{40}\z/))
    end

    it "runs on every push to main, and on a pull request when the changes job says so (overhead-benchmark/REQ-8)" do
      expect(workflow("ci.yml").fetch(true).dig("push", "branches")).to eq([ "main" ])
      expect(Array(benchmark["needs"])).to eq([ "changes" ])
      expect(benchmark["if"]).to eq("github.event_name == 'push' || needs.changes.outputs.capture == 'true'")
      expect(jobs("ci.yml").dig("changes", "outputs", "capture")).to eq("${{ steps.capture.outputs.run }}")
    end

    it "stays on one pinned row, so its numbers compare between runs (overhead-benchmark/REQ-8)" do
      expect(benchmark.dig("env", "RAILS_VERSION")).to eq("8.1")
      expect(benchmark.fetch("steps").find { |step| step["uses"].to_s.start_with?("ruby/setup-ruby@") }.dig("with", "ruby-version")).to eq("3.4")
    end

    it "writes the table to the job summary and fails the job on a breach (overhead-benchmark/REQ-9)" do
      expect(run_step["run"]).to include('bundle exec bin/benchmark --summary "$GITHUB_STEP_SUMMARY"')
      expect(run_step["run"]).not_to include("--smoke")
      expect(benchmark).not_to have_key("continue-on-error")
      expect(run_step).not_to have_key("continue-on-error")
    end

    %w[
      lib/rails_error_dashboard/middleware/error_catcher.rb
      lib/rails_error_dashboard/subscribers/breadcrumb_subscriber.rb
      lib/rails_error_dashboard/commands/log_error.rb
      lib/rails_error_dashboard/services/storm_protection/gate.rb
      lib/rails_error_dashboard/error_reporter.rb
      bin/benchmark
      benchmark/scenarios.rb
      .github/workflows/ci.yml
    ].each do |path|
      it "says yes for a pull request that changes #{path} (overhead-benchmark/REQ-8)" do
        expect(changes_step_output("capture", changed: path)).to eq("run=true")
      end
    end

    %w[
      lib/rails_error_dashboard/queries/errors_list.rb
      app/views/rails_error_dashboard/errors/index.html.erb
      spec/benchmark/timer_spec.rb
      README.md
    ].each do |path|
      it "says no for a pull request that changes only #{path} (overhead-benchmark/REQ-8)" do
        expect(changes_step_output("capture", changed: path)).to eq("run=false")
      end
    end
  end

  # A required check. Each tool must be able to fail it: nothing may continue
  # on error, and each runs with the options that make it strict.
  describe "ci.yml: the audit job" do
    let(:audit) { jobs("ci.yml").fetch("audit") }

    def audit_step(command)
      audit.fetch("steps").find { |step| step["run"].to_s.include?(command) }
    end

    it "reports as `audit`, with the read-only token, and never continues on error" do
      expect(audit).not_to have_key("name")
      expect(effective_permissions("ci.yml", "audit")).to eq({ "contents" => "read" })
      expect([ audit, *audit.fetch("steps") ].map { |entry| entry["continue-on-error"] }.compact).to eq([])
    end

    it "checks the bundle against an advisory database fetched in the same run (test-gaps-0-17/REQ-16)" do
      expect(audit_step("bundle-audit")["run"]).to include("bundle-audit check --update")
    end

    it "runs actionlint from a release checked against a pinned SHA-256 (test-gaps-0-17/REQ-17)" do
      script = audit_step("actionlint")["run"]

      expect(script).to include("sha256sum --check", "./actionlint")
      expect(audit.dig("env", "ACTIONLINT_SHA256")).to match(/\A\h{64}\z/)
    end

    # hardening-1-0-rc2/T93: a 504 (run 42454763206) and a dropped connection,
    # curl (56) (run 42471968271), turned the job red with nothing wrong in RED.
    it "downloads actionlint again on a failed or dropped download, and still checks what it got (test-gaps-0-17/REQ-17)" do
      script = audit_step("actionlint")["run"]
      download = script.lines.slice_after { |line| !line.rstrip.end_with?("\\") }.find { |command| command.first.include?("curl") }.join

      expect(download).to match(/--retry (\d+)/)
      expect(download[/--retry (\d+)/, 1].to_i).to be >= 3
      expect(download).to include("--retry-all-errors", "--retry-delay")
      expect(download).to include("-f")
      expect(script.index("sha256sum --check --strict")).to be > script.index(download)
    end

    it "runs zizmor online on every workflow at low severity and up (test-gaps-0-17/REQ-18)" do
      step = audit_step("zizmor")

      expect(step["run"]).to include("--min-severity low", ".github/workflows/")
      expect(step["run"]).not_to include("--offline")
      expect(step.dig("env", "GH_TOKEN")).to eq("${{ github.token }}")
      expect(audit.dig("env", "ZIZMOR_VERSION")).to match(/\A\d+\.\d+\.\d+\z/)
    end
  end

  # By hand only. This repository is public, so nothing a stranger's pull request
  # does may reach this workflow, and it needs nothing but the code.
  describe "deploy-benchmark.yml" do
    let(:text) { File.read(File.join(repo_root, ".github/workflows/deploy-benchmark.yml")) }

    it "runs only when dispatched by hand (deploy-shape-benchmark/REQ-18)" do
      expect(workflow("deploy-benchmark.yml").fetch(true).keys).to eq([ "workflow_dispatch" ])
    end

    it "gives every job read access to the repository and nothing else (deploy-shape-benchmark/REQ-18)" do
      permissions = jobs("deploy-benchmark.yml").keys.map { |job_id| effective_permissions("deploy-benchmark.yml", job_id) }

      expect(permissions).to all(eq({ "contents" => "read" }))
    end

    it "uses no secrets, and not even the job's own token (deploy-shape-benchmark/REQ-18)" do
      expect(text).not_to match(/secrets\.|github\.token|GITHUB_TOKEN/)
    end

    it "runs on GitHub's hosted runners only (deploy-shape-benchmark/REQ-18)" do
      expect(text).not_to include("self-hosted")
    end

    describe "a shape" do
      let(:shapes) { RedBenchmark::Load::Shapes }
      let(:stacks) { RedBenchmark::Load::Stacks }
      let(:shape_job) { jobs("deploy-benchmark.yml").fetch("shape") }

      before do
        require_relative "../../benchmark/load/shapes"
        require_relative "../../benchmark/load/stacks"
      end

      def runs(command)
        shape_job.fetch("steps").find { |step| step["run"].to_s.include?(command) }
      end

      # The expression that is true for these stacks and no other
      def only_on(names)
        names.map { |name| "inputs.stack == '#{name}'" }.join(" || ").then { |any| names.size > 1 ? "(#{any})" : any }
      end

      # The stacks whose network has the service at the port
      def stacks_with(label, port = nil)
        stacks::ALL.select { |stack| stack.network[label] && (port.nil? || stack.network[label].last == port) }.map(&:name)
      end

      # The rows' database container, whichever of the two the stack started
      let(:database_container) { "${{ job.services.postgres.id || job.services.mysql.id }}" }

      it "is chosen at dispatch from the load test's shapes, or none for the probe and the queue rows (deploy-shape-benchmark/REQ-16)" do
        input = workflow("deploy-benchmark.yml").dig(true, "workflow_dispatch", "inputs", "shape")

        expect(input).to include("type" => "choice", "default" => "medium", "options" => shapes.names + [ "none" ])
        expect(jobs("deploy-benchmark.yml").transform_values { |job| job["if"] }).to eq(
          "probe" => "inputs.shape == 'none'", "rows" => "inputs.shape == 'none'", "shape" => "inputs.shape != 'none'"
        )
      end

      it "is dispatched with a stack and a Ruby beside the shape, the default stack on Ruby 3.4 unless chosen (deploy-shape-benchmark/REQ-16)" do
        inputs = workflow("deploy-benchmark.yml").dig(true, "workflow_dispatch", "inputs")

        expect(inputs.fetch("stack")).to include("type" => "choice", "default" => stacks::DEFAULT, "options" => stacks.names)
        expect(inputs.fetch("ruby")).to include("type" => "choice", "default" => stacks::DEFAULT_RUBY, "options" => stacks::RUBIES)
        expect(shape_job.fetch("name")).to eq("Shape ${{ inputs.shape }}, ${{ inputs.stack }}, Ruby ${{ inputs.ruby }}")
      end

      # A service whose image is empty doesn't start
      it "starts only the services the stack has: its network database, and Redis for Sidekiq (deploy-shape-benchmark/REQ-16)" do
        services = shape_job.fetch("services")

        expect(services.transform_values { |service| service["image"] }).to eq(
          "postgres" => "${{ #{only_on(stacks_with("Database", 5432))} && 'postgres:16' || '' }}",
          "mysql" => "${{ #{only_on(stacks_with("Database", 3306))} && 'mysql:8.4' || '' }}",
          "redis" => "${{ #{only_on(stacks_with("Redis"))} && 'redis:7' || '' }}"
        )
        # The user, password and database the rows' URLs name (benchmark/load/stacks.rb)
        expect(services.dig("postgres", "env")).to eq("POSTGRES_USER" => "red", "POSTGRES_PASSWORD" => "red", "POSTGRES_DB" => "red_benchmark")
        expect(services.dig("mysql", "env")).to eq("MYSQL_ROOT_PASSWORD" => "red", "MYSQL_DATABASE" => "red_benchmark")
      end

      it "runs on the runner of its architecture (deploy-shape-benchmark/REQ-16)" do
        arm, x64 = shapes::ALL.partition { |shape| shape.runner == "ubuntu-24.04-arm" }

        expect(x64.map(&:runner).uniq).to eq([ "ubuntu-24.04" ])
        expect(shape_job.fetch("runs-on"))
          .to eq("${{ #{arm.map { |shape| "inputs.shape == '#{shape.name}'" }.join(" || ")} && 'ubuntu-24.04-arm' || 'ubuntu-24.04' }}")
      end

      it "runs the rows inside a container held to the shape's limits (deploy-shape-benchmark/REQ-16)" do
        rows = runs("bin/benchmark ")

        expect(rows.fetch("env")).to include("SHAPE" => "${{ inputs.shape }}")
        expect(rows.fetch("run")).to include('ruby benchmark/load/shapes.rb "$SHAPE"', 'docker run --rm "${limits[@]}"')
      end

      it "tells the rows which shape they run in, so their report says so (deploy-shape-benchmark/REQ-19)" do
        expect(runs("bin/benchmark ").fetch("run")).to include('--env "BENCHMARK_SHAPE=$SHAPE"')
      end

      it "runs the load test held to the shape, on the stack and Ruby chosen (deploy-shape-benchmark/REQ-16)" do
        load = runs("bin/benchmark-load")

        expect(load.fetch("env")).to eq("SHAPE" => "${{ inputs.shape }}", "STACK" => "${{ inputs.stack }}", "RUBY" => "${{ inputs.ruby }}")
        expect(load.fetch("run")).to include('bin/benchmark-load --shape "$SHAPE" --stack "$STACK" --ruby "$RUBY" ')
      end

      it "runs the rows on the stack's database and queue, and on the Ruby chosen (deploy-shape-benchmark/REQ-16)" do
        rows = runs("bin/benchmark ")

        expect(rows.fetch("env")).to include("STACK" => "${{ inputs.stack }}", "RUBY" => "${{ inputs.ruby }}",
          "DATABASE" => database_container, "REDIS" => "${{ job.services.redis.id }}")
        expect(rows.fetch("run")).to include(
          'stack_text=$(ruby benchmark/load/stacks.rb --rows "$STACK" "$database_ip" "$redis_ip")',
          'mapfile -t stack <<<"$stack_text"', '"${stack[@]}"', '"ruby:$RUBY")'
        )
        # Only the stack says where the rows' database and queue are
        expect(rows.fetch("run")).not_to include("BENCHMARK_QUEUE", "BENCHMARK_DATABASE_URL", "REDIS_URL")
        # An address is looked up only for a container the stack started
        expect(rows.fetch("run")).to include(%(if [ -n "$DATABASE" ]; then database_ip=$(address "$DATABASE"); fi),
          %(if [ -n "$REDIS" ]; then redis_ip=$(address "$REDIS"); fi))
      end

      # bin/benchmark exits 1 when a row misses its budget, as the health
      # snapshot does on arm64, and that mustn't throw the load test away.
      it "runs the load test even when a row misses its budget (deploy-shape-benchmark/REQ-16)" do
        expect(runs("bin/benchmark-load")).to include("if" => "${{ !cancelled() }}")
        # The rows' table still reaches the summary, and the step still fails
        expect(runs("bin/benchmark ").fetch("run").lines.last(2).map(&:strip))
          .to eq([ 'cat tmp/deploy-benchmark/rows.md >> "$GITHUB_STEP_SUMMARY"', 'exit "${rows_status:-0}"' ])
        expect(runs("bin/benchmark ").fetch("run")).to include("--summary tmp/deploy-benchmark/rows.md || rows_status=$?")
      end

      it "delays the rows' network database as the shape's network would, before the rows run (deploy-shape-benchmark/REQ-17)" do
        steps = shape_job.fetch("steps")
        delay = steps.find { |step| step["run"].to_s.include?('shapes.rb --delay "$SHAPE" "$DATABASE"') }

        expect(delay).to include("if" => only_on(stacks_with("Database")))
        expect(delay.fetch("env")).to eq("SHAPE" => "${{ inputs.shape }}", "DATABASE" => database_container,
          "PORT" => "${{ #{only_on(stacks_with("Database", 3306))} && '3306' || '5432' }}")
        expect(stacks::ALL.flat_map { |stack| stack.network.fetch("Database", []).drop(1) }.uniq).to contain_exactly(5432, 3306)
        expect(delay.fetch("run")).to include("sudo modprobe sch_netem", database_address,
          'round_trip=$(ruby benchmark/load/shapes.rb --delay "$SHAPE" "$DATABASE" "$database_ip" "$PORT")')
        expect(steps.index(delay)).to be < steps.index(runs("bin/benchmark "))
      end

      it "delays the rows' Redis as well on Sidekiq's stack, before the rows run (deploy-shape-benchmark/REQ-17)" do
        steps = shape_job.fetch("steps")
        delay = steps.find { |step| step["run"].to_s.include?('shapes.rb --delay "$SHAPE" "$REDIS"') }

        expect(delay).to include("if" => only_on(stacks_with("Redis")))
        expect(delay.fetch("env")).to eq("SHAPE" => "${{ inputs.shape }}", "REDIS" => "${{ job.services.redis.id }}")
        expect(delay.fetch("run")).to include("sudo modprobe sch_netem",
          %q(redis_ip=$(docker inspect --format '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' "$REDIS")),
          'round_trip=$(ruby benchmark/load/shapes.rb --delay "$SHAPE" "$REDIS" "$redis_ip" 6379 Redis)')
        expect(stacks::ALL.filter_map { |stack| stack.network["Redis"] }.uniq).to eq([ [ "redis", 6379 ] ])
        expect(steps.index(delay)).to be < steps.index(runs("bin/benchmark "))
      end

      # A published port is answered by Docker's port proxy on the host, so a
      # connect there times the proxy, not the database across its network.
      let(:database_address) do
        %q(database_ip=$(docker inspect --format '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' "$DATABASE"))
      end

      it "has the rows reach their database and Redis at their own addresses, not through Docker's port proxy (deploy-shape-benchmark/REQ-17)" do
        rows = runs("bin/benchmark ")

        expect(rows.fetch("run")).to include(
          %q(address() { docker inspect --format '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' "$1"; })
        )
        expect(shape_job.fetch("services").values).to all(satisfy { |service| !service.key?("ports") })
      end

      # A run script has bash -e but not pipefail, and -e doesn't see a failure
      # inside a pipe or a process substitution, so either would go on without
      # the delay or the limits.
      it "stops when shapes.rb or stacks.rb fails, rather than go on without the delay, the limits or the stack (deploy-shape-benchmark/REQ-17)" do
        scripts = shape_job.fetch("steps").filter_map { |step| step["run"] if step["run"].to_s.match?(/s(hape|tack)s\.rb/) }

        expect(scripts.size).to eq(3)
        expect(scripts).to all(match(/=\$\(ruby benchmark\/load\/shapes\.rb /))
        expect(scripts.join.scan(/^.*s(?:hap|tack)s\.rb.*$/)).to all(match(/=\$\(ruby benchmark\/load\/s(hape|tack)s\.rb /))
        expect(scripts.join).not_to match(/s(hape|tack)s\.rb[^\n]*\||<\(ruby/)
      end

      it "keeps the rows' database and queue off the app's CPUs (deploy-shape-benchmark/REQ-16)" do
        expect(shape_job.fetch("services").values.map { |service| service["options"] })
          .to all(include("--cpuset-cpus #{shapes::REST}"))
      end

      it "keeps the reports when the run ends, however it ended (deploy-shape-benchmark/REQ-16)" do
        upload = shape_job.fetch("steps").find { |step| step["uses"].to_s.start_with?("actions/upload-artifact@") }

        expect(upload).to include("if" => "always()")
        expect(upload.dig("with", "path")).to include("tmp/deploy-benchmark/")
        expect(upload.dig("with", "name")).to eq("deploy-benchmark-${{ inputs.shape }}-${{ inputs.stack }}-ruby-${{ inputs.ruby }}")
      end
    end
  end

  # release-please's manifest config. The release candidate goes out as
  # `Release-As: 1.0.0-rc.1` (the design's "How the release candidate's
  # version is spelled"), and its GitHub release must say it's a prerelease.
  describe ".release-please-config.json" do
    let(:config) { JSON.parse(File.read(File.join(repo_root, ".release-please-config.json"))) }

    it "marks a prerelease's GitHub release as a prerelease (release-1-0-rc1/REQ-16)" do
      expect(config["prerelease"]).to be(true)
    end

    it "keeps the one package releasing as the ruby gem it is (release-1-0-rc1/REQ-16)" do
      expect(config.fetch("packages").keys).to eq([ "." ])
      expect(config.dig("packages", ".", "release-type")).to eq("ruby")
      expect(config.dig("packages", ".", "version-file")).to eq("lib/rails_error_dashboard/version.rb")
    end
  end

  describe "release.yml" do
    let(:release_jobs) { jobs("release.yml") }

    def job_steps(job_id)
      release_jobs.fetch(job_id).fetch("steps")
    end

    def runs?(step, command)
      step["run"].to_s.include?(command)
    end

    def version_check_step
      job_steps("test").find { |step| step.dig("env", "INPUT_VERSION") }
    end

    # Runs the version check the way a runner would (bash -eo pipefail), from
    # the repo root, with the Ruby running this spec first on PATH.
    def run_version_check(input_version)
      env = {
        "INPUT_VERSION" => input_version,
        "PATH" => "#{RbConfig::CONFIG['bindir']}#{File::PATH_SEPARATOR}#{ENV['PATH']}"
      }
      Bundler.with_unbundled_env do
        Open3.capture2e(env, "bash", "-eo", "pipefail", "-c", version_check_step.fetch("run"), chdir: repo_root)
      end
    end

    it "grants id-token: write to the publish job alone, and nothing at the workflow level (ci-least-privilege/REQ-3)" do
      expect(workflow("release.yml")["permissions"]).to eq({})

      with_id_token = release_jobs.keys.select { |job_id| effective_permissions("release.yml", job_id)&.dig("id-token") == "write" }
      expect(with_id_token).to eq([ "publish" ])
      expect(effective_permissions("release.yml", "publish")).to eq({ "contents" => "write", "id-token" => "write" })
    end

    it "runs the test suite and RuboCop only in the read-only test job (ci-least-privilege/REQ-4)" do
      testing = release_jobs.keys.select do |job_id|
        Array(release_jobs[job_id]["steps"]).any? { |step| runs?(step, "bundle exec rspec") || runs?(step, "bundle exec rubocop") }
      end

      expect(testing).to eq([ "test" ])
      expect(effective_permissions("release.yml", "test")).to eq({ "contents" => "read" })
    end

    it "gives release-please only what it needs to open release PRs and releases (ci-least-privilege/REQ-5)" do
      expect(effective_permissions("release.yml", "release")).to eq({ "contents" => "write", "pull-requests" => "write" })
    end

    it "installs the publish job's bundle without the development and test groups (ci-least-privilege/REQ-6)" do
      groups = release_jobs.fetch("publish").fetch("env").fetch("BUNDLE_WITHOUT").split(":")

      expect(groups).to include("development", "test")
    end

    it "restores no Bundler cache in any job, so every gem is installed fresh (ci-least-privilege/REQ-6)" do
      cached = steps("release.yml").select { |_job_id, step| step.dig("with", "bundler-cache") == true }

      expect(cached).to eq([])
    end

    it "publishes only after the test job has passed in the same run (ci-least-privilege/REQ-8)" do
      test_job = release_jobs.fetch("test")
      publish = release_jobs.fetch("publish")

      expect(Array(test_job["needs"])).to eq([ "release" ])
      # On a dispatch, `release` is skipped; without !cancelled() the skip
      # would propagate and silently skip test and publish too.
      expect(test_job["if"]).to include("!cancelled()", "workflow_dispatch", "needs.release.outputs.release_created")
      expect(Array(publish["needs"])).to eq([ "test" ])
      expect(publish["if"]).to include("!cancelled()", "needs.test.result == 'success'")
    end

    it "publishes from the rubygems environment (ci-least-privilege/REQ-9)" do
      environment = release_jobs.fetch("publish").fetch("environment")

      expect(environment.is_a?(Hash) ? environment["name"] : environment).to eq("rubygems")
    end

    it "pins every action it uses to a full commit SHA (ci-least-privilege/REQ-13)" do
      references = steps("release.yml").map { |_job_id, step| step["uses"] }.compact +
        release_jobs.values.map { |job| job["uses"] }.compact
      unpinned = references.reject { |ref| ref.start_with?("./") || ref.match?(/@\h{40}\z/) }

      expect(references).not_to be_empty
      expect(unpinned).to eq([])
    end

    it "runs the demo smoke test after a publish from main, with read and issues access (ci-least-privilege/REQ-14)" do
      smoke = release_jobs.fetch("smoke-test")

      expect(smoke["uses"]).to eq("./.github/workflows/smoke-test-demo.yml")
      expect(Array(smoke["needs"])).to eq([ "publish" ])
      expect(smoke["if"]).to include("github.event_name == 'push'", "needs.publish.result == 'success'")
      expect(effective_permissions("release.yml", "smoke-test")).to eq({ "contents" => "read", "issues" => "write" })
    end

    # The publish job's release-gem step, and the version its `uses:` line
    # names in a comment: YAML drops comments, and the SHA alone is the pin.
    def release_gem_step
      job_steps("publish").find { |step| step["uses"].to_s.start_with?("rubygems/release-gem@") }
    end

    def release_gem_version
      line = File.readlines(File.join(repo_root, ".github/workflows/release.yml"))
        .find { |text| text.include?("uses: #{release_gem_step.fetch('uses')} # v") }
      Gem::Version.new(line[/ # v(\d+\.\d+\.\d+)\s*\z/, 1]) if line
    end

    it "publishes with rubygems/release-gem v1.4.2 or later, which waits for the gem without rubygems-await (hardening-1-0-rc2/REQ-91)" do
      expect(release_gem_step).not_to be_nil
      expect(release_gem_version).not_to be_nil, "the release-gem line should name its version in a comment"
      expect(release_gem_version).to be >= Gem::Version.new("1.4.2")
    end

    # release-gem signs the gem with `gem exec sigstore-cli` in an environment
    # cleared of the bundle; json 3 installed beside it, where that command
    # finds gems, broke both release candidates' attestations.
    it "installs the publish job's bundle in a path of its own, and leaves attestations on (hardening-1-0-rc2/REQ-92)" do
      expect(release_jobs.fetch("publish").fetch("env")["BUNDLE_PATH"]).to eq("vendor/bundle")
      expect(release_gem_step.dig("with", "attestations")).to be_nil
    end

    it "passes the smoke test only the two demo secrets (ci-least-privilege/REQ-17)" do
      expect(release_jobs.fetch("smoke-test")["secrets"]).to eq(
        "DEMO_USER" => "${{ secrets.DEMO_USER }}",
        "DEMO_PASSWORD" => "${{ secrets.DEMO_PASSWORD }}"
      )
    end

    describe "the republish version check (ci-least-privilege/REQ-15)" do
      it "runs on dispatch only, before the test suite" do
        check_index = job_steps("test").index(version_check_step)
        rspec_index = job_steps("test").index { |step| runs?(step, "bundle exec rspec") }

        expect(version_check_step["if"]).to include("workflow_dispatch")
        expect(version_check_step.dig("env", "INPUT_VERSION")).to eq("${{ inputs.version }}")
        expect(check_index).to be < rspec_index
      end

      it "passes when the input matches version.rb" do
        output, status = run_version_check(RailsErrorDashboard::VERSION)

        expect(status).to be_success, output
      end

      it "fails when the input differs from version.rb" do
        output, status = run_version_check("0.0.0-not-this-version")

        expect(status).not_to be_success
        expect(output).to include("does not match")
      end
    end
  end

  # Upgrades a fresh app from the latest patch of every 0.x minor to the
  # branch, on all three databases, when the maintainer dispatches it.
  describe "upgrade-matrix.yml" do
    let(:name) { "upgrade-matrix.yml" }
    let(:text) { File.read(File.join(repo_root, ".github/workflows", name)) }
    let(:upgrade_job) { jobs(name).fetch("upgrade") }

    def step_named(job_id, step_name)
      jobs(name).fetch(job_id).fetch("steps").find { |step| step["name"] == step_name } or
        raise "no step #{step_name.inspect} in #{job_id}"
    end

    # Runs a step's script in an empty directory, the way a runner would, with
    # the given programs stubbed ahead of the real ones on PATH.
    def run_step(script, stubs:, env: {})
      Dir.mktmpdir("red_upgrade_matrix") do |dir|
        stubs.each do |path, body|
          FileUtils.mkdir_p(File.join(dir, File.dirname(path)))
          File.write(File.join(dir, path), "#!/bin/sh\n#{body}\n")
          File.chmod(0o755, File.join(dir, path))
        end
        output = File.join(dir, "github_output")
        summary = File.join(dir, "step_summary")
        env = git_env.merge("PATH" => "#{File.join(dir, 'stub')}:#{ENV.fetch('PATH')}",
          "GITHUB_OUTPUT" => output, "GITHUB_STEP_SUMMARY" => summary).merge(env)
        log, status = Open3.capture2e(env, "bash", "-eo", "pipefail", "-c", script, chdir: dir)
        read = ->(file) { File.exist?(file) ? File.read(file) : "" }
        { status: status, log: log, output: read.call(output), summary: read.call(summary) }
      end
    end

    it "runs only when dispatched by hand (release-1-0-rc1/REQ-14)" do
      expect(workflow(name).fetch(true).keys).to eq([ "workflow_dispatch" ])
    end

    it "gives every job read access to the repository and nothing else (release-1-0-rc1/REQ-14)" do
      permissions = jobs(name).keys.map { |job_id| effective_permissions(name, job_id) }

      expect(permissions).to all(eq({ "contents" => "read" }))
    end

    it "uses no secrets, and not even the job's own token (release-1-0-rc1/REQ-14)" do
      expect(text).not_to match(/secrets\.|github\.token|GITHUB_TOKEN/)
    end

    it "is held to least privilege with the other workflows (release-1-0-rc1/REQ-14)" do
      expect(hardened_workflows).to include(name)
    end

    it "upgrades every picked release on SQLite, PostgreSQL and MySQL, each row on its own (release-1-0-rc1/REQ-13)" do
      strategy = upgrade_job.fetch("strategy")

      expect(strategy.fetch("fail-fast")).to be(false)
      expect(strategy.fetch("matrix").fetch("database")).to eq(%w[sqlite postgresql mysql])
      expect(strategy.fetch("matrix").fetch("from_version")).to eq("${{ fromJSON(needs.versions.outputs.versions) }}")
      expect(upgrade_job.fetch("needs")).to eq("versions")
    end

    it "starts only the row's own database server (release-1-0-rc1/REQ-13)" do
      services = upgrade_job.fetch("services")

      expect(services.fetch("postgres").fetch("image")).to eq("${{ matrix.database == 'postgresql' && 'postgres:16' || '' }}")
      expect(services.fetch("mysql").fetch("image")).to eq("${{ matrix.database == 'mysql' && 'mysql:8.4' || '' }}")
      expect(upgrade_job.fetch("env").fetch("UPGRADE_DATABASE")).to eq("${{ matrix.database }}")
      expect(upgrade_job.fetch("env").fetch("UPGRADE_FROM_VERSION")).to eq("${{ matrix.from_version }}")
    end

    it "picks the latest stable patch of every 0.x minor from RubyGems (release-1-0-rc1/REQ-13)" do
      listing = %w[0.1.1 0.1.38 0.1.9 0.2.4 0.10.0 0.18.0 0.18.1].map { |v| { "number" => v, "prerelease" => false } } +
        [ { "number" => "1.0.0.rc1", "prerelease" => true }, { "number" => "0.19.0.pre", "prerelease" => true },
          { "number" => "1.2.0", "prerelease" => false } ]
      Dir.mktmpdir do |fixtures|
        File.write(File.join(fixtures, "versions.json"), JSON.generate(listing))
        result = run_step(step_named("versions", "Pick the latest patch of every 0.x minor").fetch("run"),
          stubs: { "stub/curl" => "cat #{File.join(fixtures, 'versions.json')}" })

        expect(result[:status]).to be_success, result[:log]
        expect(result[:output]).to eq("versions=[\"0.1.38\",\"0.2.4\",\"0.10.0\",\"0.18.1\"]\n")
      end
    end

    it "fails the pick when RubyGems lists no 0.x release (release-1-0-rc1/REQ-13)" do
      result = run_step(step_named("versions", "Pick the latest patch of every 0.x minor").fetch("run"),
        stubs: { "stub/curl" => "echo '[]'" })

      expect(result[:status]).not_to be_success
    end

    describe "a row's outcome" do
      let(:script) { step_named("upgrade", "Upgrade to this branch").fetch("run") }
      let(:row) { { "UPGRADE_FROM_VERSION" => "0.6.4", "UPGRADE_DATABASE" => "mysql" } }

      def outcome(exit_status)
        run_step(script, stubs: { "bin/pre-release-test" => "exit #{exit_status}" }, env: row)
      end

      it "passes and reports the upgrade when the harness passes (release-1-0-rc1/REQ-13)" do
        result = outcome(0)

        expect(result[:status]).to be_success
        expect(result[:summary]).to include("| 0.6.4 | mysql | upgraded |")
      end

      it "doesn't fail, and says so, when the release doesn't install on the database (release-1-0-rc1/REQ-13)" do
        result = outcome(3)

        expect(result[:status]).to be_success
        expect(result[:summary]).to include("| 0.6.4 | mysql | doesn't install |")
        expect(result[:log]).to include("::notice title=Doesn't install::0.6.4 doesn't install on mysql")
      end

      it "fails when the upgrade fails (release-1-0-rc1/REQ-13)" do
        result = outcome(1)

        expect(result[:status].exitstatus).to eq(1)
        expect(result[:summary]).to include("| 0.6.4 | mysql | FAILED |")
      end
    end
  end

  describe "smoke-test-demo.yml" do
    # release.yml passes these two by name (no `secrets: inherit`), and a
    # caller can only pass secrets the called workflow declares.
    it "declares the two demo secrets it reads as optional workflow_call secrets (ci-least-privilege/REQ-17)" do
      secrets = workflow("smoke-test-demo.yml").fetch(true).fetch("workflow_call").fetch("secrets")

      expect(secrets.keys).to contain_exactly("DEMO_USER", "DEMO_PASSWORD")
      expect(secrets.values.map { |secret| secret["required"] }).to all(be(false))
    end
  end

  describe "Gemfile" do
    # The release job installs the bundle with the development and test groups
    # left out. Anything in the default group is installed, and built, there.
    it "keeps only the gem, rails and the json constraint in the default group (ci-least-privilege/REQ-7)" do
      dsl = Bundler::Dsl.new
      dsl.eval_gemfile(File.join(repo_root, "Gemfile"))
      default_group = dsl.dependencies.select { |dep| dep.groups.include?(:default) }.map(&:name)

      expect(default_group - %w[rails_error_dashboard rails json]).to eq([])
    end
  end

  # The chaos apps run Sidekiq inline, which skips its retry path: only a real
  # process shows a retried job stored as its own error (hardening-1-0-rc2/REQ-190).
  describe "the Sidekiq process test" do
    let(:job) { workflow("test.yml").fetch("jobs").fetch("sidekiq") }

    it "runs a real Sidekiq on Redis, on 8.1 and on 7.2.4 (hardening-1-0-rc2/REQ-190)" do
      expect(job.dig("strategy", "matrix", "sidekiq")).to contain_exactly("8.1", "7.2.4")
      expect(job.dig("services", "redis", "image")).to start_with("redis:")
      expect(job.dig("env", "REDIS_URL")).to end_with("/14")
      expect(job.fetch("steps").map { |step| step["run"] }).to include("bin/pre-release-test full_sidekiq")
    end
  end
end
