# frozen_string_literal: true

require "rails_helper"
require "open3"
require "rails/generators"
require "generators/rails_error_dashboard/install/install_generator"

RSpec.describe RailsErrorDashboard::Generators::InstallGenerator, type: :generator do
  include FileUtils

  let(:destination_root) { File.expand_path("../../tmp/generator_test", __dir__) }

  before do
    # Create a minimal Rails app structure for testing
    mkdir_p("#{destination_root}/config/initializers")

    # Create a minimal routes.rb file
    File.write("#{destination_root}/config/routes.rb", <<~RUBY)
      Rails.application.routes.draw do
      end
    RUBY
  end

  after do
    # Clean up generated files
    rm_rf(destination_root)
  end

  def run_generator(args = [])
    # Temporarily disable stdin to prevent interactive prompts during tests
    allow($stdin).to receive(:tty?).and_return(false)

    # Parse CLI args into options hash for proper Thor option handling
    # Thor doesn't auto-parse args when calling .new() directly, so we need to
    # manually convert CLI strings like "--slack" into {slack: true}
    options = {}
    args.each do |arg|
      if arg.start_with?("--")
        # Extract key: "--slack" => :slack, "--no-interactive" => :interactive
        key = arg.sub(/^--/, "").sub(/^no-/, "").gsub("-", "_").to_sym
        # Determine value: "--slack" => true, "--no-interactive" => false
        value = !arg.start_with?("--no-")
        options[key] = value
      end
    end

    behavior_options = { destination_root: destination_root }
    generator = described_class.new([], options, behavior_options)
    # Force overwrite to prevent interactive conflict prompts in tests
    generator.options = generator.options.merge(force: true)
    generator.invoke_all
  end

  # The [3/3] Advanced Options question was never asked: the async_logging
  # option defaults to true, so "was any advanced flag passed?" always said yes.
  # And once asked, answering no to async logging was overridden by that default.
  describe "interactive [3/3] Advanced Options" do
    def run_interactive(answers, options = {})
      allow($stdin).to receive(:tty?).and_return(true)
      generator = described_class.new([], options, destination_root: destination_root)
      generator.options = generator.options.merge(force: true)
      asked = []
      allow(generator).to receive(:ask) do |prompt, *|
        asked << prompt
        answers.find { |pattern, _| prompt.match?(pattern) }&.last || ""
      end
      original = $stdout
      $stdout = StringIO.new
      generator.invoke_all
      asked
    ensure
      $stdout = original
    end

    def answers(async:)
      {
        /Set up notifications/ => "n", /Enable all\?/ => "n", /Configure advanced options/ => "y",
        %r{Enable\? \(Y/n\)} => async, %r{Enable\? \(y/N\)} => "n", %r{Choose \(1/2/3\)} => "1"
      }
    end

    let(:initializer) { File.read(File.join(destination_root, "config/initializers/rails_error_dashboard.rb")) }

    it "asks it when no advanced flag is passed" do
      asked = run_interactive(answers(async: ""))

      expect(asked).to include(a_string_matching(/Configure advanced options/))
    end

    it "keeps async logging on when Enter is pressed at its prompt" do
      run_interactive(answers(async: ""))

      expect(initializer).to match(/^  config\.async_logging = true$/)
    end

    # Anchored: the template's comments also mention "config.async_logging = false".
    it "turns async logging off when answered no" do
      run_interactive(answers(async: "n"))

      expect(initializer).to match(/^  config\.async_logging = false$/)
    end

    it "skips the question when an advanced flag is passed" do
      asked = run_interactive(answers(async: ""), { error_sampling: true })

      expect(asked).not_to include(a_string_matching(/Configure advanced options/))
    end

    it "treats --no-async-logging as a flag, and honours it" do
      asked = run_interactive(answers(async: ""), { async_logging: false })

      expect(asked).not_to include(a_string_matching(/Configure advanced options/))
      expect(initializer).to match(/^  config\.async_logging = false$/)
    end
  end

  # The installer said async logging used Rails' :async adapter with "no extra
  # process needed", and that the dashboard "also works at /error_dashboard".
  # RED's jobs run on the app's own Active Job adapter, which is Solid Queue in
  # Rails 8 production and needs a worker; nothing serves /error_dashboard.
  describe "what the installer tells a new user" do
    let(:output) do
      original = $stdout
      $stdout = StringIO.new
      run_generator [ "--no-interactive" ]
      $stdout.string
    ensure
      $stdout = original
    end

    let(:initializer) { File.read("#{destination_root}/config/initializers/rails_error_dashboard.rb") }

    it "never claims async logging needs no worker" do
      text = output + initializer + described_class.class_options[:async_logging].description

      expect(text).not_to include("no extra process needed")
      expect(text).not_to include("no extra infrastructure needed")
    end

    it "says async logging runs on the app's Active Job adapter and needs a worker for RED's queues" do
      expect(output).to include("config.active_job.queue_adapter")
      expect(output).to include("default and error_notifications")
      expect(initializer).to include("config.active_job.queue_adapter")
    end

    # live-updates-client/REQ-11
    it "writes enable_live_updates = false and names what live updates need" do
      output

      expect(initializer).to match(/^  config\.enable_live_updates = false$/)
      expect(initializer).to include("turbo-rails")
      expect(initializer).to include("ActionCable")
      expect(initializer).to include("cross-process")
    end

    it "does not claim the dashboard is served at /error_dashboard" do
      output

      expect(File.read("#{destination_root}/config/routes.rb")).not_to include("/error_dashboard")
    end
  end

  describe "basic installation" do
    context "with default options (non-interactive)" do
      before do
        run_generator [ "--no-interactive" ]
      end

      it "creates initializer file" do
        initializer_path = "#{destination_root}/config/initializers/rails_error_dashboard.rb"
        expect(File.exist?(initializer_path)).to be true

        initializer_content = File.read(initializer_path)
        expect(initializer_content).to include("RailsErrorDashboard.configure")
        expect(initializer_content).to include("config.dashboard_username")
        expect(initializer_content).to include("config.dashboard_password")
      end

      it "adds route" do
        routes_content = File.read("#{destination_root}/config/routes.rb")
        expect(routes_content).to include("mount RailsErrorDashboard::Engine => '/red'")
      end

      it "disables all optional features by default" do
        initializer_content = File.read("#{destination_root}/config/initializers/rails_error_dashboard.rb")

        # Notifications should be disabled
        expect(initializer_content).to include("config.enable_slack_notifications = false")
        expect(initializer_content).to include("config.enable_email_notifications = false")
        expect(initializer_content).to include("config.enable_discord_notifications = false")
        expect(initializer_content).to include("config.enable_telegram_notifications = false")
        expect(initializer_content).to include("config.enable_pagerduty_notifications = false")
        expect(initializer_content).to include("config.enable_webhook_notifications = false")

        # Async logging is ON by default (uses Rails :async adapter, zero infrastructure)
        expect(initializer_content).to include("config.async_logging = true")
        expect(initializer_content).to include("config.sampling_rate = 1.0")
        expect(initializer_content).to include("config.use_separate_database = false")

        # Advanced analytics should be disabled
        expect(initializer_content).to include("config.enable_baseline_alerts = false")
        expect(initializer_content).to include("config.enable_similar_errors = false")
        expect(initializer_content).to include("config.enable_co_occurring_errors = false")
        expect(initializer_content).to include("config.enable_error_cascades = false")
        expect(initializer_content).to include("config.enable_error_correlation = false")
        expect(initializer_content).to include("config.enable_platform_comparison = false")
        expect(initializer_content).to include("config.enable_occurrence_patterns = false")
      end

      it "always enables core features" do
        initializer_content = File.read("#{destination_root}/config/initializers/rails_error_dashboard.rb")

        expect(initializer_content).to include("config.enable_middleware = true")
        expect(initializer_content).to include("config.enable_error_subscriber = true")
        expect(initializer_content).to include("config.retention_days = 90")
      end
    end

    context "with non-interactive mode" do
      it "skips prompts and uses defaults" do
        expect { run_generator [ "--no-interactive" ] }.not_to raise_error
      end
    end
  end

  describe "feature selection via command-line flags" do
    context "enabling Slack notifications" do
      before do
        run_generator [ "--no-interactive", "--slack" ]
      end

      it "enables Slack in generated initializer" do
        initializer_content = File.read("#{destination_root}/config/initializers/rails_error_dashboard.rb")

        expect(initializer_content).to include("# Slack Notifications - ENABLED")
        expect(initializer_content).to include("config.enable_slack_notifications = true")
        expect(initializer_content).to include('config.slack_webhook_url = ENV["SLACK_WEBHOOK_URL"]')
      end

      it "keeps other notifications disabled" do
        initializer_content = File.read("#{destination_root}/config/initializers/rails_error_dashboard.rb")

        expect(initializer_content).to include("config.enable_email_notifications = false")
        expect(initializer_content).to include("config.enable_discord_notifications = false")
      end
    end

    context "enabling email notifications" do
      before do
        run_generator [ "--no-interactive", "--email" ]
      end

      it "enables email in generated initializer" do
        initializer_content = File.read("#{destination_root}/config/initializers/rails_error_dashboard.rb")

        expect(initializer_content).to include("# Email Notifications - ENABLED")
        expect(initializer_content).to include("config.enable_email_notifications = true")
        expect(initializer_content).to include("ERROR_NOTIFICATION_EMAILS")
      end
    end

    context "enabling async logging" do
      before do
        run_generator [ "--no-interactive", "--async_logging" ]
      end

      it "enables async logging in generated initializer" do
        initializer_content = File.read("#{destination_root}/config/initializers/rails_error_dashboard.rb")

        expect(initializer_content).to include("# Async Error Logging - ENABLED")
        expect(initializer_content).to include("config.async_logging = true")
      end
    end

    # Neither ever did anything, so a new initializer shouldn't start life with a
    # deprecation warning.
    { "--async_logging" => "true", "--no-async_logging" => "false" }.each do |flag, value|
      context "with #{flag}" do
        before { run_generator [ "--no-interactive", flag ] }

        let(:initializer_content) { File.read("#{destination_root}/config/initializers/rails_error_dashboard.rb") }

        it "writes neither dead option, live or commented (deprecations-0-18/REQ-8)" do
          expect(initializer_content).not_to match(/async_adapter|llm_observability_content_capture/)
        end

        it "still writes the async logging choice (deprecations-0-18/REQ-8)" do
          expect(initializer_content).to include("config.async_logging = #{value}")
        end
      end
    end

    context "enabling error sampling" do
      before do
        run_generator [ "--no-interactive", "--error_sampling" ]
      end

      it "enables error sampling in generated initializer" do
        initializer_content = File.read("#{destination_root}/config/initializers/rails_error_dashboard.rb")

        expect(initializer_content).to include("# Error Sampling - ENABLED")
        expect(initializer_content).to include("config.sampling_rate = 0.5")
      end
    end

    context "enabling separate database" do
      before do
        run_generator [ "--no-interactive", "--separate_database" ]
      end

      it "enables separate database in generated initializer" do
        initializer_content = File.read("#{destination_root}/config/initializers/rails_error_dashboard.rb")

        expect(initializer_content).to include("# Separate Error Database - ENABLED")
        expect(initializer_content).to include("config.use_separate_database = true")
      end
    end

    context "enabling multiple advanced analytics features" do
      before do
        run_generator [
          "--no-interactive",
          "--baseline_alerts",
          "--similar_errors",
          "--error_cascades"
        ]
      end

      it "enables all specified analytics features" do
        initializer_content = File.read("#{destination_root}/config/initializers/rails_error_dashboard.rb")

        expect(initializer_content).to include("# Baseline Anomaly Alerts - ENABLED")
        expect(initializer_content).to include("config.enable_baseline_alerts = true")
        expect(initializer_content).to include("config.baseline_alert_threshold_std_devs = 2.0")

        expect(initializer_content).to include("# Fuzzy Error Matching - ENABLED")
        expect(initializer_content).to include("config.enable_similar_errors = true")

        expect(initializer_content).to include("# Error Cascade Detection - ENABLED")
        expect(initializer_content).to include("config.enable_error_cascades = true")
      end

      it "keeps unspecified analytics features disabled" do
        initializer_content = File.read("#{destination_root}/config/initializers/rails_error_dashboard.rb")

        expect(initializer_content).to include("config.enable_co_occurring_errors = false")
        expect(initializer_content).to include("config.enable_error_correlation = false")
        expect(initializer_content).to include("config.enable_platform_comparison = false")
        expect(initializer_content).to include("config.enable_occurrence_patterns = false")
      end
    end

    context "enabling all features at once" do
      before do
        run_generator [
          "--no-interactive",
          "--slack",
          "--email",
          "--discord",
          "--telegram",
          "--pagerduty",
          "--webhooks",
          "--async_logging",
          "--error_sampling",
          "--separate_database",
          "--baseline_alerts",
          "--similar_errors",
          "--co_occurring_errors",
          "--error_cascades",
          "--error_correlation",
          "--platform_comparison",
          "--occurrence_patterns"
        ]
      end

      it "enables all notification channels" do
        initializer_content = File.read("#{destination_root}/config/initializers/rails_error_dashboard.rb")

        expect(initializer_content).to include("config.enable_slack_notifications = true")
        expect(initializer_content).to include("config.enable_email_notifications = true")
        expect(initializer_content).to include("config.enable_discord_notifications = true")
        expect(initializer_content).to include("config.enable_telegram_notifications = true")
        expect(initializer_content).to include('config.telegram_bot_token = ENV["TELEGRAM_BOT_TOKEN"]')
        expect(initializer_content).to include('config.telegram_chat_id = ENV["TELEGRAM_CHAT_ID"]')
        expect(initializer_content).to include("config.enable_pagerduty_notifications = true")
        expect(initializer_content).to include("config.enable_webhook_notifications = true")
      end

      it "enables all performance features" do
        initializer_content = File.read("#{destination_root}/config/initializers/rails_error_dashboard.rb")

        expect(initializer_content).to include("config.async_logging = true")
        expect(initializer_content).to include("config.sampling_rate = 0.5")
        expect(initializer_content).to include("config.use_separate_database = true")
      end

      it "enables all advanced analytics features" do
        initializer_content = File.read("#{destination_root}/config/initializers/rails_error_dashboard.rb")

        expect(initializer_content).to include("config.enable_baseline_alerts = true")
        expect(initializer_content).to include("config.enable_similar_errors = true")
        expect(initializer_content).to include("config.enable_co_occurring_errors = true")
        expect(initializer_content).to include("config.enable_error_cascades = true")
        expect(initializer_content).to include("config.enable_error_correlation = true")
        expect(initializer_content).to include("config.enable_platform_comparison = true")
        expect(initializer_content).to include("config.enable_occurrence_patterns = true")
      end
    end
  end

  describe "generated initializer structure" do
    before do
      run_generator [ "--no-interactive" ]
    end

    it "contains all configuration sections" do
      initializer_content = File.read("#{destination_root}/config/initializers/rails_error_dashboard.rb")

      expect(initializer_content).to include("AUTHENTICATION")
      expect(initializer_content).to include("CORE FEATURES")
      expect(initializer_content).to include("NOTIFICATION SETTINGS")
      expect(initializer_content).to include("PERFORMANCE & SCALABILITY")
      expect(initializer_content).to include("DATABASE CONFIGURATION")
      expect(initializer_content).to include("ADVANCED ANALYTICS")
      expect(initializer_content).to include("ADDITIONAL CONFIGURATION")
    end

    it "includes authenticate_with documentation with Warden example" do
      initializer_content = File.read("#{destination_root}/config/initializers/rails_error_dashboard.rb")

      expect(initializer_content).to include("authenticate_with")
      expect(initializer_content).to include("Devise")
      expect(initializer_content).to include("warden")
      expect(initializer_content).to include("instance_exec")
    end

    it "includes retention cleanup scheduling guidance" do
      initializer_content = File.read("#{destination_root}/config/initializers/rails_error_dashboard.rb")

      expect(initializer_content).to include("retention_cleanup")
      expect(initializer_content).to include("RetentionCleanupJob")
    end

    it "provides helpful comments for each feature" do
      initializer_content = File.read("#{destination_root}/config/initializers/rails_error_dashboard.rb")

      # Each disabled feature should have "To enable:" comments
      expect(initializer_content).to include("# To enable: Set config.enable_slack_notifications = true")
      expect(initializer_content).to include("# To disable: Set config.async_logging = false")
      expect(initializer_content).to include("# To enable: Set config.enable_baseline_alerts = true")
    end

    it "includes environment variable placeholders" do
      initializer_content = File.read("#{destination_root}/config/initializers/rails_error_dashboard.rb")

      expect(initializer_content).to include('ENV.fetch("ERROR_DASHBOARD_USER"')
      expect(initializer_content).to include('ENV.fetch("ERROR_DASHBOARD_PASSWORD"')
      expect(initializer_content).to include('ENV["SLACK_WEBHOOK_URL"]')
      expect(initializer_content).to include('ENV["APP_VERSION"]')
      expect(initializer_content).to include('ENV["GIT_SHA"]')
    end

    it "sets sensible defaults" do
      initializer_content = File.read("#{destination_root}/config/initializers/rails_error_dashboard.rb")

      expect(initializer_content).to include('config.dashboard_username = ENV.fetch("ERROR_DASHBOARD_USER", "gandalf")')
      expect(initializer_content).to include('config.dashboard_password = ENV.fetch("ERROR_DASHBOARD_PASSWORD", "youshallnotpass")')
      expect(initializer_content).to include("config.retention_days = 90")
      expect(initializer_content).to include("config.max_backtrace_lines = 100")
    end
  end

  describe "migrations" do
    context "with default (same) database" do
      before do
        run_generator [ "--no-interactive" ]
      end

      it "copies migrations to db/migrate" do
        migration_files = Dir.glob("#{destination_root}/db/migrate/*rails_error_dashboard*.rb")
        expect(migration_files).not_to be_empty
      end

      it "does not create db/error_dashboard_migrate" do
        expect(Dir.exist?("#{destination_root}/db/error_dashboard_migrate")).to be false
      end

      it "adds .rails_error_dashboard suffix to migration filenames" do
        migration_files = Dir.glob("#{destination_root}/db/migrate/*.rb")
        migration_files.each do |f|
          expect(File.basename(f)).to match(/\.rails_error_dashboard\.rb$/)
        end
      end

      it "is idempotent (skips already-installed migrations)" do
        first_count = Dir.glob("#{destination_root}/db/migrate/*rails_error_dashboard*.rb").size
        # Run generator again
        run_generator [ "--no-interactive" ]
        second_count = Dir.glob("#{destination_root}/db/migrate/*rails_error_dashboard*.rb").size
        expect(second_count).to eq(first_count)
      end
    end

    context "with separate database" do
      before do
        run_generator [ "--no-interactive", "--separate_database" ]
      end

      it "copies migrations to db/error_dashboard_migrate" do
        migration_files = Dir.glob("#{destination_root}/db/error_dashboard_migrate/*rails_error_dashboard*.rb")
        expect(migration_files).not_to be_empty
      end

      it "does not copy migrations to db/migrate" do
        migration_files = Dir.glob("#{destination_root}/db/migrate/*rails_error_dashboard*.rb")
        expect(migration_files).to be_empty
      end
    end

    context "upgrade: re-running with existing separate database config" do
      before do
        # First install with separate database
        run_generator [ "--no-interactive", "--separate_database" ]
        # Verify initial state
        expect(Dir.glob("#{destination_root}/db/error_dashboard_migrate/*rails_error_dashboard*.rb")).not_to be_empty
        # Re-run WITHOUT --separate_database (simulating upgrade)
        run_generator [ "--no-interactive" ]
      end

      it "does not duplicate migrations into db/migrate" do
        wrong_dir = Dir.glob("#{destination_root}/db/migrate/*rails_error_dashboard*.rb")
        expect(wrong_dir).to be_empty
      end

      it "preserves use_separate_database = true in initializer" do
        content = File.read("#{destination_root}/config/initializers/rails_error_dashboard.rb")
        expect(content).to include("config.use_separate_database = true")
      end

      it "is idempotent on re-run (no duplicate migrations)" do
        count_before = Dir.glob("#{destination_root}/db/error_dashboard_migrate/*rails_error_dashboard*.rb").size
        run_generator [ "--no-interactive" ]
        count_after = Dir.glob("#{destination_root}/db/error_dashboard_migrate/*rails_error_dashboard*.rb").size
        expect(count_after).to eq(count_before)
      end
    end

    context "cross-directory migration detection" do
      it "does not copy to db/migrate if migrations already exist in db/error_dashboard_migrate" do
        run_generator [ "--no-interactive", "--separate_database" ]
        run_generator [ "--no-interactive" ]
        wrong_dir = Dir.glob("#{destination_root}/db/migrate/*rails_error_dashboard*.rb")
        expect(wrong_dir).to be_empty
      end
    end
  end

  # To a glob these characters are a pattern: a second install saw none of the
  # first one's migrations and copied them all again (hardening-1-0-rc2/REQ-148).
  describe "migrations in a directory whose name has a glob's characters (hardening-1-0-rc2/REQ-151)" do
    [ "app [eu]", "app {eu}" ].each do |name|
      context "in #{name}" do
        let(:destination_root) { File.expand_path("../../tmp/generator_test/#{name}", __dir__) }
        let(:shipped) { Dir.children(RailsErrorDashboard::Engine.root.join("db", "migrate")).size }

        after { rm_rf(File.dirname(destination_root)) }

        def copied(dir) = Dir.children(File.join(destination_root, dir)).grep(/rails_error_dashboard/).sort

        # A day later: within one second a second copy gets the same names.
        it "copies no migration a second time, nor to the other database's directory" do
          run_generator [ "--no-interactive" ]
          first = copied("db/migrate")
          travel(1.day) do
            run_generator [ "--no-interactive" ]
            run_generator [ "--no-interactive", "--separate_database" ]
          end

          expect(first.size).to eq(shipped)
          expect([ copied("db/migrate"), copied("db/error_dashboard_migrate") ]).to eq([ first, [] ])
        end

        it "numbers its migrations after the app's own" do
          mkdir_p(File.join(destination_root, "db/migrate"))
          File.write(File.join(destination_root, "db/migrate/20990101000000_create_users.rb"), "")

          run_generator [ "--no-interactive" ]

          expect(copied("db/migrate").size).to eq(shipped)
          expect(copied("db/migrate").first).to start_with("20990101000001_")
        end

        # The gem's own files, installed under such a directory. In a process of
        # its own, because the generator finds them from its own path.
        it "copies every migration when the gem is there" do
          gem_dir = File.join(destination_root, "gem")
          mkdir_p([ File.join(gem_dir, "lib"), File.join(gem_dir, "db") ])
          cp_r(RailsErrorDashboard::Engine.root.join("lib/generators"), File.join(gem_dir, "lib"))
          cp_r(RailsErrorDashboard::Engine.root.join("db/migrate"), File.join(gem_dir, "db"))
          script = <<~RUBY
            require "fileutils"
            require "rails/generators"
            load ARGV[0]
            RailsErrorDashboard::Generators::InstallGenerator.new([], {}, destination_root: ARGV[1]).copy_migrations
          RUBY
          generator = File.join(gem_dir, "lib/generators/rails_error_dashboard/install/install_generator.rb")

          output, status = Open3.capture2e(RbConfig.ruby, "-e", script, generator, destination_root)

          expect(status).to be_success, output
          expect(copied("db/migrate").size).to eq(shipped)
        end
      end
    end
  end

  describe "routes" do
    before do
      run_generator [ "--no-interactive" ]
    end

    it "mounts the engine at /red" do
      routes_content = File.read("#{destination_root}/config/routes.rb")
      expect(routes_content).to include("mount RailsErrorDashboard::Engine => '/red'")
    end

    it "skips route when engine is already mounted at a custom path" do
      # Write a routes file with a custom mount
      File.write("#{destination_root}/config/routes.rb", <<~RUBY)
        Rails.application.routes.draw do
          namespace :admin do
            mount RailsErrorDashboard::Engine => "red"
          end
        end
      RUBY

      run_generator [ "--no-interactive" ]

      routes_content = File.read("#{destination_root}/config/routes.rb")
      # Should NOT add the default route since engine is already mounted
      expect(routes_content).not_to include("mount RailsErrorDashboard::Engine => '/red'")
      # Should preserve the custom mount
      expect(routes_content).to include("namespace :admin")
    end
  end

  # What the installer prints must match what it does.
  # `rails new --minimal` loads neither Active Job nor Action Mailer. The
  # installer turned async logging on there and told the user to run a worker
  # for a config.active_job the app doesn't have (hardening-1-0-rc2/REQ-150).
  describe "in an app that doesn't load Active Job or Action Mailer" do
    let(:initializer) { File.read("#{destination_root}/config/initializers/rails_error_dashboard.rb") }

    # The installer's output and the questions it asked, with the constants
    # hidden while it runs. Every question is answered "y".
    def install_without(*constants, **options)
      output = StringIO.new
      asked = []
      RSpec::Mocks.with_temporary_scope do
        constants.each { |constant| hide_const(constant) }
        allow($stdin).to receive(:tty?).and_return(options[:interactive] != false)
        generator = described_class.new([], options, destination_root: destination_root)
        generator.options = generator.options.merge(force: true)
        allow(generator).to receive(:ask) do |prompt, *|
          asked << prompt
          prompt.include?("(1/2/3)") ? "1" : "y"
        end
        original = $stdout
        $stdout = output
        generator.invoke_all
      ensure
        $stdout = original if original
      end
      [ output.string, asked.join("\n") ]
    end

    [ { interactive: false }, { interactive: false, async_logging: true }, { quick: true }, { interactive: true } ].each do |options|
      it "turns async logging off and asks for no worker, with #{options} (hardening-1-0-rc2/REQ-150)" do
        output, asked = install_without("ActiveJob::Base", "ActionMailer::Base", **options)

        expect(initializer).to match(/^  config\.async_logging = false$/)
        expect(initializer).to include('require "active_job/railtie"')
        expect(output).not_to match(/Run a worker|queue_adapter|✓ Async Logging|async logging ON/)
        expect(output).to include('require "active_job/railtie"')
        expect(asked).not_to match(/Set up notifications|Slack|Email|Enable\? \(Y/)
      end
    end

    it "offers every channel but email without Action Mailer (hardening-1-0-rc2/REQ-150)" do
      output, asked = install_without("ActionMailer::Base", interactive: true)

      expect(asked).to include("Slack?", "Webhooks?")
      expect(asked).not_to include("Email?")
      expect(output).not_to match(/via Slack, email|ERROR_NOTIFICATION_EMAILS/)
      expect(initializer).to match(/^  config\.enable_email_notifications = false$/)
      expect(initializer).to include('require "action_mailer/railtie"')
      expect(initializer).to match(/^  config\.async_logging = true$/)
    end

    it "keeps a channel asked for by flag, and says what it needs (hardening-1-0-rc2/REQ-150)" do
      output, = install_without("ActiveJob::Base", "ActionMailer::Base", interactive: false, slack: true, email: true)

      expect(initializer).to match(/^  config\.enable_slack_notifications = true$/)
      expect(output).to match(/Notifications need Active Job.*require "active_job\/railtie"/)
      expect(output).to match(/Email needs Action Mailer.*require "action_mailer\/railtie"/)
    end

    it "says nothing about either in an app that loads both (hardening-1-0-rc2/REQ-150)" do
      output, asked = install_without(interactive: true)

      expect(output + initializer).not_to match(%r{active_job/railtie|action_mailer/railtie})
      expect(asked).to include("Email?")
      expect(initializer).to match(/^  config\.async_logging = true$/)
    end
  end

  describe "installer messages" do
    def output_with(options)
      allow($stdin).to receive(:tty?).and_return(false)
      generator = described_class.new([], options, destination_root: destination_root)
      generator.options = generator.options.merge(force: true)
      original = $stdout
      $stdout = StringIO.new
      generator.invoke_all
      $stdout.string
    ensure
      $stdout = original
    end

    it "--quick says that it turns breadcrumbs on" do
      output = output_with(quick: true)

      expect(output).not_to include("breadcrumbs OFF")
      expect(output).to include("breadcrumbs ON")
    end

    it "--database=NAME uses that name in the database.yml snippet and the next steps" do
      output = output_with(interactive: false, separate_database: true, database: "errors")

      expect(output).to match(/^\s+errors:$/)
      expect(output).not_to match(/^\s+error_dashboard:$/)
      expect(output).to include("db:create:errors", "db:migrate:errors")
      expect(output).not_to include("db:create:error_dashboard")
    end

    it "the database.yml snippet covers the test environment too" do
      output = output_with(interactive: false, separate_database: true)

      expect(output).to match(/^\s+test:$/)
    end

    it "says only critical errors bypass sampling" do
      output_with(interactive: false, error_sampling: true)
      initializer = File.read("#{destination_root}/config/initializers/rails_error_dashboard.rb")

      expect(initializer).not_to include("Critical and high severity errors are ALWAYS logged")
      expect(initializer).to include("Critical errors are always logged")
    end
  end

  describe "--quick flag" do
    before do
      run_generator [ "--quick" ]
    end

    it "enables async logging" do
      initializer_content = File.read("#{destination_root}/config/initializers/rails_error_dashboard.rb")
      expect(initializer_content).to include("config.async_logging = true")
    end

    it "enables all 7 analytics features" do
      initializer_content = File.read("#{destination_root}/config/initializers/rails_error_dashboard.rb")
      expect(initializer_content).to include("config.enable_baseline_alerts = true")
      expect(initializer_content).to include("config.enable_similar_errors = true")
      expect(initializer_content).to include("config.enable_co_occurring_errors = true")
      expect(initializer_content).to include("config.enable_error_cascades = true")
      expect(initializer_content).to include("config.enable_error_correlation = true")
      expect(initializer_content).to include("config.enable_platform_comparison = true")
      expect(initializer_content).to include("config.enable_occurrence_patterns = true")
    end

    it "disables all notifications" do
      initializer_content = File.read("#{destination_root}/config/initializers/rails_error_dashboard.rb")
      expect(initializer_content).to include("config.enable_slack_notifications = false")
      expect(initializer_content).to include("config.enable_email_notifications = false")
      expect(initializer_content).to include("config.enable_discord_notifications = false")
      expect(initializer_content).to include("config.enable_telegram_notifications = false")
      expect(initializer_content).to include("config.enable_pagerduty_notifications = false")
      expect(initializer_content).to include("config.enable_webhook_notifications = false")
    end

    it "enables breadcrumbs, system health, and error sampling" do
      initializer_content = File.read("#{destination_root}/config/initializers/rails_error_dashboard.rb")
      expect(initializer_content).to include("config.enable_breadcrumbs = true")
      expect(initializer_content).to include("config.enable_system_health = true")
      expect(initializer_content).to include("config.sampling_rate = 0.5")
    end

    it "uses shared database (no separate DB)" do
      initializer_content = File.read("#{destination_root}/config/initializers/rails_error_dashboard.rb")
      expect(initializer_content).to include("config.use_separate_database = false")
    end

    it "creates the initializer without error" do
      initializer_path = "#{destination_root}/config/initializers/rails_error_dashboard.rb"
      expect(File.exist?(initializer_path)).to be true
    end

    it "mounts the route" do
      routes_content = File.read("#{destination_root}/config/routes.rb")
      expect(routes_content).to include("mount RailsErrorDashboard::Engine => '/red'")
    end
  end

  describe "interactive mode simulation" do
    # Note: Interactive mode is difficult to test in RSpec without complex stubbing
    # This tests the logic paths but not actual user interaction

    context "when features are selected interactively" do
      before do
        # Simulate feature selection by setting instance variables directly
        generator_instance = described_class.new([], { interactive: true }, { destination_root: destination_root })
        generator_instance.instance_variable_set(:@selected_features, {
          slack: true,
          async_logging: true,
          baseline_alerts: true
        })
        generator_instance.create_initializer_file
      end

      it "respects the selected features" do
        initializer_content = File.read("#{destination_root}/config/initializers/rails_error_dashboard.rb")

        expect(initializer_content).to include("config.enable_slack_notifications = true")
        expect(initializer_content).to include("config.async_logging = true")
        expect(initializer_content).to include("config.enable_baseline_alerts = true")

        # Unselected features should be disabled
        expect(initializer_content).to include("config.enable_email_notifications = false")
        expect(initializer_content).to include("config.use_separate_database = false")
      end
    end
  end

  describe "template rendering" do
    context "when Slack is enabled" do
      before do
        run_generator [ "--no-interactive", "--slack" ]
      end

      it "renders enabled Slack section with instructions" do
        initializer_content = File.read("#{destination_root}/config/initializers/rails_error_dashboard.rb")

        expect(initializer_content).to include("# Slack Notifications - ENABLED")
        expect(initializer_content).to include("# To disable: Set config.enable_slack_notifications = false")
        expect(initializer_content).not_to include("# To enable: Set config.enable_slack_notifications = true")
      end
    end

    context "when Slack is disabled" do
      before do
        run_generator [ "--no-interactive" ]
      end

      it "renders disabled Slack section with instructions" do
        initializer_content = File.read("#{destination_root}/config/initializers/rails_error_dashboard.rb")

        expect(initializer_content).to include("# Slack Notifications - DISABLED")
        expect(initializer_content).to include("# To enable: Set config.enable_slack_notifications = true")
        expect(initializer_content).not_to include("# To disable: Set config.enable_slack_notifications = false")
      end
    end
  end

  describe "edge cases" do
    it "handles installation without any optional features" do
      expect { run_generator [ "--no-interactive" ] }.not_to raise_error

      initializer_content = File.read("#{destination_root}/config/initializers/rails_error_dashboard.rb")
      expect(initializer_content).to be_present
      expect(initializer_content).to include("RailsErrorDashboard.configure")
    end

    # Loading the initializer runs RailsErrorDashboard.configure, which used to
    # write --slack and --async_logging into the suite's global configuration
    # and never put it back. Any later spec that called validate! on it failed
    # ("slack_webhook_url is required"), depending on the random order. The
    # initializer now configures a throwaway Configuration.
    it "generates an initializer that loads without errors" do
      run_generator [ "--no-interactive", "--slack", "--async_logging" ]
      initializer_path = "#{destination_root}/config/initializers/rails_error_dashboard.rb"
      configuration = RailsErrorDashboard::Configuration.new
      allow(RailsErrorDashboard).to receive(:configuration).and_return(configuration)

      expect { load initializer_path }.not_to raise_error
      expect(configuration.enable_slack_notifications).to be true
      expect(configuration.async_logging).to be true
    end
  end

  describe "database configuration" do
    context "with --database flag" do
      before do
        # Manually set options since Thor doesn't parse --database=error_dashboard format easily
        options = { interactive: false, separate_database: true, database: "error_dashboard" }
        generator = described_class.new([], options, { destination_root: destination_root })
        generator.invoke_all
      end

      it "sets use_separate_database to true" do
        initializer_content = File.read("#{destination_root}/config/initializers/rails_error_dashboard.rb")
        expect(initializer_content).to include("config.use_separate_database = true")
      end

      it "sets the database configuration" do
        initializer_content = File.read("#{destination_root}/config/initializers/rails_error_dashboard.rb")
        expect(initializer_content).to include("config.database = :error_dashboard")
      end
    end

    context "with --separate_database but no --database flag" do
      before do
        run_generator [ "--no-interactive", "--separate_database" ]
      end

      it "enables separate database" do
        initializer_content = File.read("#{destination_root}/config/initializers/rails_error_dashboard.rb")
        expect(initializer_content).to include("config.use_separate_database = true")
      end

      it "defaults database name to error_dashboard" do
        initializer_content = File.read("#{destination_root}/config/initializers/rails_error_dashboard.rb")
        expect(initializer_content).to include("config.database = :error_dashboard")
      end
    end

    context "without separate database" do
      before do
        run_generator [ "--no-interactive" ]
      end

      it "does not set database configuration" do
        initializer_content = File.read("#{destination_root}/config/initializers/rails_error_dashboard.rb")
        expect(initializer_content).to include("config.use_separate_database = false")
        expect(initializer_content).to include("# config.database = :error_dashboard")
      end
    end
  end

  describe "database mode selection" do
    context "separate database mode via CLI flag" do
      before do
        run_generator [ "--no-interactive", "--separate_database" ]
      end

      it "always sets config.database when separate_database is enabled" do
        initializer_content = File.read("#{destination_root}/config/initializers/rails_error_dashboard.rb")
        expect(initializer_content).to include("config.database = :error_dashboard")
        expect(initializer_content).not_to include("# config.database = :error_dashboard  # Uncomment")
      end

      it "includes setup instructions reference" do
        initializer_content = File.read("#{destination_root}/config/initializers/rails_error_dashboard.rb")
        expect(initializer_content).to include("DATABASE_OPTIONS.md")
      end
    end

    context "separate database with custom database name" do
      before do
        options = { interactive: false, separate_database: true, database: "my_errors" }
        generator = described_class.new([], options, { destination_root: destination_root })
        generator.invoke_all
      end

      it "uses the custom database name" do
        initializer_content = File.read("#{destination_root}/config/initializers/rails_error_dashboard.rb")
        expect(initializer_content).to include("config.database = :my_errors")
      end
    end

    context "interactive database mode selection" do
      it "sets separate mode variables when database mode is :separate" do
        generator = described_class.new([], { interactive: true }, { destination_root: destination_root })
        generator.instance_variable_set(:@selected_features, {})
        generator.instance_variable_set(:@database_mode, :separate)
        generator.instance_variable_set(:@database_name, "error_dashboard")
        generator.instance_variable_set(:@application_name, "TestApp")
        generator.create_initializer_file

        initializer_content = File.read("#{destination_root}/config/initializers/rails_error_dashboard.rb")
        expect(initializer_content).to include("config.use_separate_database = true")
        expect(initializer_content).to include("config.database = :error_dashboard")
        expect(initializer_content).not_to include("config.application_name")
      end

      it "sets multi-app mode variables when database mode is :multi_app" do
        generator = described_class.new([], { interactive: true }, { destination_root: destination_root })
        generator.instance_variable_set(:@selected_features, {})
        generator.instance_variable_set(:@database_mode, :multi_app)
        generator.instance_variable_set(:@database_name, "error_dashboard")
        generator.instance_variable_set(:@application_name, "BlogApi")
        generator.create_initializer_file

        initializer_content = File.read("#{destination_root}/config/initializers/rails_error_dashboard.rb")
        expect(initializer_content).to include("config.use_separate_database = true")
        expect(initializer_content).to include("config.database = :error_dashboard")
        expect(initializer_content).to include('config.application_name = "BlogApi"')
        expect(initializer_content).to include("Multi-app mode")
      end

      it "uses same database mode by default" do
        generator = described_class.new([], { interactive: true }, { destination_root: destination_root })
        generator.instance_variable_set(:@selected_features, {})
        generator.instance_variable_set(:@database_mode, :same)
        generator.create_initializer_file

        initializer_content = File.read("#{destination_root}/config/initializers/rails_error_dashboard.rb")
        expect(initializer_content).to include("config.use_separate_database = false")
      end
    end
  end

  describe "breadcrumbs feature" do
    context "with --breadcrumbs flag" do
      before do
        run_generator [ "--no-interactive", "--breadcrumbs" ]
      end

      it "enables breadcrumbs in initializer" do
        initializer_path = "#{destination_root}/config/initializers/rails_error_dashboard.rb"
        initializer_content = File.read(initializer_path)

        expect(initializer_content).to include("config.enable_breadcrumbs = true")
        expect(initializer_content).to include("config.breadcrumb_buffer_size = 40")
      end
    end

    context "without --breadcrumbs flag" do
      before do
        run_generator [ "--no-interactive" ]
      end

      it "disables breadcrumbs in initializer" do
        initializer_path = "#{destination_root}/config/initializers/rails_error_dashboard.rb"
        initializer_content = File.read(initializer_path)

        expect(initializer_content).to include("config.enable_breadcrumbs = false")
      end
    end
  end
end
