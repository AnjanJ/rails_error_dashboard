# frozen_string_literal: true

module RailsErrorDashboard
  # Receives webhooks from GitHub/GitLab/Codeberg/Linear for two-way issue sync.
  #
  # When an issue is closed/reopened on the platform, the corresponding
  # error in the dashboard is resolved/reopened to match.
  #
  # Security: HMAC signature verification for each provider.
  # - GitHub:   X-Hub-Signature-256 (HMAC-SHA256)
  # - GitLab:   X-Gitlab-Token (shared secret)
  # - Codeberg: X-Gitea-Signature (HMAC-SHA256)
  # - Linear:   Linear-Signature (HMAC-SHA256), and a signed webhookTimestamp
  #             within a minute of now
  class WebhooksController < ActionController::Base
    skip_before_action :verify_authenticity_token

    PROVIDERS = %w[github gitlab codeberg linear].freeze

    # Linear's documented tolerance for webhookTimestamp, in milliseconds.
    LINEAR_TIMESTAMP_TOLERANCE_MS = 60_000

    # Answering a webhook is RED's own work: no breadcrumbs, as on the dashboard,
    # whose controller this one doesn't inherit from (hardening-1-0-rc2/REQ-121)
    around_action { |_controller, action| Services::BreadcrumbCollector.without_trail(&action) }

    before_action :verify_webhook_enabled
    # Before the signature check: an unknown provider is a wrong URL, and a 401
    # would send the sender looking at a secret that is fine
    before_action :verify_provider
    before_action :verify_signature

    def receive
      provider = params[:provider]
      payload = parse_payload

      return head :ok unless payload

      case provider
      when "github"
        handle_github(payload)
      when "gitlab"
        handle_gitlab(payload)
      when "codeberg"
        handle_codeberg(payload)
      when "linear"
        handle_linear(payload)
      end

      head :ok
    rescue => e
      Rails.logger.error("[RailsErrorDashboard] Webhook error: #{e.class}: #{e.message}")
      head :ok # Always return 200 to prevent webhook retries on our errors
    end

    private

    def verify_webhook_enabled
      config = RailsErrorDashboard.configuration
      unless config.enable_issue_tracking && config.issue_webhook_secret.present?
        head :not_found
      end
    end

    def verify_provider
      head :not_found unless PROVIDERS.include?(params[:provider])
    end

    def verify_signature
      provider = params[:provider]
      # Present: verify_webhook_enabled answers 404 without it
      secret = RailsErrorDashboard.configuration.issue_webhook_secret

      body = request.body.read
      request.body.rewind

      verified = case provider
      when "github"
        verify_github_signature(body, secret)
      when "gitlab"
        verify_gitlab_token(secret)
      when "codeberg"
        verify_codeberg_signature(body, secret)
      when "linear"
        verify_linear_signature(body, secret)
      else
        false
      end

      head :unauthorized unless verified
    end

    def verify_github_signature(body, secret)
      signature = request.headers["X-Hub-Signature-256"]
      return false unless signature

      expected = "sha256=" + OpenSSL::HMAC.hexdigest("SHA256", secret, body)
      ActiveSupport::SecurityUtils.secure_compare(expected, signature)
    end

    def verify_gitlab_token(secret)
      token = request.headers["X-Gitlab-Token"]
      return false unless token

      ActiveSupport::SecurityUtils.secure_compare(secret, token)
    end

    def verify_codeberg_signature(body, secret)
      signature = request.headers["X-Gitea-Signature"]
      return false unless signature

      expected = OpenSSL::HMAC.hexdigest("SHA256", secret, body)
      ActiveSupport::SecurityUtils.secure_compare(expected, signature)
    end

    def verify_linear_signature(body, secret)
      signature = request.headers["Linear-Signature"]
      return false unless signature

      expected = OpenSSL::HMAC.hexdigest("SHA256", secret, body)
      return false unless ActiveSupport::SecurityUtils.secure_compare(expected, signature)

      fresh_linear_delivery?(body)
    end

    # Linear puts webhookTimestamp (UNIX milliseconds) in the signed body and
    # recommends rejecting a delivery more than a minute from the receiver's
    # clock. Read only after the signature matches, so the timestamp is one
    # Linear signed; a missing or non-numeric one is rejected.
    def fresh_linear_delivery?(body)
      payload = JSON.parse(body)
      timestamp = payload["webhookTimestamp"] if payload.is_a?(Hash)
      return false unless timestamp.is_a?(Numeric)

      ((Time.current.to_f * 1000) - timestamp).abs <= LINEAR_TIMESTAMP_TOLERANCE_MS
    rescue JSON::ParserError
      false
    end

    def parse_payload
      JSON.parse(request.body.read)
    rescue JSON::ParserError
      nil
    ensure
      request.body.rewind
    end

    # GitHub: issues webhook fires with action: opened/closed/reopened
    def handle_github(payload)
      return unless payload["action"].in?(%w[closed reopened])

      issue_number = payload.dig("issue", "number")
      return unless issue_number

      error = find_error_by_issue(issue_number, "github", repo_from_payload("github", payload))
      return unless error

      case payload["action"]
      when "closed"
        resolve_error(error, "Closed on GitHub by #{payload.dig("sender", "login")}")
      when "reopened"
        reopen_error(error)
      end
    end

    # GitLab: issue webhook fires with object_attributes.action
    def handle_gitlab(payload)
      action = payload.dig("object_attributes", "action")
      return unless action.in?(%w[close reopen])

      issue_iid = payload.dig("object_attributes", "iid")
      return unless issue_iid

      error = find_error_by_issue(issue_iid, "gitlab", repo_from_payload("gitlab", payload))
      return unless error

      case action
      when "close"
        resolve_error(error, "Closed on GitLab by #{payload.dig("user", "username")}")
      when "reopen"
        reopen_error(error)
      end
    end

    # Codeberg/Gitea/Forgejo: issue webhook fires with action
    def handle_codeberg(payload)
      return unless payload["action"].in?(%w[closed reopened])

      issue_number = payload.dig("issue", "number")
      return unless issue_number

      error = find_error_by_issue(issue_number, "codeberg", repo_from_payload("codeberg", payload))
      return unless error

      case payload["action"]
      when "closed"
        resolve_error(error, "Closed on Codeberg by #{payload.dig("sender", "login")}")
      when "reopened"
        reopen_error(error)
      end
    end

    # Linear: Issue webhook fires with action create/update/remove. State changes
    # arrive as updates with the old stateId in updatedFrom. Linear has no
    # open/closed binary — completed/canceled state types map to resolved.
    def handle_linear(payload)
      return unless payload["type"] == "Issue" && payload["action"] == "update"
      return unless payload["updatedFrom"]&.key?("stateId")

      issue_number = payload.dig("data", "number")
      return unless issue_number

      error = find_error_by_issue(issue_number, "linear", repo_from_payload("linear", payload))
      return unless error

      state_type = payload.dig("data", "state", "type")
      if state_type.in?(%w[completed canceled])
        resolve_error(error, "Completed on Linear by #{payload.dig("actor", "name")}")
      elsif state_type.in?(%w[triage backlog unstarted started])
        reopen_error(error)
      end
    end

    # The repository (or Linear team) this payload is about.
    #
    # Every provider already sends it and RED already parses the rest of the
    # payload around it; it was simply never read. Linear has no repository --
    # issue numbers are scoped to a team, which is exactly why it needs this
    # most -- so the team key is taken from the issue identifier ("ENG-123")
    # or the team object.
    def repo_from_payload(provider, payload)
      case provider
      when "github", "codeberg"
        payload.dig("repository", "full_name")
      when "gitlab"
        payload.dig("project", "path_with_namespace") ||
          payload.dig("object_attributes", "project", "path_with_namespace")
      when "linear"
        key = payload.dig("data", "team", "key")
        key ||= payload.dig("data", "identifier").to_s[/\A([A-Za-z][A-Za-z0-9]*)-\d+\z/, 1]
        key&.upcase
      end
    end

    # Match the FULL issue identity: provider, number and repository.
    #
    # A validly signed webhook from one repository used to resolve an error
    # linked to a different repository that happened to share an issue number.
    # That is not a signature bypass -- the request is genuine -- but it acts
    # on the wrong error, which matters for shared databases, several linked
    # repositories, a repository rename, and Linear's team-scoped numbering.
    #
    # A row that DOES record a repository is never matched by a different one.
    #
    # Rows linked before the repository was recorded have NULL there, and
    # cannot simply be adopted by whoever asks first -- that would leave the
    # original defect intact for exactly the rows most likely to be affected.
    # Their stored issue URL is corroborating evidence: it names the repository
    # the link was made against. If it disagrees with the payload, this webhook
    # is about a different issue that merely shares a number.
    #
    # Only a legacy row whose URL cannot be parsed at all (an unrecognised
    # forge) falls back to matching on provider + number, as before -- there is
    # no evidence either way there, and dropping the event would break a
    # working link.
    def find_error_by_issue(issue_number, provider, repo = nil)
      scope = ErrorLog.where(
        external_issue_number: issue_number,
        external_issue_provider: provider
      )
      return scope.first unless ErrorLog.column_names.include?("external_issue_repo")

      return scope.first if repo.blank?

      exact = scope.where(external_issue_repo: repo).first
      return exact if exact

      legacy = scope.where(external_issue_repo: nil).find { |error|
        url_repo = repo_from_issue_url(provider, error.external_issue_url)
        url_repo.nil? || url_repo.casecmp?(repo.to_s)
      }
      # The identity is now established, so the row is precise from here on.
      ErrorLog.write_transaction(single_statement: true) do
        legacy&.update_columns(external_issue_repo: repo)
      end
      legacy
    end

    # The repository a stored issue URL was linked against, using the same
    # patterns LinkExistingIssue parses links with -- one definition, so the
    # two can never disagree about what a URL means.
    #
    # nil when the URL is absent or from an unrecognised forge.
    def repo_from_issue_url(provider, url)
      return nil if url.blank?

      pattern = Commands::LinkExistingIssue::PROVIDER_PATTERNS[provider.to_s.to_sym]
      return nil unless pattern

      match = url.match(pattern)
      return nil unless match

      provider.to_s == "linear" ? match[1].upcase : match[1]
    end

    def resolve_error(error, message)
      return if error.resolved?

      # Verified: the request is signed by the issue tracker.
      Commands::ResolveError.call(
        error.id,
        resolved_by_name: "Webhook",
        resolved_by_verified: true,
        resolution_comment: message
      )
    end

    def reopen_error(error)
      return unless error.resolved?

      ErrorLog.write_transaction do
        error.update!(
          resolved: false,
          resolved_at: nil,
          status: "new",
          reopened_at: Time.current
        )
      end
      # Someone reopened the issue on the forge: a user action, so the cached
      # stat cards are invalidated now rather than at their TTL.
      Services::AnalyticsCacheManager.clear
    rescue ActiveRecord::RecordNotUnique
      # An unresolved error already holds this one's group identity: pre-0.12
      # duplicates (REQ-79). It stays resolved; the open one collects the
      # occurrences.
      open = Queries::UnresolvedTwin.call(error.reload)
      holder = open ? "error ##{open.id} is" : "another error is"
      Rails.logger.warn("[RailsErrorDashboard] Webhook left error ##{error.id} resolved: #{holder} already open for its group")
    end
  end
end
