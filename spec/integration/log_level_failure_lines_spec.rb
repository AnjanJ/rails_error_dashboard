# frozen_string_literal: true

require "rails_helper"
require "open3"
require "rbconfig"

# Every failure RED logs is written with the default settings, and not at
# log_level :silent, which promises nothing is (hardening-1-0-rc2/REQ-210).
RSpec.describe "The line a failure logs, by log_level" do
  let(:config) { RailsErrorDashboard.configuration }
  let(:log) { StringIO.new }

  around do |example|
    saved = Rails.logger
    Rails.logger = ActiveSupport::Logger.new(log)
    Rails.logger.formatter = ->(severity, _time, _program, message) { "#{severity} #{message}\n" }
    example.run
  ensure
    Rails.logger = saved
  end

  after { RailsErrorDashboard.reset_configuration! }

  # RED's own lines: the swapped logger gets Active Job's and the host's too.
  def red_lines
    log.string.lines(chomp: true).grep(/\[RailsErrorDashboard\]/)
  end

  def expect_error_line_unless_silent(line)
    expect(config).to have_attributes(log_level: :error, enable_internal_logging: false)
    yield
    expect(red_lines.grep(line).size).to eq(1), "no line like #{line.inspect} in:\n#{log.string}"
    expect(red_lines).to all(start_with("ERROR [RailsErrorDashboard] "))

    log.truncate(0)
    log.rewind
    config.log_level = :silent
    yield
    expect(red_lines).to eq([])
  end

  describe "in a job" do
    it "is at error level when cascade detection fails, and absent at :silent (hardening-1-0-rc2/REQ-210)" do
      config.enable_error_cascades = true
      allow(RailsErrorDashboard::Services::CascadeDetector).to receive(:call).and_raise("no table")

      expect_error_line_unless_silent(/CascadeDetectionJob failed: RuntimeError: no table/) do
        expect { RailsErrorDashboard::CascadeDetectionJob.new.perform }.to raise_error("no table")
      end
    end

    it "is at error level when the circuit breaker drops an issue, and absent at :silent (hardening-1-0-rc2/REQ-210)" do
      job = RailsErrorDashboard::CreateIssueJob
      job.class_variable_set(:@@recent_failures, Array.new(job::CIRCUIT_BREAKER_THRESHOLD) { Time.current })

      expect_error_line_unless_silent(/CreateIssueJob circuit breaker open/) { job.new.perform(1) }
    ensure
      job.class_variable_set(:@@recent_failures, [])
    end

    it "leaves a success to enable_internal_logging (hardening-1-0-rc2/REQ-210)" do
      allow(RailsErrorDashboard::Services::BaselineCalculator).to receive(:calculate_all_baselines).and_return({ calculated: 3 })

      RailsErrorDashboard::BaselineCalculationJob.new.perform
      expect(red_lines).to eq([])

      config.enable_internal_logging = true
      config.log_level = :info
      RailsErrorDashboard::BaselineCalculationJob.new.perform
      expect(red_lines).to eq([ "INFO [RailsErrorDashboard] Baselines recalculated: 3" ])
    end
  end

  describe "in a delivery" do
    let(:error_log) { create(:error_log) }

    it "is at error level when Slack refuses a message, and absent at :silent (hardening-1-0-rc2/REQ-210)" do
      config.slack_webhook_url = "https://hooks.slack.com/services/refused"
      stub_request(:post, config.slack_webhook_url).to_return(status: 404, body: "no_service")

      expect_error_line_unless_silent(/Slack notification failed: 404 - no_service/) do
        RailsErrorDashboard::SlackErrorNotificationJob.new.perform(error_log.id)
      end
    end

    it "is at error level when a webhook's receiver refuses a body, and absent at :silent (hardening-1-0-rc2/REQ-210)" do
      config.webhook_urls = [ "https://example.com/gone" ]
      stub_request(:post, "https://example.com/gone").to_return(status: 410)

      expect_error_line_unless_silent(%r{Webhook failed for https://example.com/gone: 410}) do
        RailsErrorDashboard::WebhookErrorNotificationJob.new.perform(error_log.id)
      end
    end
  end

  describe "in a command" do
    {
      "mute" => RailsErrorDashboard::Commands::BatchMuteErrors,
      "unmute" => RailsErrorDashboard::Commands::BatchUnmuteErrors,
      "resolve" => RailsErrorDashboard::Commands::BatchResolveErrors
    }.each do |verb, command|
      it "is at error level when a batch can't #{verb} a row, and absent at :silent (hardening-1-0-rc2/REQ-210)" do
        error_log = create(:error_log)
        allow_any_instance_of(RailsErrorDashboard::ErrorLog).to receive(:update!).and_raise("disk full")

        expect_error_line_unless_silent(/Failed to #{verb} error #{error_log.id}: RuntimeError: disk full/) do
          command.call([ error_log.id ])
        end
      end
    end
  end

  describe "in a query" do
    it "is at error level when a summary can't read, and absent at :silent (hardening-1-0-rc2/REQ-210)" do
      allow(RailsErrorDashboard::ErrorLog).to receive(:where).and_raise("no such column")

      expect_error_line_unless_silent(/JobHealthSummary query failed: RuntimeError: no such column/) do
        RailsErrorDashboard::Queries::JobHealthSummary.call(7)
      end
    end
  end

  describe "in a service" do
    it "is at error level when a service fails, and absent at :silent (hardening-1-0-rc2/REQ-210)" do
      inspector = RailsErrorDashboard::Services::DatabaseHealthInspector
      allow(inspector).to receive(:new).and_raise("no connection")

      expect_error_line_unless_silent(/DatabaseHealthInspector failed: RuntimeError: no connection/) { inspector.call }
    end

    it "is at error level when live updates stop for a while, and absent at :silent (hardening-1-0-rc2/REQ-210)" do
      broadcaster = RailsErrorDashboard::Services::ErrorBroadcaster

      expect_error_line_unless_silent(/Live updates pause for \d+ s: a publish failed/) do
        broadcaster.resume_publishing
        broadcaster.send(:pause_publishing, "a publish failed: IOError")
      end
    ensure
      broadcaster.resume_publishing
    end

    it "is at error level when Solid Queue won't run RED's jobs, and absent at :silent (hardening-1-0-rc2/REQ-210)" do
      check = RailsErrorDashboard::Services::SolidQueueConfigCheck
      allow(check).to receive(:current_problems).and_return([ "test: no dispatcher" ])

      expect_error_line_unless_silent(/Solid Queue won't run RED's jobs in test: no dispatcher/) { check.log_current_problems }
    end

    it "is at error level when a locale file can't be read, and absent at :silent (hardening-1-0-rc2/REQ-210)" do
      expect_error_line_unless_silent(/Skipped unreadable locale file de.yml: RuntimeError - bad YAML/) do
        RailsErrorDashboard::I18nStore.send(:warn_unloadable_locale, "de.yml", RuntimeError.new("bad YAML"))
      end
    end
  end

  describe "at boot" do
    # What the dummy app logs while it boots in a process of its own, with these
    # lines of Ruby run after its initializers.
    def boot_lines(settings, level:, env: {})
      script = <<~'RUBY'
        ENV["RAILS_ENV"] = "test"
        settings, level = ARGV
        require File.expand_path("spec/dummy/config/application", Dir.pwd)
        Rails.application.config.logger = ActiveSupport::Logger.new($stdout).tap do |logger|
          logger.formatter = ->(severity, _time, _program, message) { "#{severity} #{message}\n" }
        end
        Rails.application.config.after_initialize { puts "booted" }
        Rails.application.initializer("log_level_spec", after: :load_config_initializers, before: "rails_error_dashboard.validate_config") do
          RailsErrorDashboard.configuration.log_level = level.to_sym
          eval(settings)
        end
        begin
          Rails.application.initialize!
        rescue RailsErrorDashboard::ConfigurationError
          puts "booted"
        end
      RUBY
      output, status = Open3.capture2e(env, RbConfig.ruby, "-e", script, settings, level, chdir: RailsErrorDashboard::Engine.root.to_s)
      expect(status).to be_success, output
      expect(output).to include("booted")
      output.lines(chomp: true).grep(/\[RailsErrorDashboard\]/)
    end

    {
      "a separate database that isn't configured" => [
        "RailsErrorDashboard.configuration.use_separate_database = true; RailsErrorDashboard.configuration.database = :nowhere",
        {}, /\AERROR \[RailsErrorDashboard\] Separate database 'nowhere' is not configured/
      ],
      "a setting that stops the boot" => [
        "RailsErrorDashboard.configuration.sampling_rate = 7", {}, /\AERROR \[RailsErrorDashboard\] .*configuration is invalid/
      ],
      "a build environment" => [
        "", { "SECRET_KEY_BASE_DUMMY" => "1" }, /\AWARN \[RailsErrorDashboard\] Build environment detected/
      ]
    }.each do |what, (settings, env, line)|
      it "says so about #{what}, and nothing at :silent (hardening-1-0-rc2/REQ-210)" do
        written = boot_lines(settings, level: "error", env: env)
        expect(written.grep(line).size).to eq(1), "#{line.inspect} in #{written}"
        expect(boot_lines(settings, level: "silent", env: env)).to eq([])
      end
    end
  end

  describe "in the dashboard", type: :request do
    before { config.authenticate_with = -> { true } }

    it "is at error level when a page fails, and absent at :silent (hardening-1-0-rc2/REQ-210)" do
      allow_any_instance_of(RailsErrorDashboard::ErrorsController).to receive(:index).and_raise("broken page")

      expect_error_line_unless_silent(/Dashboard controller error: RuntimeError - broken page/) do
        get "/error_dashboard/errors"
        expect(response).to have_http_status(:internal_server_error)
      end
    end

    it "is at error level when the language can't be saved, and absent at :silent (hardening-1-0-rc2/REQ-210)" do
      allow_any_instance_of(RailsErrorDashboard::LocalesController).to receive(:verify_authenticity_token)
      allow(RailsErrorDashboard::I18nStore).to receive(:available?).and_call_original
      allow(RailsErrorDashboard::I18nStore).to receive(:available?).with("de").and_raise("no session")

      expect_error_line_unless_silent(/Locale selection failed: RuntimeError - no session/) do
        post "/error_dashboard/locale", params: { locale: "de" }
        expect(response).to have_http_status(:redirect)
      end
    end

    it "is at error level when a helper can't read a user agent, and absent at :silent (hardening-1-0-rc2/REQ-210)" do
      helpers = Class.new { include RailsErrorDashboard::UserAgentHelper }.new
      allow(Browser).to receive(:new).and_raise("bad user agent")

      expect_error_line_unless_silent(/Failed to parse user agent: bad user agent/) { helpers.parse_user_agent("Mozilla") }
    end
  end
end
