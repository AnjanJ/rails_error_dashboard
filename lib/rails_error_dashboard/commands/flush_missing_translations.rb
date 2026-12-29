# frozen_string_literal: true

module RailsErrorDashboard
  module Commands
    # Command: upsert a snapshot of buffered missing-translation counts.
    #
    # Receives { "locale\x1Fkey" => [count, source] } from
    # MissingTranslationTracker and adds each count to its (locale, key,
    # application) row, creating the row on first sight. An UPDATE that adds
    # and a plain INSERT rather than a raw upsert, for cross-database
    # compatibility; a concurrent first insert of the same key adds to the row
    # that won (Commands::CounterRows).
    #
    # Runs off the request path (executor to_complete, at_exit). Never raises:
    # a failed row is logged at debug and the rest of the snapshot still lands.
    class FlushMissingTranslations
      # @param application_id [Integer, nil, Symbol] the application these
      #   rows belong to, when the caller has already looked it up (a flush of
      #   every thread's buffer looks it up once); :lookup finds it here
      def self.call(counts:, application_id: :lookup)
        new(counts: counts, application_id: application_id).call
      end

      def initialize(counts:, application_id: :lookup)
        @counts = counts || {}
        @application_id = application_id
      end

      def call
        return if @counts.empty?
        return unless MissingTranslation.table_exists?

        now = Time.current
        app_id = @application_id == :lookup ? self.class.current_application_id : @application_id

        # A key can be built from user input, so invalid bytes are possible.
        entries = @counts.filter_map do |buffer_key, (count, source)|
          locale, translation_key = Services::MissingTranslationTracker.parse_key(
            Services::EncodingSanitizer.scrub(buffer_key.to_s)
          )
          next if locale.blank? || translation_key.blank? || count.to_i <= 0

          [ locale, translation_key, count.to_i, Services::EncodingSanitizer.scrub(source.to_s).presence ]
        end
        return if entries.empty?

        # One read for the whole snapshot, where every key read its own row.
        rows = CounterRows.new(
          MissingTranslation.where(application_id: app_id, locale: entries.map(&:first).uniq,
                                   translation_key: entries.map { |entry| entry[1] }.uniq),
          key: %i[locale translation_key]
        )
        entries.each { |locale, translation_key, count, source| upsert(rows, locale, translation_key, count, source, app_id, now) }
      rescue => e
        RailsErrorDashboard::Logger.debug(
          "FlushMissingTranslations failed: #{e.class} - #{e.message}"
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

      # Insert on first sight; otherwise an atomic SQL increment. A
      # read-modify-write (load miss_count, add, save) would lose increments
      # when two threads flush the same hot key at once, and with per-thread
      # buffers flushing every few seconds that is the common case, not a race
      # worth ignoring.
      #
      # The source is first-write-wins: the first call site seen is the one
      # worth showing, and overwriting it on every flush would make the column
      # flicker between callers of the same key. Filled in only while blank.
      def upsert(rows, locale, translation_key, count, source, app_id, now)
        rows.add(
          { locale: locale, translation_key: translation_key, application_id: app_id },
          { miss_count: count },
          touch: { last_seen_at: now }, fill: { source: source }, create: { first_seen_at: now }
        )
      rescue => e
        RailsErrorDashboard::Logger.debug(
          "FlushMissingTranslations.upsert failed for #{locale}.#{translation_key}: #{e.class} - #{e.message}"
        )
      end

      def current_application_id
        self.class.current_application_id
      end
    end
  end
end
