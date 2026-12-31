# frozen_string_literal: true

module RailsErrorDashboard
  module Subscribers
    # Hooks into the error lifecycle to trigger issue tracker jobs.
    #
    # Called from the engine initializer via direct integration with
    # the LogError and ResolveError commands' callback mechanisms.
    #
    # All work is done via background jobs — never blocks the capture path.
    class IssueTrackerSubscriber
      class << self
        # Called when a new error is first logged
        def on_error_logged(error_log)
          return unless should_auto_create?(error_log)

          # Always-on rate cap (default 5 per 10 min): a storm of NEW distinct
          # fingerprints must not open hundreds of issues. Checked LAST so a
          # token is only consumed when we were actually about to create.
          unless Services::StormProtection::Gate.issue_creation_allowed?
            RailsErrorDashboard::Logger.warn(
              "Auto-issue creation rate limit reached — " \
              "skipping issue for ErrorLog ##{error_log.id} (#{error_log.error_type})"
            )
            return
          end

          dashboard_url = Services::NotificationHelpers.dashboard_url(error_log)
          CreateIssueJob.perform_later(error_log.id, dashboard_url: dashboard_url)
        rescue => e
          nil
        end

        # Called when a resolved error recurs (auto-reopened)
        def on_error_reopened(error_log)
          return unless error_log.external_issue_url.present?
          return unless RailsErrorDashboard.configuration.enable_issue_tracking
          ReopenLinkedIssueJob.perform_later(error_log.id)
        rescue => e
          nil
        end

        # Called when an existing error occurs again
        def on_error_recurred(error_log)
          return unless error_log.external_issue_url.present?
          return unless RailsErrorDashboard.configuration.enable_issue_tracking
          AddIssueRecurrenceCommentJob.perform_later(error_log.id)
        rescue => e
          nil
        end

        # Called when an error is resolved in the dashboard
        def on_error_resolved(error_log)
          return unless error_log.external_issue_url.present?
          return unless RailsErrorDashboard.configuration.enable_issue_tracking
          CloseLinkedIssueJob.perform_later(error_log.id)
        rescue => e
          nil
        end

        private

        def should_auto_create?(error_log)
          config = RailsErrorDashboard.configuration
          return false unless config.enable_issue_tracking
          return false if error_log.external_issue_url.present?

          # Check if another error record with the same hash already has a linked
          # issue. The 24-hour dedup window in FindOrIncrementError can create new
          # ErrorLog records for the same logical error — we must not create
          # duplicate GitHub/GitLab issues for them (issue #114 screenshot).
          #
          # A group created by a capture that also carried a v1 hash looks
          # under it too: its error's rc.1 group may already have an issue
          # that no lookup matches any more (REQ-62).
          hashes = [ error_log.error_hash, error_log.try(:error_hash_v1) ].compact.uniq
          existing = ErrorLog
            .where(error_hash: hashes, application_id: error_log.application_id)
            .where.not(external_issue_url: [ nil, "" ])
            .where.not(id: error_log.id)
            .order(created_at: :desc)
            .first

          if existing
            # Link this record to the existing issue instead of creating a new one
            link = {
              external_issue_url: existing.external_issue_url,
              external_issue_number: existing.external_issue_number,
              external_issue_provider: existing.external_issue_provider
            }
            # The repository is half the issue's identity. Without it
            # IssueTrackerClient.for_error falls back to the CONFIGURED repo,
            # and every later comment/close/reopen for this row would hit
            # whatever issue has that number there. Same column guard as
            # LinkExistingIssue.
            if ErrorLog.column_names.include?("external_issue_repo")
              link[:external_issue_repo] = existing.external_issue_repo
            end
            ErrorLog.write_transaction(single_statement: true) do
              error_log.update_columns(link)
            end
            return false
          end

          # First occurrence — always auto-create
          return true if error_log.occurrence_count == 1

          # Severity threshold check
          severity = error_log.severity&.to_sym
          if config.issue_tracker_auto_create_severities&.include?(severity)
            return true
          end

          false
        end
      end
    end
  end
end
