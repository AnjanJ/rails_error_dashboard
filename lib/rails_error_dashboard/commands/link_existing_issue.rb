# frozen_string_literal: true

module RailsErrorDashboard
  module Commands
    # Command: Link an existing issue URL to an error record
    #
    # Parses the URL to extract provider, owner/repo, and issue number.
    # No API call needed — just stores the relationship.
    #
    # @example
    #   result = LinkExistingIssue.call(error_id, issue_url: "https://github.com/user/repo/issues/42")
    #   result[:success] # => true
    class LinkExistingIssue
      include RailsErrorDashboard::Translation

      PROVIDER_PATTERNS = {
        github: %r{github\.com/([^/]+/[^/]+)/issues/(\d+)}i,
        gitlab: %r{gitlab\.com/([^/]+/[^/]+)/-/issues/(\d+)}i,
        codeberg: %r{codeberg\.org/([^/]+/[^/]+)/issues/(\d+)}i,
        # https://linear.app/<workspace>/issue/ENG-123/<slug> — capture team key + number
        linear: %r{linear\.app/[^/]+/issue/([A-Za-z][A-Za-z0-9]*)-(\d+)}i
      }.freeze

      def self.call(error_id, issue_url:)
        new(error_id, issue_url: issue_url).call
      end

      def initialize(error_id, issue_url:)
        @error_id = error_id
        @issue_url = issue_url.to_s.strip
      end

      def call
        return { success: false, error: red_t("red.commands.issue.url_required") } if @issue_url.blank?
        return { success: false, error: red_t("red.commands.issue.url_invalid") } unless Services::UrlSafety.http_url?(@issue_url)

        error = ErrorLog.find(@error_id)
        parsed = parse_issue_url(@issue_url)
        refusal = too_large(parsed)
        return { success: false, error: refusal } if refusal

        attrs = {
          external_issue_url: @issue_url,
          external_issue_number: parsed[:number],
          external_issue_provider: parsed[:provider]&.to_s
        }
        # The repository is half the issue's identity: issue 42 in acme/api and
        # issue 42 in acme/web are different issues. It was parsed here and
        # thrown away, so a webhook from either repository resolved whichever
        # error happened to match on provider + number alone.
        if ErrorLog.column_names.include?("external_issue_repo")
          attrs[:external_issue_repo] = normalize_repo(parsed[:provider], parsed[:repo])
        end

        ErrorLog.write_transaction { error.update!(attrs) }

        { success: true, issue_url: @issue_url, provider: parsed[:provider] }
      rescue ActiveRecord::RecordNotFound
        { success: false, error: red_t("red.commands.error_not_found", id: @error_id) }
      rescue => e
        { success: false, error: "#{e.class}: #{e.message}" }
      end

      private

      # Why the link's number or repository doesn't fit its column, or nil. The
      # URL's own length is no guard: PostgreSQL and SQLite store one of any
      # length, and a number of 11 digits is past a 4-byte column
      # (hardening-1-0-rc2/REQ-141). Refused, not left out: without its
      # repository, a link is taken for one to the configured repository.
      def too_large(parsed)
        type = ErrorLog.type_for_attribute("external_issue_number")
        unless type.serializable?(parsed[:number])
          largest = [ 63, 31 ].map { |bits| 2**bits - 1 }.find { |number| type.serializable?(number) }
          return red_t("red.commands.issue.number_too_large", limit: largest)
        end

        limit = ErrorLog.columns_hash["external_issue_repo"]&.limit
        red_t("red.commands.issue.repo_too_long", limit: red_number(limit)) if limit && parsed[:repo].to_s.length > limit
      end

      # Linear has no repository -- `repo` is the team key, and Linear renders
      # it upper-case ("ENG-123"), so it is stored upper-case to match what a
      # webhook reports. Git forge paths are case-sensitive and kept verbatim.
      def normalize_repo(provider, repo)
        return nil if repo.blank?

        provider.to_s == "linear" ? repo.to_s.upcase : repo.to_s
      end

      def parse_issue_url(url)
        PROVIDER_PATTERNS.each do |provider, pattern|
          match = url.match(pattern)
          if match
            return { provider: provider, repo: match[1], number: match[2].to_i }
          end
        end

        # Unknown provider — store URL without parsed details
        # Try to extract issue number from common /issues/N pattern
        number_match = url.match(%r{/issues/(\d+)}i)
        { provider: nil, repo: nil, number: number_match&.[](1)&.to_i }
      end
    end
  end
end
