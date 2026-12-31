# frozen_string_literal: true

module RailsErrorDashboard
  module Services
    # Reads a time as the database returned it, for the values ActiveRecord does
    # not type itself: a select_all column, or a MIN or MAX under an alias.
    #
    # PostgreSQL and MySQL return a Time. SQLite returns the stored text,
    # "2026-11-02 02:00:00", which is UTC but does not say so: Time.zone.parse
    # reads it as the host's local time and moves it by the zone's offset
    # (hardening-1-0-rc2/REQ-120).
    #
    # ActiveRecord's own cast reads the text in the zone it stores times in, so
    # these values mean what the same column means on a record.
    class StoredTime
      # @param value [String, Time, nil]
      # @return [ActiveSupport::TimeWithZone, Time, nil] the instant in the
      #   host's zone; nil for nil and for text that is no time
      def self.read(value)
        ActiveRecord::Type::DateTime.new.cast(value)&.in_time_zone
      end
    end
  end
end
