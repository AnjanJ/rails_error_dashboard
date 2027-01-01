# frozen_string_literal: true

# Centralized Error Reporting for ALL errors in the application
# Uses Rails 7+ built-in error reporter - single source of truth
#
# This catches errors from:
# - Controllers (Rails reports unhandled request errors through its executor)
# - Background Jobs (via ActiveJob integration)
# - Sidekiq (its own jobs, and Active Job's)
# - Code that calls Rails.error.report or Rails.error.record
# - Rails.error.handle blocks only when given a severity other than :warning:
#   handle reports at :warning by default, and #report skips handled warnings
# - Model callbacks
# - Rake tasks
# - Console
# - Anywhere in the app
#
# Based on Rails 7+ Error Reporting Guide:
# https://guides.rubyonrails.org/error_reporting.html

require "rails_error_dashboard/integrations/sidekiq_job_context"

module RailsErrorDashboard
  class ErrorReporter
    # Set on each exception RED takes, so that a Sidekiq job's error the job
    # reported itself isn't stored again when Sidekiq's signal carries it here.
    # Rails marks what it has reported too, and can't tell: the signal is a new
    # exception, and its mark is also on a warning RED skips.
    TAKEN_IVAR = :@_red_taken

    def report(error, handled:, severity:, context:, source: nil)
      # Skip low-severity warnings
      return if handled && severity == :warning

      # Prevent recursive error capture (issue #114).
      # If LogError.call itself triggers a new error (e.g., Redis down causes
      # perform_later to fail), Rails.error.report fires again for that failure.
      # Without this guard, each cycle double-escapes JSON → exponential payload growth.
      return if Thread.current[:rails_error_dashboard_logging]

      # CRITICAL: Wrap entire process in rescue to ensure failures don't break the app
      begin
        Thread.current[:rails_error_dashboard_logging] = true

        # A failed Sidekiq job arrives as Sidekiq's signal, not as its own
        # error (hardening-1-0-rc2/REQ-190).
        job_error = Integrations::SidekiqJobContext.job_error(error)
        return if job_error.nil?
        return if !job_error.equal?(error) && job_error.instance_variable_defined?(TAKEN_IVAR)

        error = job_error

        # Enrich context with request data from Thread.current when available.
        # Rails internals (ActionDispatch::Executor) report errors with
        # source: "application.action_dispatch" but pass NO request object,
        # resulting in placeholder values ("Rails Application", "{}", etc.).
        # Our middleware stores the Rack env in Thread.current so we can
        # build a proper request here — fixing issue #106.
        if context[:request].nil? && Thread.current[:rails_error_dashboard_request_env]
          env = Thread.current[:rails_error_dashboard_request_env]
          context = context.merge(request: ActionDispatch::Request.new(env))
        end

        # Skip duplicate reports from our own middleware when the subscriber
        # already captured this error with full request context above.
        # Without this, async logging enqueues two jobs for one exception —
        # and non-deterministic job ordering can overwrite good data.
        if source == "rack.middleware" &&
           Thread.current[:rails_error_dashboard_reported_errors]&.include?(error.object_id)
          return
        end

        # Track that we've reported this error (for dedup with middleware)
        if Thread.current[:rails_error_dashboard_request_env]
          Thread.current[:rails_error_dashboard_reported_errors] ||= Set.new
          Thread.current[:rails_error_dashboard_reported_errors].add(error.object_id)
        end

        error.instance_variable_set(TAKEN_IVAR, true) unless error.frozen?

        # Extract context information
        context = Integrations::SidekiqJobContext.add_running_job(context)
        error_context = ValueObjects::ErrorContext.new(context, source)

        # Log to our error dashboard using Command
        Commands::LogError.call(error, error_context.to_h.merge(source: source))
      # ScriptError too (NotImplementedError, LoadError): Rails' own
      # ErrorReporter rescues only StandardError from a subscriber, so anything
      # else would reach the code that reported (hardening-1-0-rc2, REQ-19).
      rescue StandardError, ScriptError => e
        # Don't let error logging cause more errors - fail silently
        # Log failure for debugging but NEVER propagate exception
        # No Context line: the host's context is unfiltered, and its request's
        # inspect carries the URL with its query string (hardening-1-0-rc2,
        # REQ-59). This failure comes before RED has built the context it stores.
        RailsErrorDashboard::Services::CaptureFailureLog.report("ErrorReporter#report", e, error) do
          [
            "ErrorReporter failed: #{e.class} - #{e.message}",
            ("Original error: #{error.class} - #{Commands::LogError.loggable_message(error)}" if error),
            e.backtrace&.first(5)&.join("\n")
          ]
        end
        nil # Explicitly return nil, never raise
      ensure
        Thread.current[:rails_error_dashboard_logging] = nil
      end
    end
  end
end
