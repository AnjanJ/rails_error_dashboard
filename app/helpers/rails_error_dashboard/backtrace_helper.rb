# frozen_string_literal: true

module RailsErrorDashboard
  module BacktraceHelper
    # These helpers translate, so they depend on red_t explicitly rather
    # than on the controller happening to mix every engine helper into
    # one view context.
    include I18nHelper

    # The brand name for a repository link's tooltip, from the URL's host.
    # A substring test on the whole URL called every non-GitHub, non-GitLab
    # host "Bitbucket", Codeberg included, and a path containing "github"
    # mislabelled any host.
    def repository_host_label(url)
      host = URI.parse(url.to_s).host.to_s.downcase
      case host
      when /github/    then "GitHub"
      when /gitlab/    then "GitLab"
      when /bitbucket/ then "Bitbucket"
      when /codeberg/  then "Codeberg"
      when /gitea/     then "Gitea"
      when /forgejo/   then "Forgejo"
      else host.presence || "Repository"
      end
    rescue URI::InvalidURIError
      "Repository"
    end

    # The error-info fragment renders the source viewer, blame, repository
    # links and the coverage overlay, none of which come from the error row
    # the fragment is keyed on. These three helpers put the rest of the key's
    # inputs in: the configuration those parts depend on, the source cache
    # TTL as the fragment's lifetime, and no caching at all while coverage is
    # active, because that overlay is live data.
    def source_view_cache_key
      config = RailsErrorDashboard.configuration
      # The gem version too, for the same reason as read_source_code's key
      parts = [
        RailsErrorDashboard::VERSION,
        config.enable_source_code_integration, config.enable_git_blame, config.only_show_app_code_source,
        config.git_repository_url, config.git_branch_strategy
      ]
      Digest::SHA1.hexdigest(parts.map(&:to_s).join("|"))[0, 12]
    rescue StandardError
      "nocfg"
    end

    def source_view_cacheable?
      !(defined?(Services::CoverageTracker) && Services::CoverageTracker.active?)
    rescue StandardError
      true
    end

    def source_view_cache_options
      config = RailsErrorDashboard.configuration
      return {} unless config.enable_source_code_integration

      { expires_in: (config.source_code_cache_ttl || 3600).to_i.seconds }
    rescue StandardError
      {}
    end

    # Language mapping for syntax highlighting
    LANGUAGE_MAP = {
      ".rb" => "ruby",
      ".js" => "javascript",
      ".jsx" => "javascript",
      ".ts" => "typescript",
      ".tsx" => "typescript",
      ".erb" => "erb",
      ".html" => "html",
      ".htm" => "html",
      ".css" => "css",
      ".scss" => "scss",
      ".sass" => "scss",
      ".yml" => "yaml",
      ".yaml" => "yaml",
      ".json" => "json",
      ".sql" => "sql",
      ".xml" => "xml",
      ".py" => "python",
      ".go" => "go",
      ".java" => "java",
      ".c" => "c",
      ".cpp" => "cpp",
      ".h" => "c",
      ".hpp" => "cpp",
      ".sh" => "bash",
      ".bash" => "bash",
      ".zsh" => "bash",
      ".php" => "php",
      ".pl" => "perl",
      ".r" => "r",
      ".rs" => "rust",
      ".swift" => "swift",
      ".kt" => "kotlin",
      ".scala" => "scala",
      ".clj" => "clojure",
      ".ex" => "elixir",
      ".exs" => "elixir"
    }.freeze

    # Parse backtrace string into structured frames
    def parse_backtrace(backtrace_string)
      Services::BacktraceParser.parse(backtrace_string)
    end

    # Detect programming language from file path
    # Returns Highlight.js language identifier
    def detect_language_from_path(file_path)
      return "plaintext" unless file_path

      ext = File.extname(file_path).downcase
      LANGUAGE_MAP[ext] || "plaintext"
    end

    # Filter to show only application code
    def filter_app_code(frames)
      frames.select { |f| f[:category] == :app }
    end

    # Filter to show framework/gem code
    def filter_framework_code(frames)
      frames.reject { |f| f[:category] == :app }
    end

    # Get icon for frame category
    def frame_icon(category)
      case category
      when :app
        '<i class="bi bi-code-square text-success"></i>'.html_safe
      when :gem
        '<i class="bi bi-box text-info"></i>'.html_safe
      when :framework
        '<i class="bi bi-gear text-warning"></i>'.html_safe
      when :ruby_core
        '<i class="bi bi-gem text-secondary"></i>'.html_safe
      else
        '<i class="bi bi-question-circle text-muted"></i>'.html_safe
      end
    end

    # Get color class for frame category
    def frame_color_class(category)
      case category
      when :app
        "text-success fw-bold"
      when :gem
        "text-info"
      when :framework
        "text-warning"
      when :ruby_core
        "text-secondary"
      else
        "text-muted"
      end
    end

    # Get background color class for frame
    # Uses Catppuccin-themed backtrace frame classes from _components.scss
    def frame_bg_class(category)
      case category
      when :app
        "backtrace-frame frame-app"
      when :gem
        "backtrace-frame frame-gem"
      when :framework
        "backtrace-frame frame-framework"
      when :ruby_core
        "backtrace-frame frame-ruby-core"
      else
        ""
      end
    end

    # Format category name.
    #
    # This labels where a frame came from, not what it says — the backtrace
    # itself is diagnostic output and is never translated. "Gem", "Rails" and
    # "Ruby" inside these labels are product names.
    def frame_category_name(category)
      case category
      when :app
        red_t("red.common.frame_category.app")
      when :gem
        red_t("red.common.frame_category.gem")
      when :framework
        red_t("red.common.frame_category.framework")
      when :ruby_core
        red_t("red.common.frame_category.ruby_core")
      else
        red_t("red.common.frame_category.unknown")
      end
    end

    # Count frames by category
    def frame_count_by_category(frames)
      frames.group_by { |f| f[:category] }
            .transform_values(&:count)
    end

    # Read source code for a backtrace frame
    # Returns hash with { lines:, error: } or nil
    def read_source_code(frame, context: 5)
      return nil unless RailsErrorDashboard.configuration.enable_source_code_integration
      return nil unless frame[:file_path] && frame[:line_number]

      # The gem version is in the key: a cached read must not outlive a change
      # to the reader's rules for which files it may read.
      cache_key = "source_code/#{RailsErrorDashboard::VERSION}/#{frame[:file_path]}/#{frame[:line_number]}"
      cache_ttl = RailsErrorDashboard.configuration.source_code_cache_ttl || 3600

      Services::DashboardCache.fetch(cache_key, expires_in: cache_ttl) do
        context_lines = RailsErrorDashboard.configuration.source_code_context_lines || 5
        reader = Services::SourceCodeReader.new(frame[:file_path], frame[:line_number])
        lines = reader.read_lines(context: context_lines)

        if lines
          {
            lines: lines,
            language: detect_language_from_path(frame[:file_path]),
            error: nil
          }
        else
          {
            lines: nil,
            language: nil,
            error: reader.error
          }
        end
      end
    rescue => e
      # Source context is a nicety: a reader that fails must not take the error
      # page with it -- the same rule read_coverage_for_file follows. (A cache
      # store that is down is only a miss: DashboardCache.)
      Rails.logger.error("[RailsErrorDashboard] read_source_code failed: #{e.class}: #{e.message}")
      nil
    end

    # Read coverage data for a file when coverage tracking is active
    # @return [Hash{Integer => Boolean}] line_number => executed?, or nil
    def read_coverage_for_file(file_path)
      return nil unless RailsErrorDashboard.configuration.enable_coverage_tracking
      return nil unless Services::CoverageTracker.active?

      Services::CoverageTracker.peek(file_path)
    rescue => e
      Rails.logger.error("[RailsErrorDashboard] read_coverage_for_file failed: #{e.class}: #{e.message}")
      nil
    end

    # Read git blame for a backtrace frame
    # Returns blame data hash or nil
    def read_git_blame(frame)
      return nil unless RailsErrorDashboard.configuration.enable_source_code_integration
      return nil unless RailsErrorDashboard.configuration.enable_git_blame
      return nil unless frame[:file_path] && frame[:line_number]

      # Cache key includes file path and line number
      cache_key = "git_blame/#{frame[:file_path]}/#{frame[:line_number]}"
      cache_ttl = RailsErrorDashboard.configuration.source_code_cache_ttl || 3600

      Services::DashboardCache.fetch(cache_key, expires_in: cache_ttl) do
        reader = Services::GitBlameReader.new(frame[:file_path], frame[:line_number])
        reader.read_blame
      end
    rescue => e
      Rails.logger.error("[RailsErrorDashboard] read_git_blame failed: #{e.class}: #{e.message}")
      nil
    end

    # Generate GitHub/GitLab/Bitbucket link for a frame
    # Returns URL string or nil
    def generate_repository_link(frame, error_log)
      return nil unless RailsErrorDashboard.configuration.enable_source_code_integration
      return nil unless RailsErrorDashboard.configuration.git_repository_url.present?
      return nil unless frame[:file_path] && frame[:line_number]

      repo_url = RailsErrorDashboard.configuration.git_repository_url
      commit_sha = determine_commit_sha(error_log)

      generator = Services::GithubLinkGenerator.new(
        repository_url: repo_url,
        file_path: frame[:file_path],
        line_number: frame[:line_number],
        commit_sha: commit_sha
      )

      generator.generate_link
    end

    private

    # Determine which commit SHA to use based on strategy
    def determine_commit_sha(error_log)
      # A String (from ENV, say) means the same as the Symbol
      strategy = (RailsErrorDashboard.configuration.git_branch_strategy || :commit_sha).to_s.to_sym

      case strategy
      when :commit_sha
        # Use the SHA from when the error occurred (most accurate)
        error_log.respond_to?(:git_sha) ? error_log.git_sha : nil
      when :current_branch
        # The commit this process is running: config.git_sha, the deploy ENV
        # variables, then the .git HEAD read once at boot. Never `git rev-parse`
        # here: this renders on a host request thread, and a subprocess with
        # no timeout is the pattern the capture path already removed.
        Commands::LogError.capture_git_sha
      when :main
        # Use main/master branch
        nil # Will default to "main" in GithubLinkGenerator
      else
        nil
      end
    end
  end
end
