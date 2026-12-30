# frozen_string_literal: true

module RailsErrorDashboard
  # One row per storm-protection episode (per process). Powers the dashboard
  # banner and the storm history page. Counts are exact, not extrapolated.
  # Inherits ErrorLogsRecord so separate-database routing applies.
  class StormEvent < ErrorLogsRecord
    self.table_name = "rails_error_dashboard_storm_events"

    scope :active, -> { where(ended_at: nil) }
    scope :recent_first, -> { order(started_at: :desc) }
    scope :ended_within, ->(duration) { where.not(ended_at: nil).where(ended_at: duration.ago..) }

    # The active episode that started last, locked until the transaction ends.
    # Asked by id, each in turn: one can end while this waits for it, and on MySQL
    # a locking read by any other column also locks the gap a new episode goes in,
    # where two flushes that both found none would deadlock.
    # @return [StormEvent, nil]
    def self.lock_active
      active.recent_first.order(id: :desc).pluck(:id).each do |id|
        event = active.lock.find_by(id: id)
        return event if event
      end
      nil
    end

    def active?
      ended_at.nil?
    end

    def duration_seconds
      return nil unless ended_at

      (ended_at - started_at).round
    end

    # @return [Array<Hash>] top fingerprints by count, [] when absent/corrupt
    def top_fingerprints_list
      return [] if top_fingerprints.blank?

      parsed = JSON.parse(top_fingerprints)
      parsed.is_a?(Array) ? parsed : []
    rescue JSON::ParserError
      []
    end
  end
end
