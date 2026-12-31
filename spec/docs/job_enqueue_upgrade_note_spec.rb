# frozen_string_literal: true

require "rails_helper"

# hardening-1-0-rc2/REQ-164. From 1.0.0-rc.3 RED's jobs no longer wait for the
# host's commit on Rails 7.2 (REQ-145), which an upgrading host can notice only
# with isolate_capture_writes off. jekyll_copies_spec keeps the site's copy equal.
RSpec.describe "What the upgrade notes say about RED's jobs on Rails 7.2" do
  note = RailsErrorDashboard::Engine.root.join("docs/UPGRADING.md").read[
    /^- \*\*On Rails 7\.2, RED's own jobs reach the queue at once\*\*.*?(?=^- |^#|\z)/m
  ].to_s.squish

  it "says what changed, from which release, and that the host's jobs keep their setting (hardening-1-0-rc2/REQ-164)" do
    expect(note).to include("(from 1.0.0-rc.3)", "as on 8.0 and 8.1", "`enqueue_after_transaction_commit`")
    expect(note).to include("Your own jobs keep your setting")

    setting = RailsErrorDashboard::ApplicationJob.enqueue_after_transaction_commit
    expect(setting).to eq(ActiveJob.version < Gem::Version.new("8.0") ? :never : false)
  end

  it "says what that means with isolate_capture_writes off, and that it is on by default (hardening-1-0-rc2/REQ-164)" do
    expect(RailsErrorDashboard::Configuration.new.isolate_capture_writes).to be(true)
    expect(note).to include("With `isolate_capture_writes` on, the default, there is nothing to do")
    expect(note).to include("With `config.isolate_capture_writes = false`")
    expect(note).to include("can run before your transaction commits the error's row")
    expect(note).to include("finds no error, sends nothing and isn't tried again")
  end

  it "is right that a notification job without its error's row sends nothing and isn't tried again (hardening-1-0-rc2/REQ-164)" do
    RailsErrorDashboard.configure do |config|
      config.slack_webhook_url = "https://hooks.slack.test/x"
      config.discord_webhook_url = "https://discord.test/x"
      config.webhook_urls = [ "https://receiver.test/x" ]
      config.pagerduty_integration_key = "key"
      config.telegram_bot_token = "1:token"
      config.telegram_chat_id = "1"
      config.notification_email_recipients = [ "ops@example.test" ]
    end
    request = stub_request(:any, /.*/)
    jobs = %w[Slack Discord Webhook Pagerduty Telegram Email].map { |name| "RailsErrorDashboard::#{name}ErrorNotificationJob".constantize }

    ActiveJob::Base.queue_adapter.enqueued_jobs.clear
    expect { jobs.each { |job| job.perform_now(0, "en", Time.current) } }
      .not_to change { ActionMailer::Base.deliveries.size }

    expect(request).not_to have_been_requested
    expect(ActiveJob::Base.queue_adapter.enqueued_jobs).to be_empty
  end

  { false => 1, true => 0 }.each do |isolate, queued|
    it "is right that #{queued} notification jobs are queued before the commit with isolate_capture_writes #{isolate} (hardening-1-0-rc2/REQ-164)" do
      RailsErrorDashboard.configure do |config|
        config.isolate_capture_writes = isolate
        config.async_logging = false
        config.enable_slack_notifications = true
        config.slack_webhook_url = "https://hooks.slack.test/x"
      end
      queue = -> { ActiveJob::Base.queue_adapter.enqueued_jobs.count { |job| job["job_class"].end_with?("SlackErrorNotificationJob") } }

      ActiveRecord::Base.transaction(requires_new: true) do
        RailsErrorDashboard::Commands::LogError.call(StandardError.new("inside"), {})
        expect(queue.call).to eq(queued)
      end
      expect(queue.call).to eq(1)
    end
  end
end
