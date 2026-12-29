# frozen_string_literal: true

module RailsErrorDashboard
  module Commands
    # Command: Upsert buffered Rack::Attack event counts into the database.
    #
    # Receives a snapshot hash from RackAttackTracker and merges it into
    # hourly-bucketed rows. An UPDATE that adds and a plain INSERT, for
    # cross-database compatibility (no raw SQL upsert); see CounterRows.
    #
    # counts keys: "rule\x1Fmatch_type\x1Fdiscriminator\x1Fpath\x1Fhttp_method\x1Fuser_agent"
    #
    # http_method and user_agent are carried on the key but are NOT part of the
    # row's identity — see upsert_event.
    class FlushRackAttackEvents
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

        period = Time.current.beginning_of_hour
        app_id = @application_id == :lookup ? self.class.current_application_id : @application_id

        # Path and user agent are attacker-supplied, so invalid bytes are the
        # expected case here. Scrub the whole key before it is split.
        events = @counts.filter_map do |key, count|
          parts = Services::RackAttackTracker.parse_key(Services::EncodingSanitizer.scrub(key.to_s))
          next if parts[0].blank? || parts[1].blank?

          [ *parts, count ]
        end
        return if events.empty?

        # One read of this hour's rows for the rules in the snapshot, where
        # every key read its own row (hardening-1-0-rc2/REQ-98).
        rows = CounterRows.new(
          RackAttackEvent.where(period_hour: period, application_id: app_id, rule: events.map(&:first).uniq),
          key: %i[rule match_type discriminator path]
        )

        events.each do |rule, match_type, discriminator, path, http_method, user_agent, count|
          upsert_event(
            rows,
            rule: rule,
            match_type: match_type,
            discriminator: discriminator,
            path: path,
            http_method: http_method,
            user_agent: user_agent,
            period: period,
            app_id: app_id,
            count: count
          )
        end
      rescue => e
        RailsErrorDashboard::Logger.debug(
          "FlushRackAttackEvents failed: #{e.class} - #{e.message}"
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
      def upsert_event(rows, rule:, match_type:, discriminator:, path:, http_method:, user_agent:,
                       period:, app_id:, count:)
        now = Time.current
        rows.add(
          # nil and "" must map to the same row — the unique index treats them as
          # distinct in some adapters, so normalize blanks to nil consistently.
          { rule: rule, match_type: match_type, discriminator: discriminator.presence, path: path.presence,
            period_hour: period, application_id: app_id },
          { event_count: count },
          touch: { last_seen_at: now, updated_at: now },
          # http_method and user_agent are deliberately NOT part of the upsert key
          # (the unique index is already at 2736 of MySQL's 3072 bytes), so they
          # are first-write-wins attributes of the bucket rather than identity.
          fill: { http_method: http_method.presence, user_agent: user_agent.presence }
        )
      rescue => e
        RailsErrorDashboard::Logger.debug(
          "FlushRackAttackEvents.upsert_event failed for #{rule}: #{e.message}"
        )
      end

      def current_application_id
        self.class.current_application_id
      end
    end
  end
end
