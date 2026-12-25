# frozen_string_literal: true

module RailsErrorDashboard
  module Commands
    # Command: Upsert swallowed exception raise/rescue counts into the database.
    #
    # Receives snapshot hashes from SwallowedExceptionTracker and merges them
    # into hourly-bucketed rows. An UPDATE that adds and a plain INSERT, for
    # cross-database compatibility (no raw SQL upsert); see CounterRows.
    #
    # raise_counts keys: "ClassName|path:line"
    # rescue_counts keys: "ClassName|raise_path:line->rescue_path:line"
    class FlushSwallowedExceptions
      # @param application_id [Integer, nil, Symbol] the application these
      #   rows belong to, when the caller has already looked it up; :lookup
      #   finds it here
      def self.call(raise_counts:, rescue_counts:, application_id: :lookup)
        new(raise_counts: raise_counts, rescue_counts: rescue_counts, application_id: application_id).call
      end

      def initialize(raise_counts:, rescue_counts:, application_id: :lookup)
        @raise_counts = raise_counts
        @rescue_counts = rescue_counts
        @application_id = application_id
      end

      def call
        period = Time.current.beginning_of_hour
        app_id = @application_id == :lookup ? self.class.current_application_id : @application_id

        # Keys are scrubbed before they are split: a class name or path with an
        # invalid byte makes split/blank? raise, and the outer rescue would then
        # drop every remaining count in the batch along with it.
        raises = @raise_counts.filter_map do |key, count|
          class_name, location = Services::EncodingSanitizer.scrub(key.to_s).split("|", 2)
          next if class_name.blank? || location.blank?

          [ truncate(class_name, 250), truncate(location, 250), nil, count ]
        end
        rescues = @rescue_counts.filter_map do |key, count|
          class_name, locations = Services::EncodingSanitizer.scrub(key.to_s).split("|", 2)
          next if class_name.blank? || locations.blank?

          raise_loc, rescue_loc = locations.split("->", 2)
          next if raise_loc.blank?

          [ truncate(class_name, 250), truncate(raise_loc, 250), rescue_loc.present? ? truncate(rescue_loc, 250) : nil, count ]
        end
        return if raises.empty? && rescues.empty?

        # One read of this hour's rows for the classes in the snapshot, where
        # every key read its own row (hardening-1-0-rc2/REQ-98).
        rows = CounterRows.new(
          SwallowedException.where(period_hour: period, application_id: app_id,
                                   exception_class: (raises + rescues).map(&:first).uniq),
          key: %i[exception_class raise_location rescue_location]
        )

        raises.each { |entry| upsert(rows, :raise_count, *entry, period, app_id) }
        rescues.each { |entry| upsert(rows, :rescue_count, *entry, period, app_id) }
      rescue => e
        RailsErrorDashboard::Logger.debug(
          "FlushSwallowedExceptions failed: #{e.class} - #{e.message}"
        )
      end

      # The application the tracked rows are filed under, nil when it has no row.
      def self.current_application_id
        # The name capture files errors under, so these rows join that app
        Application.find_by(name: RailsErrorDashboard.resolved_application_name)&.id
      rescue => e
        nil
      end

      private

      # The count is added by the database, to the row's id: read here, added
      # in Ruby and saved, a second flush of the same key landing in between
      # was overwritten, and one that created the row first made this insert
      # fail and its count vanish (hardening-1-0-rc2/REQ-101).
      def upsert(rows, counter, class_name, raise_location, rescue_location, count, period, app_id)
        now = Time.current
        rows.add(
          { exception_class: class_name, raise_location: raise_location, rescue_location: rescue_location,
            period_hour: period, application_id: app_id },
          { counter => count },
          touch: { last_seen_at: now, updated_at: now }
        )
      rescue => e
        RailsErrorDashboard::Logger.debug(
          "FlushSwallowedExceptions.upsert #{counter} failed for #{class_name}: #{e.message}"
        )
      end

      def current_application_id
        self.class.current_application_id
      end

      def truncate(str, max)
        str.to_s.truncate(max, omission: "")
      end
    end
  end
end
