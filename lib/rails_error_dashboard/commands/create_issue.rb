# frozen_string_literal: true

module RailsErrorDashboard
  module Commands
    # Command: Create an issue on the configured issue tracker (GitHub/GitLab/Codeberg/Linear)
    #
    # Creates the issue via the provider API, then stores the issue URL, number,
    # and provider on the error record for linking.
    #
    # @example
    #   result = CreateIssue.call(error_id, dashboard_url: "https://app.com/error_dashboard/errors/42")
    #   result[:success]   # => true
    #   result[:code]      # => :created
    #   result[:issue_url] # => "https://github.com/user/repo/issues/42"
    #
    # result[:code] is one of :created, :already_linked, :not_configured,
    # :not_found or :failed. Decide by it, not by result[:error]: that is
    # translated (hardening-1-0-rc2, REQ-35).
    class CreateIssue
      include RailsErrorDashboard::Translation

      def self.call(error_id, dashboard_url: nil)
        new(error_id, dashboard_url: dashboard_url).call
      end

      def initialize(error_id, dashboard_url: nil)
        @error_id = error_id
        @dashboard_url = dashboard_url
      end

      def call
        error = ErrorLog.find(@error_id)

        # Don't create duplicate issues
        if error.external_issue_url.present?
          return { success: false, code: :already_linked, error: red_t("red.commands.issue.already_linked", url: error.external_issue_url) }
        end

        client = Services::IssueTrackerClient.from_config
        return { success: false, code: :not_configured, error: red_t("red.commands.issue.not_configured") } unless client

        config = RailsErrorDashboard.configuration
        title = "[#{error.error_type}] #{error.message.to_s.truncate(100)}"
        body = Services::IssueBodyFormatter.call(error, dashboard_url: @dashboard_url)
        labels = config.issue_tracker_labels || []

        result = client.create_issue(title: title, body: body, labels: labels)

        if result[:success]
          attrs = {
            external_issue_url: result[:url],
            external_issue_number: result[:number],
            external_issue_provider: config.effective_issue_tracker_provider.to_s
          }
          # Record WHICH repository (or Linear team) this issue was opened in,
          # so a later webhook, comment or close targets that one rather than
          # whatever the global configuration happens to say at the time.
          if ErrorLog.column_names.include?("external_issue_repo")
            attrs[:external_issue_repo] = config.effective_issue_tracker_repo
          end

          ErrorLog.write_transaction { error.update!(attrs) }
          { success: true, code: :created, issue_url: result[:url], issue_number: result[:number] }
        else
          { success: false, code: :failed, error: result[:error] }
        end
      rescue ActiveRecord::RecordNotFound
        { success: false, code: :not_found, error: red_t("red.commands.error_not_found", id: @error_id) }
      rescue => e
        { success: false, code: :failed, error: "#{e.class}: #{e.message}" }
      end
    end
  end
end
