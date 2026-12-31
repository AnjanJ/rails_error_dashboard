# frozen_string_literal: true

module RailsErrorDashboard
  module Commands
    # Command: Snooze an error for a given number of hours
    # This is a write operation that sets snoozed_until and optionally creates a comment
    # Returns {success: bool, error: ErrorLog}; a failure also carries
    # reason: :invalid_hours and writes nothing.
    class SnoozeError
      # 30 days. The form offers at most a week; the cap is for anything that
      # does not come from the form. Without one, a negative value "snoozed"
      # into the past and a huge one overflowed the timestamp.
      MAX_SNOOZE_HOURS = 720

      # actor_name is config.dashboard_actor's name for who snoozed it, or nil:
      # the snooze form asks for none. The comment carries it, else "System",
      # never the assignee (hardening-1-0-rc2/REQ-72).
      def self.call(error_id, hours:, reason: nil, actor_name: nil)
        new(error_id, hours, reason, actor_name).call
      end

      def initialize(error_id, hours, reason, actor_name = nil)
        @error_id = error_id
        @hours = hours
        @reason = reason
        @actor_name = actor_name
      end

      def call
        error = ErrorLog.find(@error_id)
        hours = whole_hours(@hours)

        unless hours && (1..MAX_SNOOZE_HOURS).cover?(hours)
          return { success: false, error: error, reason: :invalid_hours }
        end

        # The error first, then the comment: on MySQL the comment's foreign key
        # locks its error in share mode, and two writers that each held that
        # lock deadlocked over the update (hardening-1-0-rc2/REQ-110).
        # requires_new, so that a refused comment undoes the update inside a
        # caller's transaction too.
        ErrorLog.write_transaction(requires_new: true) do
          error.update!(snoozed_until: hours.hours.from_now)

          if @reason.present?
            error.comments.create!(
              author_name: @actor_name || "System",
              body: "Snoozed for #{hours} hours: #{@reason}"
            )
          end
        end

        { success: true, error: error }
      end

      private

      # An Integer, or a String that is one ("24"). Anything else -- a Float, a
      # nested parameter, "abc" -- is nil rather than a guess.
      def whole_hours(value)
        case value
        when Integer then value
        when String then Integer(value.strip, 10, exception: false)
        end
      end
    end
  end
end
