# frozen_string_literal: true

# Run by spec/integration/host_without_active_job_spec.rb, inside an app that
# spec made with `rails new --minimal`: boots it, does what RED does with jobs,
# and prints what happened as JSON on the last line.
#
#   RAILS_ENV=production ruby host_without_active_job_probe.rb <the app's directory>
require File.join(ARGV.fetch(0), "config/environment")
require "json"

ActiveRecord::Migration.verbose = false
load File.expand_path("../dummy/db/schema.rb", __dir__)

red = RailsErrorDashboard
# What `attempt` returns, or the exception it raised, as text.
attempt = lambda do |&work|
  work.call
rescue Exception => e # rubocop:disable Lint/RescueException -- a NameError is what this looks for
  "#{e.class}: #{e.message}"
end
raised = lambda do |message|
  raise ArgumentError, message
rescue ArgumentError => e
  e
end
events = ->(message) { red::ErrorLog.where(message: message).sum(:occurrence_count) }
seed = lambda do |name, seen|
  red::ErrorLog.create!(application: red::Application.find_or_create_by!(name: "probe"), error_type: "ProbeError", message: name,
                        occurred_at: seen, last_seen_at: seen, error_hash: name)
end

report = {
  "environment" => Rails.env,
  "eager_load" => Rails.application.config.eager_load,
  "active_job" => defined?(ActiveJob::Base).present?,
  "action_mailer" => defined?(ActionMailer::Base).present?,
  "job_parent" => attempt.call { red::ApplicationJob.superclass.name },
  "settings" => %i[async_logging enable_slack_notifications enable_email_notifications enable_issue_tracking]
    .to_h { |name| [ name, red.configuration.public_send(name) ] }
}

report["capture"] = attempt.call do
  Rails.error.report(raised.call("a reported error"), handled: false)
  events.call("a reported error")
end

seed.call("expired", 200.days.ago)
report["retention"] = attempt.call do
  red::RetentionCleanupJob.perform_later
  red::ErrorLog.where(message: "expired").count
end

chosen = seed.call("chosen", Time.current)
report["batch_delete"] = attempt.call { red::Commands::BatchDeleteErrors.call([ chosen.id ])[:success] }

report["storm_flush"] = attempt.call do
  gate = red::Services::StormProtection::Gate
  red.configuration.storm_fingerprint_full_per_minute = 1
  red.configuration.storm_occurrence_sample_keep_every = 1_000
  red.configuration.storm_flush_interval_seconds = 0
  5.times { red::Commands::LogError.call(raised.call("a repeated error"), {}) }
  gate.flush_if_due!
  events.call("a repeated error")
end

report["queue_check"] = attempt.call { red::Queries::HealthStatus.call[:checks][:queue].slice(:status, :async_logging, :adapter) }
report["log"] = File.readlines(Rails.root.join("log/#{Rails.env}.log")).grep(/\[RailsErrorDashboard\]/).map(&:chomp)

puts JSON.generate(report)
