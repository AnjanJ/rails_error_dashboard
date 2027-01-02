# frozen_string_literal: true

module RailsErrorDashboard
  # Finds error cascades (A reliably followed by B) in recent occurrences and
  # upserts them as CascadePattern rows, which the error page's Cascades card
  # reads.
  #
  # Nothing in the gem schedules this: run it from the host's scheduler like
  # the other periodic jobs (docs/PRODUCTION.md). Before this job existed the
  # docs said cascades were detected "hourly" by a background job that no
  # code path ever ran, so the card stayed empty on every install.
  #
  # Run it hourly and leave the lookback at 24 hours. Each pattern records how
  # far it is counted, so nothing is counted twice, and the long lookback finds
  # pairs too rare to be seen three times in an hour and covers a run that was
  # late or missed.
  class CascadeDetectionJob < ApplicationJob
    queue_as :default

    # @param lookback_hours [Integer] the window of occurrences to scan
    def perform(lookback_hours: 24)
      return { detected: 0, updated: 0, skipped: "enable_error_cascades is off" } unless RailsErrorDashboard.configuration.enable_error_cascades

      result = Services::CascadeDetector.call(lookback_hours: lookback_hours.to_i.clamp(1, 24 * 30))
      # A skipped run has logged why.
      return result if result[:skipped]

      RailsErrorDashboard::Logger.notice("Cascade detection: #{result[:detected]} detected, #{result[:updated]} updated", level: :info)
      result
    rescue => e
      RailsErrorDashboard::Logger.error("CascadeDetectionJob failed: #{e.class}: #{e.message}")
      raise
    end
  end
end
