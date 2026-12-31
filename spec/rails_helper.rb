# frozen_string_literal: true

require 'spec_helper'

# Build the test schema. Two sources, chosen with RED_TEST_SCHEMA:
#
#   schema      (default on SQLite) load spec/dummy/db/schema.rb — fast, and
#               the file is written for SQLite
#   migrations  (default on every other adapter) run the gem's OWN migrations
#               from db/migrate, which is what a host installs; the CI
#               PostgreSQL/MySQL rows use this so adapter-specific DDL (key
#               limits, FK types, partial and GIN indexes) is exercised
#
# bin/check-schema-parity keeps the two in step.
require_relative "support/test_schema"
RailsErrorDashboard::TestSchema.build!

RSpec.configure do |config|
  # Enable transactional fixtures
  config.use_transactional_fixtures = true
  config.infer_spec_type_from_file_location!
  config.filter_rails_from_backtrace!

  # Clear cache before each test to prevent stale associations
  config.before(:each) do
    Rails.cache.clear
  end

  # Storm protection holds per-process state (breaker, buckets, counters).
  # Reset before each example so storm-spec state never leaks into
  # unrelated specs (config-pollution discipline).
  #
  # The config flag is also forced off here because the gem default is ON
  # and `RailsErrorDashboard.reset_configuration!` (used by many specs)
  # restores gem defaults, not dummy-initializer values — without this,
  # any spec that resets configuration re-enables storms for the rest of
  # the suite. Storm specs opt back in via their own (later-running) hooks.
  config.before(:each) do
    RailsErrorDashboard::Services::StormProtection::Gate.reset!
    RailsErrorDashboard.configuration.enable_storm_protection = false

    # The new-error burst cap counts per PROCESS, and the suite is one
    # process: without this the eleventh first-occurrence notification inside
    # any 60 s of wall time is suppressed, in whichever example it lands.
    RailsErrorDashboard::Services::NotificationThrottler.clear!

    # Likewise per process: which errors sampling has already admitted once.
    RailsErrorDashboard::Services::ExceptionFilter.reset_seen!

    # Likewise per process: which capture-failure lines were written in the
    # last minute (hardening-1-0-rc2, REQ-54).
    RailsErrorDashboard::Services::CaptureFailureLog.reset!

    # Likewise per process: which columns a live update's row has
    # (hardening-1-0-rc2/REQ-163).
    RailsErrorDashboard::Services::ErrorBroadcaster.forget_columns
    # Likewise per process: whether live updates pause after a failed publish
    # (hardening-1-0-rc2/REQ-169).
    RailsErrorDashboard::Services::ErrorBroadcaster.resume_publishing
    # Likewise per process: whether the pubsub was out of reach in the last
    # minute, as an example of that leaves it.
    RailsErrorDashboard::Services::ErrorBroadcaster.instance_variable_set(:@broadcast_unavailable_until, nil)
    # Likewise per process: the engines loaded from outside Rails.root, and which
    # directories are in one (hardening-1-0-rc2/REQ-175). An app remembers them
    # once it has booted, and no app boots again; an example can.
    RailsErrorDashboard::Services::BacktraceProcessor.instance_variable_set(:@engine_directories, nil)
    RailsErrorDashboard::Services::BacktraceProcessor.instance_variable_set(:@engine_prefixes, {})

    # async_logging is forced off for the same reason, and it is the more
    # dangerous leak of the two: when it escapes, LogError enqueues
    # AsyncErrorLoggingJob instead of writing a row, so any example asserting
    # `change(ErrorLog, :count).by(1)` fails with "changed by 0" — a confusing
    # symptom that looks like broken capture rather than config pollution.
    #
    # Many specs set it via `RailsErrorDashboard.configure` and rely on an
    # `after` hook to clean up; an example that errors before its hook runs
    # (or a hook-ordering quirk) leaks it to every later example in the
    # process. The dummy initializer sets it false, but
    # `reset_configuration!` restores GEM defaults, not dummy values — so
    # this hook is the only thing that guarantees a clean slate.
    # Specs that need async opt back in via their own (later-running) hooks.
    #
    # Seen as a seed-dependent failure of log_error_storm_spec.rb:141
    # ("still captures when the gate itself breaks") on seed 45658.
    RailsErrorDashboard.configuration.async_logging = false
  end

  # ActiveJob test adapter
  config.include ActiveJob::TestHelper
  config.before(:each) do
    clear_enqueued_jobs
    clear_performed_jobs
  end

  # ActionMailer configuration
  config.before(:each) do
    ActionMailer::Base.deliveries.clear
    ActionMailer::Base.delivery_method = :test
  end
end
