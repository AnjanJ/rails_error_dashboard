# frozen_string_literal: true

require "rails_helper"
require "open3"
require "json"
require "tmpdir"

# hardening-1-0-rc2/REQ-150. RED boots in an app made with `rails new
# --minimal`, which loads neither Active Job nor Action Mailer, in every
# environment, and works there without a queue.
#
# Before: production raised `uninitialized constant
# RailsErrorDashboard::ActiveJob` while eager loading app/jobs. Development
# booted, and there the retention job and the dashboard's batch delete raised
# or failed the same way, and every capture logged a failed enqueue.
RSpec.describe "A host without Active Job" do
  HOST_WITHOUT_ACTIVE_JOB_PROBE = File.expand_path("../fixtures/host_without_active_job_probe.rb", __dir__)

  RED_INITIALIZER = <<~RUBY
    RailsErrorDashboard.configure do |config|
      config.dashboard_username = "probe"
      config.dashboard_password = "probe-password-1"
      config.application_name = "probe"
      config.async_logging = true
      config.retention_days = 90
      config.enable_slack_notifications = true
      config.slack_webhook_url = "http://127.0.0.1:9/slack"
      config.enable_email_notifications = true
      config.notification_email_recipients = [ "ops@example.com" ]
      config.enable_issue_tracking = true
      config.issue_tracker_token = "probe"
      config.git_repository_url = "https://github.com/probe/probe"
      config.issue_tracker_api_url = "http://127.0.0.1:9"
    end
  RUBY

  # Outside this repository: `rails new` refuses to run inside a Rails app.
  def run!(env, *command)
    env = { "BUNDLE_GEMFILE" => Bundler.default_gemfile.to_s }.merge(env)
    output, status = Bundler.with_original_env do
      Open3.capture2e(env, RbConfig.ruby, "-S", "bundle", "exec", *command, chdir: @root)
    end
    raise "#{command.first(3).join(' ')} failed:\n#{output.lines.grep_v(/^\s+from /).last(25).join}" unless status.success?

    output
  end

  # The app as the tested Rails generates it, run with this repository's bundle.
  # Bundler.require would load that bundle's development gems, so the app
  # requires RED alone, as a Gemfile that lists only RED would.
  def make_app(dir)
    run!({ "DATABASE_URL" => nil }, "rails", "_#{Rails.version}_", "new", dir, "--minimal", "--skip-asset-pipeline",
         "--skip-bundle", "--skip-git", "--database=sqlite3", "--quiet")
    edit(dir) { |source| source.sub("Bundler.require(*Rails.groups)", 'require "rails_error_dashboard"') }
    File.write(File.join(dir, "config/initializers/rails_error_dashboard.rb"), RED_INITIALIZER)
  end

  def edit(dir)
    path = File.join(dir, "config/application.rb")
    source = File.read(path)
    changed = yield(source)
    raise "config/application.rb is not as expected:\n#{source}" if changed == source

    File.write(path, changed)
  end

  def boot(dir, environment)
    env = { "RAILS_ENV" => environment, "DATABASE_URL" => "sqlite3::memory:", "SECRET_KEY_BASE" => "probe" * 10,
            "RAILS_LOG_TO_STDOUT" => nil }
    FileUtils.rm_f(File.join(dir, "log/#{environment}.log"))
    # rails new's production logs to STDOUT; the probe reads the log file.
    File.write(File.join(dir, "config/initializers/log_file.rb"), <<~'RUBY')
      Rails.logger = ActiveSupport::Logger.new(Rails.root.join("log/#{Rails.env}.log"))
    RUBY
    JSON.parse(run!(env, "ruby", HOST_WITHOUT_ACTIVE_JOB_PROBE, dir).lines.last)
  end

  before(:all) do
    @root = Dir.mktmpdir("red-minimal-host")
    minimal = File.join(@root, "minimal_host")
    make_app(minimal)
    @reports = %w[production development].index_with { |environment| boot(minimal, environment) }

    # The same app with Active Job and still no Action Mailer.
    edit(minimal) { |source| source.sub('# require "active_job/railtie"', 'require "active_job/railtie"') }
    @with_active_job = boot(minimal, "production")
  end

  after(:all) { FileUtils.remove_entry(@root) if @root }

  %w[production development].each do |environment|
    context "in #{environment}" do
      let(:report) { @reports.fetch(environment) }

      it "boots, with the app's own frameworks and no others" do
        expect(report).to include(
          "environment" => environment, "eager_load" => environment == "production",
          "active_job" => false, "action_mailer" => false, "job_parent" => "RailsErrorDashboard::JobWithoutQueue"
        )
      end

      it "stores a capture where it happens, whatever async_logging said" do
        expect(report).to include("capture" => 1)
        expect(report["queue_check"]).to eq("status" => "ok", "async_logging" => false, "adapter" => "none")
      end

      it "runs the work RED does in jobs: retention, batch delete, the storm flush" do
        expect(report).to include("retention" => 0, "batch_delete" => true, "storm_flush" => 5)
      end

      it "turns off what would call another service from a request" do
        expect(report["settings"]).to eq(
          "async_logging" => false, "enable_slack_notifications" => false, "enable_email_notifications" => false,
          "enable_issue_tracking" => true
        )
      end

      it "says so in one line for each framework, and logs nothing else" do
        expect(report["log"]).to contain_exactly(
          a_string_including("doesn't load Active Job", "async_logging", "enable_slack_notifications",
                             "enable_issue_tracking's automatic issue updates", 'require "active_job/railtie"'),
          a_string_including("doesn't load Action Mailer", "enable_email_notifications", 'require "action_mailer/railtie"')
        )
      end
    end
  end

  it "boots in production with Active Job and no Action Mailer, and turns off only email" do
    expect(@with_active_job).to include("active_job" => true, "action_mailer" => false, "job_parent" => "ActiveJob::Base")
    expect(@with_active_job["settings"]).to include(
      "async_logging" => true, "enable_slack_notifications" => true, "enable_email_notifications" => false
    )
    expect(@with_active_job["log"].grep(/doesn't load/)).to contain_exactly(a_string_including("Action Mailer", "enable_email_notifications"))
  end
end
