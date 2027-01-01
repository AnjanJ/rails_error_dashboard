# frozen_string_literal: true

# Pre-release test: a real Sidekiq process (phase R). Nothing that enqueues a
# job of RED's own is on, except the capture itself when RED_ASYNC is true, so
# every job in Redis is one of the phase's.
RailsErrorDashboard.configure do |config|
  config.dashboard_username = "chaos_test_admin"
  config.dashboard_password = "chaos_test_secret_42"

  config.enable_middleware = true
  config.enable_error_subscriber = true
  config.enable_storm_protection = false

  # Off for the shutdown checks: a capture enqueued while Sidekiq stops stays
  # in Redis, and the phase would read "stores nothing" from a capture that
  # was only waiting. The phase's second Sidekiq runs with it on.
  config.async_logging = ENV["RED_ASYNC"] == "true"

  config.enable_internal_logging = true
  config.log_level = :warn
end
