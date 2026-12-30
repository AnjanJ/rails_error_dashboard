# frozen_string_literal: true

require "rails_helper"
require "rake"

# hardening-1-0-rc2/REQ-150. Which settings are off in a host that doesn't load
# Active Job or Action Mailer.
RSpec.describe RailsErrorDashboard::Engine, ".turn_off_unloaded_frameworks" do
  let(:config) { RailsErrorDashboard::Configuration.new }
  let(:lines) { [] }
  let(:logger) { instance_double(Logger).tap { |logger| allow(logger).to receive(:warn) { |line| lines << line } } }
  let(:settings) { (described_class::QUEUE_SETTINGS + described_class::MAILER_SETTINGS).uniq }

  before { settings.each { |setting| config.public_send(:"#{setting}=", true) } }

  # Hidden for the block alone: rspec-rails clears ActionMailer's deliveries
  # when an example ends.
  def without(*constants)
    RSpec::Mocks.with_temporary_scope do
      constants.each { |constant| hide_const(constant) }
      yield
    end
  end

  def turn_off = described_class.turn_off_unloaded_frameworks(config, logger: logger)

  def on = settings.select { |setting| config.public_send(setting) }

  it "changes and says nothing in a host with both" do
    expect { turn_off }.not_to change { on }
    expect(lines).to eq([])
  end

  it "turns off every setting that needs a job, without Active Job" do
    without("ActiveJob::Base") { turn_off }

    expect(on).to eq([ :enable_scheduled_digests ])
    expect(lines).to contain_exactly(a_string_including("Active Job", *described_class::QUEUE_SETTINGS.map(&:to_s)))
  end

  it "covers every channel the dispatcher enqueues for" do
    channels = config.public_methods(false).grep(/\Aenable_\w+_notifications\z/)

    expect(channels.size).to eq(6)
    expect(described_class::QUEUE_SETTINGS).to include(*channels)
  end

  it "turns off only what sends email, without Action Mailer" do
    without("ActionMailer::Base") { turn_off }

    expect(on).to eq(described_class::QUEUE_SETTINGS - [ :enable_email_notifications ])
    expect(lines).to contain_exactly(a_string_including("Action Mailer", "enable_email_notifications, enable_scheduled_digests"))
  end

  it "says nothing when no setting needed what is missing" do
    settings.each { |setting| config.public_send(:"#{setting}=", false) }
    without("ActiveJob::Base", "ActionMailer::Base") { turn_off }

    expect(lines).to eq([])
  end

  it "answers the digest task with what is missing, and enqueues nothing" do
    Rails.application.load_tasks unless Rake::Task.task_defined?("rails_error_dashboard:send_digest")
    task = Rake::Task["rails_error_dashboard:send_digest"]
    task.reenable
    expect(RailsErrorDashboard::ScheduledDigestJob).not_to receive(:perform_later)

    expect { without("ActionMailer::Base") { task.invoke } }.to output(/doesn't load Action Mailer/).to_stdout
  end
end
