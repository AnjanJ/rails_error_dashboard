# frozen_string_literal: true

module RailsErrorDashboard
  module Commands
    # Command: Update the status of an error with optional comment
    # This is a write operation that validates transitions and updates status
    # Returns {success: bool, error: ErrorLog}; a failure also carries
    # reason: :unknown_status or :invalid_transition so the caller can say which.
    #
    # actor_name is who acted, from config.dashboard_actor (nil when it gives
    # none: the status form asks for no name). A move to "resolved" records it
    # as ResolveError does, and the comment carries it, else "System". Never
    # the assignee, who need not be who acted (hardening-1-0-rc2/REQ-72).
    class UpdateErrorStatus
      def self.call(error_id, status:, comment: nil, actor_name: nil, actor_verified: false)
        new(error_id, status, comment, actor_name, actor_verified).call
      end

      def initialize(error_id, status, comment, actor_name = nil, actor_verified = false)
        @error_id = error_id
        @status = status
        @comment = comment
        @actor_name = actor_name
        @actor_verified = actor_verified
      end

      def call
        error = ErrorLog.find(@error_id)

        # A nested param arrives as a Hash-like object, never a known status.
        unless @status.is_a?(String) && ErrorLog::STATUSES.include?(@status)
          return { success: false, error: error, reason: :unknown_status }
        end

        unless error.can_transition_to?(@status)
          return { success: false, error: error, reason: :invalid_transition }
        end

        begin
          # A savepoint: on PostgreSQL the refusal below would otherwise abort
          # a transaction around this command.
          ErrorLog.write_transaction(requires_new: true) do
            error.update!(status_attributes(error))

            # Add comment about status change
            if @comment.present?
              error.comments.create!(
                author_name: @actor_name || "System",
                body: "Status changed to #{@status}: #{@comment}"
              )
            end
          end
        rescue ActiveRecord::RecordNotUnique
          # Moving a resolved error to "new" reopens it, and an unresolved one
          # already holds its group identity (REQ-79). Nothing changes, the
          # comment included.
          error.reload
          return { success: false, error: error, reason: :open_duplicate, open_error: Queries::UnresolvedTwin.call(error) }
        end

        # The stat cards are cached; a user action must show up at once.
        Services::AnalyticsCacheManager.clear

        # Moving to "resolved" through the dropdown is a resolution like any
        # other: the linked issue closes and subscribers hear about it.
        if @status == "resolved"
          PluginRegistry.dispatch(:on_error_resolved, error)
          Services::ResolutionCallbacks.call(error, resolved_by: @actor_name)
        end

        { success: true, error: error }
      end

      private

      # One write, so the three columns can never disagree. resolved_at is what
      # MTTR is computed from: leaving it nil (as this command used to) dropped
      # every error resolved through the status workflow from the MTTR figures,
      # and leaving it set on a reopened error kept a stale resolution time.
      # Only "resolved" sets the flag -- wont_fix stays resolved: false.
      def status_attributes(error)
        attrs = { status: @status }

        if @status == "resolved"
          attrs[:resolved] = true
          attrs[:resolved_at] = Time.current
          # Who resolved it, as ResolveError records it: no name, unverified,
          # without dashboard_actor, so an earlier resolution's name goes.
          attrs[:resolved_by_name] = @actor_name
          attrs[:resolved_by_verified] = @actor_verified == true if ErrorLog.column_names.include?("resolved_by_verified")
        elsif error.status == "resolved" || error.resolved?
          attrs[:resolved] = false
          attrs[:resolved_at] = nil
        end

        attrs
      end
    end
  end
end
