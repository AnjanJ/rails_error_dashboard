# frozen_string_literal: true

module RailsErrorDashboard
  # Tracks cascade patterns where one error causes another
  #
  # A cascade pattern represents a causal relationship between errors:
  # Parent Error → Child Error
  #
  # For example: DatabaseConnectionError → NoMethodError
  # When a database connection fails, subsequent code may try to call
  # methods on nil objects, causing NoMethodError.
  #
  # @attr parent_error_id [Integer] The error that happens first (potential cause)
  # @attr child_error_id [Integer] The error that happens after (potential effect)
  # @attr parent_occurrences [Integer] The parent's occurrences detection has judged
  # @attr frequency [Integer] How many of them the child followed
  # @attr avg_delay_seconds [Float] Average time between parent and the first child after it
  # @attr cascade_probability [Float] frequency / parent_occurrences (0.0-1.0)
  # @attr last_detected_at [DateTime] When a run last found the child following
  # @attr counted_until [DateTime] How far detection has counted this pattern;
  #   nil for one that 1.0.0-rc.2 or earlier wrote, whose figures mean something else
  class CascadePattern < ErrorLogsRecord
    self.table_name = "rails_error_dashboard_cascade_patterns"

    belongs_to :parent_error, class_name: "RailsErrorDashboard::ErrorLog"
    belongs_to :child_error, class_name: "RailsErrorDashboard::ErrorLog"

    validates :parent_error_id, presence: true
    validates :child_error_id, presence: true
    validates :frequency, presence: true, numericality: { greater_than: 0 }
    validate :parent_and_child_must_be_different

    scope :high_confidence, -> { where("cascade_probability >= ?", Services::CascadeDetector::MIN_CASCADE_PROBABILITY) }
    scope :frequent, ->(min_frequency = 3) { where("frequency >= ?", min_frequency) }
    scope :counted, -> { where.not(counted_until: nil) }
    scope :recent, -> { order(last_detected_at: :desc) }
    scope :by_parent, ->(error_id) { where(parent_error_id: error_id) }
    scope :by_child, ->(error_id) { where(child_error_id: error_id) }

    # False on a host that has updated the gem and not run its migrations yet.
    # Detection and the error page leave the patterns alone until it has.
    def self.counts_parents?
      (%w[parent_occurrences counted_until] - column_names).empty?
    end

    # Check if this is a strong cascade pattern
    def strong_cascade?
      cascade_probability.present? &&
        cascade_probability >= Services::CascadeDetector::MIN_CASCADE_PROBABILITY &&
        frequency >= Services::CascadeDetector::MIN_CASCADE_FREQUENCY
    end

    private

    def parent_and_child_must_be_different
      if parent_error_id == child_error_id
        errors.add(:child_error_id, "cannot be the same as parent error")
      end
    end
  end
end
