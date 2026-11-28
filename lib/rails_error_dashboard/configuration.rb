# frozen_string_literal: true

module RailsErrorDashboard
  class Configuration
    # The built-in Basic auth credentials. They are published (README, demo,
    # gemspec), so outside development and test they are refused unless
    # ERROR_DASHBOARD_PASSWORD explicitly supplies the password.
    DEFAULT_DASHBOARD_USERNAME = "gandalf"
    DEFAULT_DASHBOARD_PASSWORD = "youshallnotpass"

    # Settings that hold credentials. #inspect masks them, so printing the
    # configuration in a console (IRB shows results with pp, which uses
    # #inspect) or pasting it into an issue doesn't leak them.
    SECRET_ATTRIBUTES = %i[
      dashboard_password slack_webhook_url discord_webhook_url pagerduty_integration_key
      webhook_urls webhook_signing_secret issue_tracker_token issue_webhook_secret llm_api_key
      telegram_bot_token
    ].freeze

    # Dashboard authentication (always required)
    attr_accessor :dashboard_username
    attr_accessor :dashboard_password
    attr_accessor :authenticate_with

    # User model (for associations)
    attr_accessor :user_model

    # Multi-app support - Application name
    attr_accessor :application_name
    attr_accessor :database  # Database connection name for shared error dashboard DB

    # Environment awareness. Errors record which environment they came from
    # (production, staging, uat, ...). Names are free-form strings, never an
    # enum -- teams invent environment names, and a fixed list is wrong tomorrow.
    attr_accessor :environment                # Overrides Rails.env for captured errors (ENV: ERROR_DASHBOARD_ENVIRONMENT)
    attr_accessor :notification_environments  # Only notify for these environments; nil = all (ENV: ERROR_DASHBOARD_NOTIFICATION_ENVIRONMENTS)

    # Notifications
    attr_accessor :slack_webhook_url
    attr_accessor :notification_email_recipients
    attr_accessor :notification_email_from
    attr_accessor :dashboard_base_url
    attr_accessor :enable_slack_notifications
    attr_accessor :enable_email_notifications

    # Discord notifications
    attr_accessor :discord_webhook_url
    attr_accessor :enable_discord_notifications

    # Telegram (Bot API: a bot token from @BotFather and the chat, group or
    # channel the bot posts to). telegram_api_base_url exists for a local Bot
    # API server or a proxy; nearly every install leaves it alone.
    attr_accessor :enable_telegram_notifications
    attr_accessor :telegram_bot_token
    attr_accessor :telegram_chat_id
    attr_accessor :telegram_api_base_url

    # PagerDuty notifications (critical errors only)
    attr_accessor :pagerduty_integration_key
    attr_accessor :enable_pagerduty_notifications

    # Generic webhook notifications
    attr_accessor :webhook_urls
    attr_accessor :enable_webhook_notifications
    # When set, every POST to webhook_urls carries an HMAC-SHA256 signature
    # (X-Error-Dashboard-Signature-256) and a timestamp the receiver can verify.
    attr_accessor :webhook_signing_secret

    # Scheduled digests (daily/weekly summary emails)
    attr_accessor :enable_scheduled_digests         # Master switch (default: false)
    attr_accessor :digest_frequency                 # :daily or :weekly (default: :daily)
    attr_accessor :digest_recipients                # Array of emails (default: notification_email_recipients)

    # Separate database configuration
    attr_accessor :use_separate_database

    # Retention policy (days to keep errors)
    attr_accessor :retention_days
    attr_accessor :occurrence_retention_days  # Days a live error's occurrences are kept (default: nil, kept as long as the error)

    # Who resolves or mutes an error, from the host's own login: a lambda run in
    # the dashboard controller, as authenticate_with is, returning a name or nil
    attr_accessor :dashboard_actor

    # Enable/disable error catching middleware
    attr_accessor :enable_middleware

    # Enable/disable Rails.error subscriber
    attr_accessor :enable_error_subscriber

    # Live updates: new errors pushed to an open error index over Turbo Streams.
    # Broadcasting runs on the capture path, so it is opt-in. Needs turbo-rails
    # and ActionCable (with a cross-process adapter in production).
    attr_accessor :enable_live_updates             # Master switch (default: false)

    # Advanced configuration options
    # Custom severity classification rules (hash of error_type => severity)
    attr_accessor :custom_severity_rules

    # Exceptions to ignore (array of strings, regexes, or classes)
    attr_accessor :ignored_exceptions

    # Custom fingerprint lambda for error deduplication
    # When set, overrides the default ErrorHashGenerator logic.
    # Receives (exception, context) and must return a String.
    # Example: ->(exception, context) { "#{exception.class.name}:#{context[:controller_name]}" }
    attr_accessor :custom_fingerprint

    # Sampling rate for non-critical errors (0.0 to 1.0, default 1.0 = 100%)
    attr_accessor :sampling_rate

    # Storm protection — circuit breaker + adaptive sampling for error floods.
    # Protects the HOST APP from the gem's own writes during an error storm
    # (bad deploy throwing thousands of errors/minute). Default ON: this is
    # the feature that makes the gem quieter, so ON is the conservative choice.
    # All thresholds are PER PROCESS (no cross-process coordination by design).
    attr_accessor :enable_storm_protection            # Master switch (default: true)
    attr_accessor :storm_fingerprint_full_per_minute  # Full-fidelity captures per fingerprint per minute (default: 30)
    attr_accessor :storm_occurrence_sample_keep_every # Past the cap, keep every Nth occurrence (default: 10)
    attr_accessor :storm_shedding_threshold_per_second # Global rate that enters shedding state (default: 10)
    attr_accessor :storm_open_threshold_per_second    # Global rate that opens the breaker = count-only (default: 50)
    attr_accessor :storm_cooldown_seconds             # Open → half-open probe delay (default: 60)
    attr_accessor :storm_max_tracked_fingerprints     # Bounded in-memory map size; beyond = overflow bucket (default: 1000)
    attr_accessor :storm_flush_interval_seconds       # Count-buffer flush cadence (default: 30)
    attr_accessor :storm_notification                 # Single "storm in progress" notification per episode (default: true)
    attr_accessor :auto_issue_rate_limit_count        # Max auto-created issues per window — applies always (default: 5)
    attr_accessor :auto_issue_rate_limit_window_minutes # Window for the above (default: 10)
    attr_accessor :context_sampling_threshold_per_day # Full-context captures per fingerprint per day before sampling (default: 25)
    attr_accessor :context_sampling_keep_every        # After threshold, keep full context every Nth (default: 10)

    # Async logging configuration
    attr_accessor :async_logging

    # Host conditions (hardening-1-0-rc2, REQ-17 to REQ-22, REQ-51 to REQ-53)
    attr_accessor :isolate_capture_writes      # Keep a capture's write apart from the host's transaction, role and write prevention (default: true)
    attr_accessor :capture_connection_timeout  # Seconds a capture waits for a database connection before giving up (default: 0.1)

    # Backtrace configuration
    attr_accessor :max_backtrace_lines

    # Rate limiting configuration
    attr_accessor :enable_rate_limiting
    attr_accessor :rate_limit_per_minute

    # Enhanced metrics
    attr_accessor :app_version
    attr_accessor :git_sha
    attr_accessor :total_users_for_impact # For user impact % calculation

    # Git repository URL for linking commits (e.g., "https://github.com/user/repo")
    attr_accessor :git_repository_url

    # Issue tracker integration (GitHub, GitLab, Codeberg/Gitea/Forgejo)
    # One switch enables everything: issue creation, auto-create, lifecycle sync,
    # platform state mirroring, and comment display. Webhooks activate when
    # issue_webhook_secret is set.
    attr_accessor :enable_issue_tracking         # Master switch (default: false) — enables all platform integration
    attr_accessor :issue_tracker_token            # String or lambda/proc for Rails credentials
    attr_accessor :issue_tracker_provider         # :github, :gitlab, :codeberg (auto-detected from git_repository_url), or :linear (explicit only)
    attr_accessor :issue_tracker_repo             # "owner/repo" (auto-extracted from git_repository_url), or Linear team key like "ENG"
    attr_accessor :issue_tracker_labels           # Array of label strings (default: ["bug"])
    attr_accessor :issue_tracker_api_url          # Custom API base URL for self-hosted instances
    attr_accessor :issue_tracker_auto_create_severities  # Auto-create for these severities (default: [:critical, :high])
    attr_accessor :issue_webhook_secret           # HMAC secret — webhooks activate when this is set

    # Advanced error analysis features
    attr_accessor :enable_similar_errors          # Fuzzy error matching
    attr_accessor :enable_co_occurring_errors     # Detect errors happening together
    attr_accessor :enable_error_cascades          # Parent→child error relationships
    attr_accessor :enable_error_correlation       # Version/user/time correlation
    attr_accessor :enable_platform_comparison     # iOS vs Android analytics
    attr_accessor :enable_occurrence_patterns     # Cyclical/burst pattern detection

    # Baseline alert configuration
    attr_accessor :enable_baseline_alerts
    attr_accessor :baseline_alert_threshold_std_devs # Number of std devs to trigger alert (default: 2.0)
    attr_accessor :baseline_alert_severities # Array of severities to alert on (default: [:critical, :high])
    attr_accessor :baseline_alert_cooldown_minutes # Minutes between alerts for same error type (default: 120)

    # Source code integration (show code in backtrace)
    attr_accessor :enable_source_code_integration  # Master switch (default: false)
    attr_accessor :source_code_context_lines       # Lines before/after (default: 5)
    attr_accessor :enable_git_blame                # Show git blame (default: false)
    attr_accessor :source_code_cache_ttl           # Cache TTL in seconds (default: 3600)
    attr_accessor :only_show_app_code_source       # Hide gems/stdlib (default: true)
    attr_accessor :git_branch_strategy             # :commit_sha, :current_branch, :main (default: :commit_sha)

    # Sensitive data filtering (on by default)
    # Redacts passwords, tokens, credit cards, SSNs, etc. before storage.
    # Uses built-in defaults + Rails' filter_parameters + custom patterns.
    # Set to false if you want raw data stored (you own your database).
    attr_accessor :filter_sensitive_data
    attr_accessor :sensitive_data_patterns # Additional patterns beyond Rails' filter_parameters

    # Notification throttling (prevents alert fatigue)
    attr_accessor :notification_minimum_severity   # Minimum severity to notify (default: :low = notify all)
    attr_accessor :notification_cooldown_minutes    # Per-error cooldown in minutes (default: 5, 0 = disabled)
    attr_accessor :notification_threshold_alerts    # Occurrence milestones that trigger notification (default: [10, 50, 100, 500, 1000])
    attr_accessor :notification_burst_limit          # Max FIRST-OCCURRENCE notifications per window, per process (default: 10, 0 = no cap)
    attr_accessor :notification_burst_window_seconds # Length of that window in seconds (default: 60)

    # Breadcrumbs (request activity trail)
    attr_accessor :enable_breadcrumbs              # Master switch (default: false)
    attr_accessor :breadcrumb_buffer_size          # Max breadcrumbs per request (default: 40)
    attr_accessor :breadcrumb_categories           # Which categories to capture (default: nil = all)

    # N+1 query detection (display-time analysis of SQL breadcrumbs)
    attr_accessor :enable_n_plus_one_detection     # Master switch (default: true)
    attr_accessor :n_plus_one_threshold            # Min repetitions to flag (default: 3, min: 2)

    # System health snapshot (GC, memory, threads, connection pool at error time)
    attr_accessor :enable_system_health            # Master switch (default: false)
    attr_accessor :system_health_queue_stats       # Include job-queue depth counts (default: true)
    attr_accessor :system_health_queue_stats_cache_seconds # Reuse queue counts this long per process (default: 10)

    # Local variable capture via TracePoint(:raise)
    attr_accessor :enable_local_variables            # Master switch (default: false)
    attr_accessor :local_variable_max_count           # Max variables to capture (default: 15)
    attr_accessor :local_variable_max_depth           # Max object nesting depth (default: 3)
    attr_accessor :local_variable_max_string_length   # Max string value length (default: 200)
    attr_accessor :local_variable_max_array_items     # Max array items to serialize (default: 10)
    attr_accessor :local_variable_max_hash_items      # Max hash entries to serialize (default: 20)
    attr_accessor :local_variable_filter_patterns     # Additional sensitive name patterns (default: [])
    # Calling #inspect on an unknown object runs arbitrary APPLICATION code on
    # the failure path; truncating the result bounds storage, not cost. The
    # default is a safe structural summary, with full inspect per type by
    # opt-in and a wall-clock budget even then.
    attr_accessor :local_variable_inspect_allowlist   # Class names whose #inspect may run (default: safe built-ins)
    attr_accessor :local_variable_inspect_budget_ms   # Wall-clock budget for one #inspect (default: 5)

    # Instance variable capture from tp.self (receiver object at raise time)
    attr_accessor :enable_instance_variables           # Master switch (default: false)
    attr_accessor :instance_variable_max_count          # Max ivars to capture (default: 20)
    attr_accessor :occurrence_context_limit             # Occurrences per error whose context is kept (default: 25; 0 = off)
    attr_accessor :instance_variable_filter_patterns    # Additional sensitive ivar patterns (default: [])

    # Swallowed exception detection via TracePoint(:raise) + TracePoint(:rescue) (Ruby 3.3+ only)
    attr_accessor :detect_swallowed_exceptions          # Master switch (default: false)
    attr_accessor :swallowed_exception_max_cache_size   # Max entries per thread (default: 1000)
    attr_accessor :swallowed_exception_flush_interval   # Seconds between flushes (default: 60)
    attr_accessor :swallowed_exception_threshold        # Rescue ratio to flag (default: 0.95)
    attr_accessor :swallowed_exception_ignore_classes   # Additional exception classes to skip (default: [])

    # Process crash capture via at_exit hook
    attr_accessor :enable_crash_capture                 # Master switch (default: false)
    attr_accessor :crash_capture_path                   # Directory for crash files (default: Dir.tmpdir)

    # On-demand diagnostic dump (rake task + dashboard endpoint)
    attr_accessor :enable_diagnostic_dump               # Master switch (default: false)

    # Code path coverage (diagnostic mode)
    attr_accessor :enable_coverage_tracking             # Master switch (default: false)

    # Rack Attack event tracking — persists throttle/blocklist/track events to
    # their own table, independent of error capture (breadcrumbs optional).
    attr_accessor :enable_rack_attack_tracking          # Master switch (default: false)
    attr_accessor :rack_attack_max_cache_size           # Max buffered keys per thread (default: 1000)
    attr_accessor :rack_attack_flush_interval           # Seconds between DB flushes (default: 5)

    # Missing-translation tracking — counts the HOST app's I18n misses by
    # locale and key in their own table. Wraps I18n.exception_handler
    # (delegating to the handler the app already had); the one place RED
    # touches global I18n state, so it is opt-in.
    attr_accessor :enable_missing_translation_tracking  # Master switch (default: false)

    # ActionCable event tracking (requires enable_breadcrumbs = true)
    attr_accessor :enable_actioncable_tracking          # Master switch (default: false)
    # ActiveStorage event tracking (requires enable_breadcrumbs = true)
    attr_accessor :enable_activestorage_tracking        # Master switch (default: false)

    # LLM observability (requires enable_breadcrumbs = true)
    attr_accessor :enable_llm_observability             # Master switch (default: false)
    attr_accessor :llm_pricing_overrides                # Hash of { "model-name" => { input: usd_per_1m, output: usd_per_1m } }

    # OpenTelemetry outbound export — emit gem operations as OTel spans for
    # Datadog/Honeycomb/Jaeger. Requires the host app to already run OTel.
    # When OTel is absent OR enable_otel_export is false, all emit calls
    # are no-ops with zero overhead.
    attr_accessor :enable_otel_export                   # Master switch (default: false)
    attr_accessor :otel_service_name                    # Falls back to application_name when nil
    attr_accessor :otel_spans                           # Array of enabled span kinds — see Integrations::Tracer::ALL_SPAN_KINDS

    # Dashboard UI appearance
    attr_accessor :accent_color  # :crimson (default), :ruby, :ember, :violet

    # Locale the dashboard renders in, independent of the host app's locale.
    #
    # Drives both Pagy's pagination labels and RED's own translation lookups.
    # Ships "en", "de", "es", "fr", "pt-BR", "ja", "ru", "uk", "pl", "it" and
    # "zh-CN". "fr" has been reviewed by a native speaker; everything but
    # English and French is machine-translated and has NOT been — see
    # docs/guides/TRANSLATIONS.md. A missing or wrong translation falls back to
    # English rather than breaking the page.
    #
    # Users can override this per-session with the dashboard's language picker.
    # Unknown or wrong-cased values fall back to "en" (default: "en").
    attr_accessor :dashboard_locale

    # LLM-powered AI help (disabled unless provider and API key are configured)
    attr_accessor :llm_provider              # :openai or :anthropic
    attr_accessor :llm_api_key               # String or lambda/proc
    attr_accessor :llm_model                 # e.g. "gpt-5", "gpt-4.1", "claude-sonnet-4-20250514"
    attr_accessor :llm_openai_endpoint       # :responses, :chat_completions, or :auto
    attr_accessor :llm_timeout_seconds       # HTTP timeout for provider calls
    attr_accessor :llm_max_output_tokens     # Response length cap
    attr_accessor :llm_system_prompt         # Optional prompt override/addition

    # Notification callbacks (managed via helper methods, not set directly)
    attr_reader :notification_callbacks

    # Internal logging configuration
    attr_accessor :enable_internal_logging
    attr_accessor :log_level

    def initialize
      # Default values - Authentication is ALWAYS required
      @dashboard_username = ENV.fetch("ERROR_DASHBOARD_USER", DEFAULT_DASHBOARD_USERNAME)
      @dashboard_password = ENV.fetch("ERROR_DASHBOARD_PASSWORD", DEFAULT_DASHBOARD_PASSWORD)
      @authenticate_with = nil

      @user_model = nil  # Auto-detect if not set

      # Multi-app support defaults
      @application_name = ENV["APPLICATION_NAME"]  # Auto-detected if not set
      @database = nil  # Use primary database by default

      # Environment awareness defaults: attribute to Rails.env unless overridden
      @environment = ENV["ERROR_DASHBOARD_ENVIRONMENT"].to_s.strip.then { |v| v.empty? ? nil : v }
      @notification_environments = parse_name_list(ENV["ERROR_DASHBOARD_NOTIFICATION_ENVIRONMENTS"])

      # Notification settings (disabled by default - enable during installation or in initializer)
      @slack_webhook_url = ENV["SLACK_WEBHOOK_URL"]
      @notification_email_recipients = ENV.fetch("ERROR_NOTIFICATION_EMAILS", "").split(",").map(&:strip)
      @notification_email_from = ENV.fetch("ERROR_NOTIFICATION_FROM", "errors@example.com")
      @dashboard_base_url = ENV["DASHBOARD_BASE_URL"]
      @enable_slack_notifications = false
      @enable_email_notifications = false

      # Discord notification settings
      @discord_webhook_url = ENV["DISCORD_WEBHOOK_URL"]
      @enable_discord_notifications = false

      # Telegram notification settings
      @enable_telegram_notifications = false
      @telegram_bot_token = ENV["TELEGRAM_BOT_TOKEN"]
      @telegram_chat_id = ENV["TELEGRAM_CHAT_ID"]
      @telegram_api_base_url = ENV.fetch("TELEGRAM_API_BASE_URL", "https://api.telegram.org")

      # PagerDuty notification settings (critical errors only)
      @pagerduty_integration_key = ENV["PAGERDUTY_INTEGRATION_KEY"]
      @enable_pagerduty_notifications = false

      # Generic webhook settings (array of URLs)
      @webhook_urls = ENV.fetch("WEBHOOK_URLS", "").split(",").map(&:strip).reject(&:empty?)
      @enable_webhook_notifications = false
      # nil leaves outbound webhooks unsigned, as before. Secret-only (no
      # separate "enable" flag): a secret with nothing to apply it to is the
      # one combination that has no sensible meaning.
      @webhook_signing_secret = ENV["WEBHOOK_SIGNING_SECRET"].presence

      # Scheduled digest defaults - OFF by default (opt-in)
      @enable_scheduled_digests = false
      @digest_frequency = :daily
      @digest_recipients = nil  # falls back to notification_email_recipients

      @use_separate_database = ENV.fetch("USE_SEPARATE_ERROR_DB", "false") == "true"

      # Retention policy - days an error may go unseen (last_seen_at) before it is
      # deleted automatically (default: 90). An error still occurring is kept.
      # Set to nil to keep errors forever (not recommended for production)
      # Schedule cleanup: RailsErrorDashboard::RetentionCleanupJob.perform_later
      @retention_days = 90

      # Occurrence retention - days the occurrences (and their stored context)
      # of an error that is still live are kept. nil keeps them as long as the
      # error. The same job deletes them, and their events stay in the counts.
      @occurrence_retention_days = nil

      # Audit actor - the name the dashboard records for whoever resolves or mutes
      # an error, e.g. -> { current_user&.email }. nil (the default) records the name
      # typed in the form, marked unverified on the error page.
      @dashboard_actor = nil

      @enable_middleware = true
      @enable_error_subscriber = true
      @enable_live_updates = false # Opt-in: broadcasting runs on the capture path

      # Advanced configuration defaults
      @custom_severity_rules = {}
      @ignored_exceptions = []
      @custom_fingerprint = nil # Lambda: ->(exception, context) { "custom_key" }
      @sampling_rate = 1.0 # 100% by default

      # Storm protection defaults
      @enable_storm_protection = true
      @storm_fingerprint_full_per_minute = 30
      @storm_occurrence_sample_keep_every = 10
      @storm_shedding_threshold_per_second = 10
      @storm_open_threshold_per_second = 50
      @storm_cooldown_seconds = 60
      @storm_max_tracked_fingerprints = 1000
      @storm_flush_interval_seconds = 30
      @storm_notification = true
      @auto_issue_rate_limit_count = 5
      @auto_issue_rate_limit_window_minutes = 10
      @context_sampling_threshold_per_day = 25
      @context_sampling_keep_every = 10
      @async_logging = false
      @isolate_capture_writes = true
      @capture_connection_timeout = 0.1
      @max_backtrace_lines = 100 # Matches industry standard (Rollbar, Airbrake)

      # Rate limiting defaults
      @enable_rate_limiting = false # OFF by default (opt-in)
      @rate_limit_per_minute = 300  # Requests per minute per IP, per dashboard path

      # Enhanced metrics defaults
      @app_version = ENV["APP_VERSION"]
      @git_sha = ENV["GIT_SHA"]
      @total_users_for_impact = nil # Auto-detect if not set
      @git_repository_url = ENV["GIT_REPOSITORY_URL"]

      # Issue tracker integration defaults — OFF by default, one switch enables all
      @enable_issue_tracking = false
      @issue_tracker_token = ENV["RED_BOT_TOKEN"] || ENV["ISSUE_TRACKER_TOKEN"]
      @issue_tracker_provider = nil    # Auto-detect from git_repository_url
      @issue_tracker_repo = nil        # Auto-extract from git_repository_url
      @issue_tracker_labels = [ "bug" ]
      @issue_tracker_api_url = nil     # For self-hosted instances
      @issue_tracker_auto_create_severities = [ :critical, :high ]
      @issue_webhook_secret = ENV["ISSUE_WEBHOOK_SECRET"]

      # Advanced error analysis features (all OFF by default - opt-in)
      @enable_similar_errors = false        # Fuzzy error matching
      @enable_co_occurring_errors = false   # Co-occurring error detection
      @enable_error_cascades = false        # Error cascade detection
      @enable_error_correlation = false     # Version/user/time correlation
      @enable_platform_comparison = false   # Platform health comparison
      @enable_occurrence_patterns = false   # Pattern detection

      # Baseline alert defaults
      @enable_baseline_alerts = false  # OFF by default (opt-in)
      @baseline_alert_threshold_std_devs = ENV.fetch("BASELINE_ALERT_THRESHOLD", "2.0").to_f
      @baseline_alert_severities = [ :critical, :high ] # Alert only for errors of these severities
      @baseline_alert_cooldown_minutes = ENV.fetch("BASELINE_ALERT_COOLDOWN", "120").to_i

      # Source code integration defaults - OFF by default (opt-in)
      @enable_source_code_integration = false  # Master switch
      @source_code_context_lines = 5  # Show ±5 lines around target line
      @enable_git_blame = false  # Show git blame info
      @source_code_cache_ttl = 3600  # 1 hour cache
      @only_show_app_code_source = true  # Hide gem/vendor code for security
      @git_branch_strategy = :commit_sha  # Use error's git_sha (most accurate)

      # Sensitive data filtering defaults - ON by default (filters passwords, tokens, credit cards, etc.)
      @filter_sensitive_data = true
      @sensitive_data_patterns = []

      # Notification throttling defaults
      @notification_minimum_severity = :low  # Notify on all severities (current behavior)
      @notification_cooldown_minutes = 5     # 5 min cooldown per error_hash (0 = disabled)
      @notification_threshold_alerts = [ 10, 50, 100, 500, 1000 ] # Occurrence milestones
      @notification_burst_limit = 10          # New-error notifications per window, per process (0 = no cap)
      @notification_burst_window_seconds = 60 # One summary message replaces the rest of the window

      # Breadcrumbs defaults - OFF by default (opt-in)
      @enable_breadcrumbs = false         # Master switch
      @breadcrumb_buffer_size = 40        # Max events per request (Sentry uses 100, we're conservative)
      @breadcrumb_categories = nil        # nil = all; or [:sql, :controller, :cache, :job, :mailer, :custom, :deprecation, :llm, :llm_tool]

      # N+1 query detection defaults - ON by default (lightweight display-time analysis)
      @enable_n_plus_one_detection = true  # Analyze SQL breadcrumbs for repeated patterns
      @n_plus_one_threshold = 3            # Flag when same query shape appears 3+ times

      # System health snapshot defaults - OFF by default (opt-in)
      @enable_system_health = false  # Capture GC, memory, threads, connection pool at error time
      # Queue-depth counts are queries against the queue store (five COUNTs
      # for Solid Queue), the one part of the snapshot that is not sub-ms.
      # Cached per process so an error burst runs them once per interval.
      @system_health_queue_stats = true
      @system_health_queue_stats_cache_seconds = 10

      # Local variable capture defaults - OFF by default (opt-in)
      @enable_local_variables = false           # TracePoint(:raise) for local var capture
      @local_variable_max_count = 15            # Max variables per exception
      @local_variable_max_depth = 3             # Max nesting depth for objects
      @local_variable_max_string_length = 200   # Truncate strings beyond this
      @local_variable_max_array_items = 10      # Max array items to serialize
      @local_variable_max_hash_items = 20       # Max hash entries to serialize
      @local_variable_filter_patterns = []      # Additional sensitive variable name patterns
      # Struct is serialized MEMBER-WISE (never via its own #inspect), so it
      # needs no allowlist entry -- see VariableSerializer.serialize_struct.
      #
      # ActiveModel is deliberately NOT allowlisted. Reading
      # ActiveModel::Attributes#attributes runs each attribute's type cast,
      # which is application code, so neither #inspect nor member-wise reading
      # can be bounded for it; it gets a safe summary instead.
      #
      # Anything added here opts that type IN to unbounded execution: the only
      # way to interrupt arbitrary Ruby mid-call is Timeout, which is not safe
      # on the capture path. The budget below selects the stored OUTPUT after
      # the fact; it does not bound the work.
      @local_variable_inspect_allowlist = []
      @local_variable_inspect_budget_ms = 5

      # Instance variable capture defaults - OFF by default (opt-in)
      @enable_instance_variables = false         # Capture ivars from tp.self at raise time
      @instance_variable_max_count = 20          # Max ivars per exception
      # Keep the moment-of-failure context of the newest 25 occurrences of each
      # error, not only the latest. 0 keeps none.
      @occurrence_context_limit = 25
      @instance_variable_filter_patterns = []    # Additional sensitive ivar name patterns

      # Swallowed exception detection defaults - OFF by default (Ruby 3.3+ opt-in)
      @detect_swallowed_exceptions = false       # TracePoint(:raise) + TracePoint(:rescue)
      @swallowed_exception_max_cache_size = 1000 # Max entries per thread-local hash
      @swallowed_exception_flush_interval = 60   # Seconds between DB flushes
      @swallowed_exception_threshold = 0.95      # Rescue ratio to flag as swallowed
      @swallowed_exception_ignore_classes = []   # Additional exception classes to skip

      # Process crash capture defaults - OFF by default (opt-in)
      @enable_crash_capture = false     # at_exit hook for fatal crash capture
      @crash_capture_path = nil         # nil = Dir.tmpdir

      # Diagnostic dump defaults - OFF by default (opt-in)
      @enable_diagnostic_dump = false   # On-demand system state snapshot

      # Code path coverage defaults - OFF by default (opt-in)
      @enable_coverage_tracking = false

      # Rack Attack event tracking defaults - OFF by default (opt-in).
      # Persists to its own table; does NOT require breadcrumbs.
      @enable_rack_attack_tracking = false
      @rack_attack_max_cache_size = 1000 # Max buffered keys per thread (LRU eviction)
      # Max age of buffered events before they are written out. Lowered from 60
      # to 5 alongside the end-of-request drain (issue #170): the executor hook
      # gates on this interval, so it is the upper bound on how stale the Rate
      # Limits page can be, not a per-request cost. A flood still collapses to
      # roughly one write per thread per interval.
      @rack_attack_flush_interval = 5    # Seconds between DB flushes

      # Missing-translation tracking - OFF by default (opt-in). Persists to its
      # own table; does NOT require breadcrumbs.
      @enable_missing_translation_tracking = false

      # ActionCable event tracking defaults - OFF by default (opt-in, requires breadcrumbs)
      @enable_actioncable_tracking = false
      # ActiveStorage event tracking defaults - OFF by default (opt-in, requires breadcrumbs)
      @enable_activestorage_tracking = false

      # LLM observability defaults - OFF by default (opt-in, requires breadcrumbs)
      # content_capture stays OFF even when master switch is on (privacy: prompts may contain PII/secrets)
      @enable_llm_observability = false
      @llm_pricing_overrides = {}

      # OTel outbound export defaults — OFF (opt-in). All four span kinds enabled
      # by default once master switch flips on; users can pass a subset to opt out
      # of e.g. notification spans without code changes.
      @enable_otel_export = false
      @otel_service_name = nil
      @otel_spans = %i[capture breadcrumbs health notifications]

      # Internal logging defaults. A failed capture writes one rate-limited
      # line at :error; enable_internal_logging gates the more verbose levels
      # (hardening-1-0-rc2, REQ-54, REQ-58).
      @enable_internal_logging = false  # Opt-in for debugging
      @log_level = :error  # :silent writes nothing; see Logger::LOG_LEVELS for the levels

      # Dashboard UI
      @accent_color = :crimson  # :crimson, :ruby, :ember, :violet
      @dashboard_locale = "en"  # en, de, es, fr, pt-BR, ja, ru, uk, pl, it, zh-CN (fr native-reviewed; other non-English machine-translated)

      # LLM-powered AI help defaults - OFF until provider and API key are configured
      @llm_provider = ENV["RED_LLM_PROVIDER"]&.to_sym
      @llm_api_key = ENV["RED_LLM_API_KEY"]
      @llm_model = ENV["RED_LLM_MODEL"]
      @llm_openai_endpoint = (ENV["RED_LLM_OPENAI_ENDPOINT"] || "auto").to_sym
      @llm_timeout_seconds = 30
      @llm_max_output_tokens = 900
      @llm_system_prompt = nil

      @notification_callbacks = {
        error_logged: [],
        critical_error: [],
        error_resolved: []
      }
    end

    # Reset configuration to defaults
    def reset!
      initialize
    end

    # Whether config/database.yml has the entry config.database names for this
    # environment. Without it the engine skips connects_to and RED uses the
    # main database, where its tables usually don't exist, so nothing is
    # recorded. The engine and rails_error_dashboard:verify both ask this.
    #
    # @param env_name [String] the Rails environment
    # @return [Boolean]
    # Deprecated (decision 0004). Neither option ever did anything, so assigning
    # one warns and stores nothing, and reading one gives nil. The setters are what
    # keep an initializer that still assigns them booting. Both go in 2.0.
    def async_adapter
      nil
    end

    def async_adapter=(_value)
      Deprecation.warn(:async_adapter, "config.async_adapter does nothing: RED's jobs run on your app's Active Job adapter. Delete the line. It will be removed in 2.0.")
    end

    def llm_observability_content_capture
      nil
    end

    def llm_observability_content_capture=(_value)
      Deprecation.warn(:llm_observability_content_capture, "config.llm_observability_content_capture does nothing: it was reserved and never used. Delete the line. It will be removed in 2.0.")
    end

    def separate_database_entry?(env_name = Rails.env)
      name = (database || :error_dashboard).to_s
      ActiveRecord::Base.configurations.configs_for(env_name: env_name.to_s).any? { |config| config.name == name }
    end

    # Like Object#inspect, with every credential in SECRET_ATTRIBUTES replaced
    # by [FILTERED] when set. Unset ones still show nil or [], which is useful
    # when checking why a channel stays off.
    def inspect
      attributes = instance_variables.map do |ivar|
        value = instance_variable_get(ivar)
        secret = SECRET_ATTRIBUTES.include?(ivar.to_s.delete_prefix("@").to_sym) && value.present?
        "#{ivar}=#{secret ? '[FILTERED]' : value.inspect}"
      end
      "#<#{self.class.name} #{attributes.join(', ')}>"
    end

    # Validate configuration values
    # Raises ConfigurationError if any validation fails
    # Logs warnings for non-fatal issues (e.g., Ruby version incompatibilities)
    #
    # @raise [ConfigurationError] if configuration is invalid
    # @return [true] if configuration is valid
    def validate!
      errors = []
      warnings = []

      # An ENV flag can't be the whole switch: a separate database also needs
      # database.yml and config.database. And the generated initializer assigns
      # use_separate_database, which overrides it. It only warns, so its value
      # stays what #initialize read.
      if ENV.key?("USE_SEPARATE_ERROR_DB")
        Deprecation.warn(:use_separate_error_db, "USE_SEPARATE_ERROR_DB does nothing once your initializer sets config.use_separate_database. Set that option and unset the variable. It will be removed in 2.0.")
      end

      # Block boot with default or blank credentials anywhere that is not local
      # development or test.
      #
      # Deliberately an ALLOWLIST of safe environments rather than a check for
      # `production`. Gating on Rails.env.production? tests one literal string,
      # so an internet-facing `staging`, `uat`, `demo` or `preprod` box booted
      # happily on credentials this project publishes in its own README
      # (GHSA-qhgm-3pxf-mvc6). Every future environment name a team invents is
      # now refused by default and has to be added here on purpose.
      #
      # Skip during asset precompilation (SECRET_KEY_BASE_DUMMY=1) — ENV vars aren't available at build time.
      # The login refuses the same credentials on its own, so SECRET_KEY_BASE_DUMMY
      # left set at runtime does not reopen them.
      if refuse_default_credentials? && ENV["SECRET_KEY_BASE_DUMMY"].blank?
        reason = if credentials_problem == :blank
          "the dashboard username or password is blank"
        else
          "the dashboard password is the published default and was not set by ERROR_DASHBOARD_PASSWORD"
        end
        errors << "Default or blank credentials cannot be used in #{Rails.env}: #{reason}. Only development and test may run on the built-in credentials. Set ERROR_DASHBOARD_USER and ERROR_DASHBOARD_PASSWORD environment variables and make sure the initializer does not overwrite them, or use authenticate_with for custom auth."
      end

      # In development the app boots on a blank credential, and the login then
      # denies everyone: say so, or the developer is locked out with no clue
      # why. Development only, because a test run boots on every CI job.
      if default_credentials? && credentials_problem == :blank &&
         defined?(Rails) && Rails.respond_to?(:env) && Rails.env.development?
        warnings.concat(blank_credential_warnings)
      end

      # Validate sampling_rate (must be between 0.0 and 1.0)
      if sampling_rate && (sampling_rate < 0.0 || sampling_rate > 1.0)
        errors << "sampling_rate must be between 0.0 and 1.0 (got: #{sampling_rate})"
      end

      # Validate retention_days (must be positive)
      if retention_days && retention_days < 1
        errors << "retention_days must be at least 1 day (got: #{retention_days})"
      end

      # Occurrence retention deletes rows, so a typo must not boot.
      unless occurrence_retention_days.nil? || (occurrence_retention_days.is_a?(Integer) && occurrence_retention_days >= 1)
        errors << "occurrence_retention_days must be nil or a whole number of 1 or more " \
                  "(got: #{occurrence_retention_days.inspect})"
      end

      # Baselines count occurrence rows, and read none of the event buckets the
      # deleted occurrences' events move to, so a shorter history makes the
      # deleted weeks look quiet: baselines drop and alerts fire more often.
      baseline_days = Services::BaselineCalculator::DAILY_LOOKBACK.in_days.to_i
      if enable_baseline_alerts && occurrence_retention_days.is_a?(Integer) && occurrence_retention_days < baseline_days
        warnings << "occurrence_retention_days is #{occurrence_retention_days}, under the #{baseline_days} days of " \
                    "history baselines are calculated from, so baselines count the deleted weeks as quiet and " \
                    "baseline alerts fire more often. Set it to #{baseline_days} or more, or leave it nil."
      end

      # Validate max_backtrace_lines (must be positive)
      if max_backtrace_lines && max_backtrace_lines < 1
        errors << "max_backtrace_lines must be at least 1 (got: #{max_backtrace_lines})"
      end

      # Validate rate_limit_per_minute (must be positive if rate limiting enabled)
      if enable_rate_limiting && rate_limit_per_minute && rate_limit_per_minute < 1
        errors << "rate_limit_per_minute must be at least 1 (got: #{rate_limit_per_minute})"
      end

      # Validate baseline alert threshold (must be positive)
      if enable_baseline_alerts && baseline_alert_threshold_std_devs && baseline_alert_threshold_std_devs <= 0
        errors << "baseline_alert_threshold_std_devs must be positive (got: #{baseline_alert_threshold_std_devs})"
      end

      # Validate baseline alert cooldown (must be positive)
      if enable_baseline_alerts && baseline_alert_cooldown_minutes && baseline_alert_cooldown_minutes < 1
        errors << "baseline_alert_cooldown_minutes must be at least 1 (got: #{baseline_alert_cooldown_minutes})"
      end

      # Validate baseline alert severities (must be valid symbols)
      if enable_baseline_alerts && baseline_alert_severities
        valid_severities = %i[critical high medium low]
        invalid_severities = baseline_alert_severities - valid_severities
        if invalid_severities.any?
          errors << "baseline_alert_severities contains invalid values: #{invalid_severities.inspect}. " \
                    "Valid options: #{valid_severities.inspect}"
        end
      end

      # Any other git_branch_strategy links to main. A warning, not an error:
      # a link format is not worth stopping a boot.
      if git_branch_strategy && !%w[commit_sha current_branch main].include?(git_branch_strategy.to_s)
        warnings << "git_branch_strategy must be one of :commit_sha, :current_branch or :main " \
                    "(got: #{git_branch_strategy.inspect}). Repository links will point at main."
      end

      # Validate custom_fingerprint (must respond to .call if set)
      if custom_fingerprint && !custom_fingerprint.respond_to?(:call)
        errors << "custom_fingerprint must respond to .call (lambda, proc, or object with .call method)"
      end

      # Validate authenticate_with (must respond to .call if set)
      if authenticate_with && !authenticate_with.respond_to?(:call)
        errors << "authenticate_with must respond to .call (lambda, proc, or object with .call method)"
      end

      # Validate breadcrumb_buffer_size (must be positive if breadcrumbs enabled)
      if enable_breadcrumbs && breadcrumb_buffer_size && breadcrumb_buffer_size < 1
        errors << "breadcrumb_buffer_size must be at least 1 (got: #{breadcrumb_buffer_size})"
      end

      # Validate n_plus_one_threshold (must be at least 2 if detection enabled)
      if enable_n_plus_one_detection && n_plus_one_threshold && n_plus_one_threshold < 2
        errors << "n_plus_one_threshold must be at least 2 (got: #{n_plus_one_threshold})"
      end

      # Validate local variable capture settings
      if enable_local_variables
        if local_variable_max_count && local_variable_max_count < 1
          errors << "local_variable_max_count must be at least 1 (got: #{local_variable_max_count})"
        end
        if local_variable_max_depth && local_variable_max_depth < 1
          errors << "local_variable_max_depth must be at least 1 (got: #{local_variable_max_depth})"
        end
        if local_variable_max_string_length && local_variable_max_string_length < 1
          errors << "local_variable_max_string_length must be at least 1 (got: #{local_variable_max_string_length})"
        end
      end

      # Validate instance variable capture settings
      if enable_instance_variables && instance_variable_max_count && instance_variable_max_count < 1
        errors << "instance_variable_max_count must be at least 1 (got: #{instance_variable_max_count})"
      end

      unless occurrence_context_limit.is_a?(Integer) && occurrence_context_limit >= 0
        errors << "occurrence_context_limit must be a whole number of 0 or more (got: #{occurrence_context_limit.inspect})"
      end

      # Validate swallowed exception detection settings
      if detect_swallowed_exceptions
        if swallowed_exception_max_cache_size && swallowed_exception_max_cache_size < 1
          errors << "swallowed_exception_max_cache_size must be at least 1 (got: #{swallowed_exception_max_cache_size})"
        end
        if swallowed_exception_flush_interval && swallowed_exception_flush_interval < 1
          errors << "swallowed_exception_flush_interval must be at least 1 (got: #{swallowed_exception_flush_interval})"
        end
        if swallowed_exception_threshold && (swallowed_exception_threshold < 0.0 || swallowed_exception_threshold > 1.0)
          errors << "swallowed_exception_threshold must be between 0.0 and 1.0 (got: #{swallowed_exception_threshold})"
        end
      end

      # Rack Attack tracking no longer requires breadcrumbs — events are persisted
      # to their own table (issue #143). Breadcrumbs only add the event to the
      # activity trail on error detail pages.
      if enable_rack_attack_tracking
        if rack_attack_max_cache_size && rack_attack_max_cache_size < 1
          errors << "rack_attack_max_cache_size must be at least 1 (got: #{rack_attack_max_cache_size})"
        end
        if rack_attack_flush_interval && rack_attack_flush_interval < 1
          errors << "rack_attack_flush_interval must be at least 1 (got: #{rack_attack_flush_interval})"
        end

        # Warn rather than auto-disable: validation may run before the host's
        # Rack::Attack initializer has loaded, so a missing constant here does
        # not prove it will still be missing at after_initialize (when the
        # subscriber actually registers). Auto-disabling would break that case.
        unless rack_attack_defined?
          warnings << "enable_rack_attack_tracking is enabled but the rack-attack gem " \
                      "does not appear to be loaded. No events will be recorded until " \
                      "Rack::Attack is installed and configured."
        end
      end

      # Warn rather than auto-disable: ErrorBroadcaster.available? already
      # declines without these, and the warning is what tells the host why the
      # error index stays static.
      if enable_live_updates
        missing = []
        missing << "the turbo-rails gem" unless defined?(::Turbo)
        missing << "ActionCable (require \"action_cable/engine\")" unless defined?(::ActionCable)
        if missing.any?
          warnings << "enable_live_updates is on but #{missing.join(' and ')} " \
                      "#{missing.size > 1 ? 'are' : 'is'} not loaded. Live updates stay off until then."
        end
      end

      # Validate actioncable tracking requires breadcrumbs
      if enable_actioncable_tracking && !enable_breadcrumbs
        warnings << "enable_actioncable_tracking requires enable_breadcrumbs = true. " \
                    "ActionCable tracking has been auto-disabled."
        @enable_actioncable_tracking = false
      end

      # Validate activestorage tracking requires breadcrumbs
      if enable_activestorage_tracking && !enable_breadcrumbs
        warnings << "enable_activestorage_tracking requires enable_breadcrumbs = true. " \
                    "ActiveStorage tracking has been auto-disabled."
        @enable_activestorage_tracking = false
      end

      # Validate llm observability requires breadcrumbs
      if enable_llm_observability && !enable_breadcrumbs
        warnings << "enable_llm_observability requires enable_breadcrumbs = true. " \
                    "LLM observability has been auto-disabled."
        @enable_llm_observability = false
      end

      # Validate OTel export config — coerce or warn rather than raise so a
      # config typo never blocks the host app from booting.
      if enable_otel_export
        unless otel_spans.is_a?(Array)
          warnings << "otel_spans must be an Array of symbols (e.g. [:capture, :breadcrumbs]). " \
                      "Resetting to all-enabled."
          @otel_spans = %i[capture breadcrumbs health notifications]
        end

        invalid = otel_spans - %i[capture breadcrumbs health notifications]
        if invalid.any?
          warnings << "otel_spans contains unknown kinds: #{invalid.inspect}. Allowed: " \
                      "[:capture, :breadcrumbs, :health, :notifications]. Ignoring unknown values."
          @otel_spans = otel_spans - invalid
        end

        if @otel_spans.empty?
          warnings << "enable_otel_export = true but otel_spans is empty — no spans will be emitted. " \
                      "Set otel_spans to enable at least one of [:capture, :breadcrumbs, :health, :notifications]."
        end
      end

      # Skip credential/service-dependent validations during Docker builds.
      # SECRET_KEY_BASE_DUMMY=1 means no credentials or external services available.
      build_env = ENV["SECRET_KEY_BASE_DUMMY"].present?

      # Validate issue tracking configuration
      unless build_env
        if enable_issue_tracking && effective_issue_tracker_token.blank?
          warnings << "enable_issue_tracking is true but no token configured. " \
                      "Set issue_tracker_token or RED_BOT_TOKEN env var. " \
                      "Tip: Create a dedicated RED (Rails Error Dashboard) bot account on your platform."
        end

        if enable_issue_tracking && effective_issue_tracker_provider.nil?
          warnings << "enable_issue_tracking is true but provider could not be detected. " \
                      "Set issue_tracker_provider (:github, :gitlab, :codeberg, :linear) or git_repository_url. " \
                      "Note: :linear is never auto-detected — set it explicitly with issue_tracker_repo as the team key."
        end
      end

      # Validate crash capture path — auto-create if missing
      if enable_crash_capture && crash_capture_path && !build_env
        unless Dir.exist?(crash_capture_path)
          begin
            FileUtils.mkdir_p(crash_capture_path)
          rescue => e
            errors << "crash_capture_path '#{crash_capture_path}' could not be created: #{e.message}"
          end
        end
      end

      # Validate notification dependencies (skip during builds — credentials unavailable)
      unless build_env
        if enable_slack_notifications && (slack_webhook_url.nil? || slack_webhook_url.strip.empty?)
          errors << "slack_webhook_url is required when enable_slack_notifications is true"
        end

        if enable_email_notifications && notification_email_recipients.empty?
          errors << "notification_email_recipients is required when enable_email_notifications is true"
        end

        if enable_discord_notifications && (discord_webhook_url.nil? || discord_webhook_url.strip.empty?)
          errors << "discord_webhook_url is required when enable_discord_notifications is true"
        end

        if enable_telegram_notifications
          if telegram_bot_token.to_s.strip.empty?
            errors << "telegram_bot_token is required when enable_telegram_notifications is true"
          end
          if telegram_chat_id.to_s.strip.empty?
            errors << "telegram_chat_id is required when enable_telegram_notifications is true"
          end
        end

        if enable_pagerduty_notifications && (pagerduty_integration_key.nil? || pagerduty_integration_key.strip.empty?)
          errors << "pagerduty_integration_key is required when enable_pagerduty_notifications is true"
        end

        if enable_webhook_notifications && webhook_urls.empty?
          errors << "webhook_urls is required when enable_webhook_notifications is true"
        end
      end

      # Validate separate database configuration
      if use_separate_database && (database.nil? || database.to_s.strip.empty?)
        errors << "database configuration is required when use_separate_database is true"
      end

      # Validate log level (must be valid symbol)
      if log_level
        # Referenced here, not as a class-body constant: this file loads before
        # logger.rb, and a bare Logger in the class body would be ::Logger.
        valid_log_levels = RailsErrorDashboard::Logger::LOG_LEVELS.keys
        unless valid_log_levels.include?(log_level)
          errors << "log_level must be one of #{valid_log_levels.inspect} (got: #{log_level.inspect})"
        end
      end

      # Validate LLM configuration only when partially or fully configured.
      if llm_provider.present? || effective_llm_api_key.present? || llm_model.present?
        valid_llm_providers = %i[openai anthropic]
        unless effective_llm_provider && valid_llm_providers.include?(effective_llm_provider)
          errors << "llm_provider must be one of #{valid_llm_providers.inspect} (got: #{llm_provider.inspect})"
        end

        if effective_llm_api_key.blank? && !build_env
          warnings << "llm_provider is configured but no LLM API key is set. " \
                      "Set llm_api_key or RED_LLM_API_KEY to enable AI Help."
        end

        valid_openai_endpoints = %i[auto responses chat_completions]
        if llm_openai_endpoint && !valid_openai_endpoints.include?(llm_openai_endpoint.to_sym)
          errors << "llm_openai_endpoint must be one of #{valid_openai_endpoints.inspect} " \
                    "(got: #{llm_openai_endpoint.inspect})"
        end

        if llm_timeout_seconds && llm_timeout_seconds.to_i < 1
          errors << "llm_timeout_seconds must be at least 1 (got: #{llm_timeout_seconds})"
        end

        if llm_max_output_tokens && llm_max_output_tokens.to_i < 1
          errors << "llm_max_output_tokens must be at least 1 (got: #{llm_max_output_tokens})"
        end
      end

      # Validate storm protection thresholds (all must be positive when protection is on)
      if enable_storm_protection
        {
          storm_fingerprint_full_per_minute: storm_fingerprint_full_per_minute,
          storm_occurrence_sample_keep_every: storm_occurrence_sample_keep_every,
          storm_shedding_threshold_per_second: storm_shedding_threshold_per_second,
          storm_open_threshold_per_second: storm_open_threshold_per_second,
          storm_cooldown_seconds: storm_cooldown_seconds,
          storm_max_tracked_fingerprints: storm_max_tracked_fingerprints,
          storm_flush_interval_seconds: storm_flush_interval_seconds,
          auto_issue_rate_limit_count: auto_issue_rate_limit_count,
          auto_issue_rate_limit_window_minutes: auto_issue_rate_limit_window_minutes,
          context_sampling_threshold_per_day: context_sampling_threshold_per_day,
          context_sampling_keep_every: context_sampling_keep_every
        }.each do |name, value|
          if value.nil? || value.to_i < 1
            errors << "#{name} must be a positive integer (got: #{value.inspect})"
          end
        end

        if storm_open_threshold_per_second.to_i < storm_shedding_threshold_per_second.to_i
          errors << "storm_open_threshold_per_second (#{storm_open_threshold_per_second}) must be >= " \
                    "storm_shedding_threshold_per_second (#{storm_shedding_threshold_per_second})"
        end
      end

      # Validate total_users_for_impact (must be positive if set)
      if total_users_for_impact && total_users_for_impact < 1
        errors << "total_users_for_impact must be at least 1 (got: #{total_users_for_impact})"
      end

      # Validate environment (free-form, but it has to fit the 64-char column)
      unless environment.nil?
        if !environment.is_a?(String) || environment.strip.empty?
          errors << "environment must not be blank (got: #{environment.inspect}); leave it nil to use Rails.env"
        elsif environment.length > 64
          errors << "environment must be 64 characters or fewer (got #{environment.length})"
        end
      end

      # Validate notification_environments (nil = notify everywhere; otherwise names only)
      unless notification_environments.nil?
        valid_list = notification_environments.is_a?(Array) &&
                     notification_environments.any? &&
                     notification_environments.all? { |name| name.is_a?(String) && !name.strip.empty? }
        unless valid_list
          errors << "notification_environments must be nil or a non-empty Array of environment names " \
                    "(got: #{notification_environments.inspect})"
        end
      end

      # Validate notification_minimum_severity (must be valid symbol)
      if notification_minimum_severity
        valid_notification_severities = %i[critical high medium low]
        unless valid_notification_severities.include?(notification_minimum_severity)
          errors << "notification_minimum_severity must be one of #{valid_notification_severities.inspect} " \
                    "(got: #{notification_minimum_severity.inspect})"
        end
      end

      # Validate notification_cooldown_minutes (must be non-negative if set)
      if notification_cooldown_minutes && notification_cooldown_minutes < 0
        errors << "notification_cooldown_minutes must be 0 or greater (got: #{notification_cooldown_minutes})"
      end

      # Validate notification_threshold_alerts (must be array of positive integers if set)
      if notification_threshold_alerts && !notification_threshold_alerts.is_a?(Array)
        errors << "notification_threshold_alerts must be an Array (got: #{notification_threshold_alerts.class})"
      end

      # Validate the first-occurrence burst cap (non-negative integers; 0 or nil
      # turns the cap off)
      {
        notification_burst_limit: notification_burst_limit,
        notification_burst_window_seconds: notification_burst_window_seconds
      }.each do |name, value|
        next if value.nil?

        unless value.is_a?(Integer) && value >= 0
          errors << "#{name} must be a non-negative Integer (got: #{value.inspect})"
        end
      end

      # Every wait a capture makes for a database connection is bounded by this
      # (hardening-1-0-rc2, REQ-20), so it must be a positive number of seconds.
      # Unused while capture writes aren't isolated.
      if isolate_capture_writes && !(capture_connection_timeout.is_a?(Numeric) && capture_connection_timeout.positive?)
        errors << "capture_connection_timeout must be a positive number of seconds (got: #{capture_connection_timeout.inspect})"
      end

      # Log warnings (non-fatal issues)
      warnings.each do |warning|
        Rails.logger.warn "[Rails Error Dashboard] #{warning}" if defined?(Rails) && Rails.respond_to?(:logger) && Rails.logger
      end

      # Raise exception if any errors found
      raise ConfigurationError, errors if errors.any?

      true
    end

    # The environment this process attributes captured errors to.
    #
    # Explicit option first, then Rails.env. Never nil and never raises: an
    # error must still be captured when the environment cannot be named.
    #
    # @return [String]
    def current_environment
      name = environment.to_s.strip
      return name unless name.empty?

      rails_env = defined?(Rails) && Rails.respond_to?(:env) ? Rails.env.to_s.strip : ""
      rails_env.empty? ? "unknown" : rails_env
    rescue StandardError
      "unknown"
    end

    # "production, uat" -> ["production", "uat"]; blank or all-blank -> nil.
    def parse_name_list(raw)
      list = raw.to_s.split(",").map(&:strip).reject(&:empty?)
      list.empty? ? nil : list
    end

    # Why the Basic auth credentials cannot be trusted outside development and
    # test, or nil when they can.
    #
    # - :blank - the username or password is empty or whitespace. An explicitly
    #   empty variable is not a choice: a compose file passing an unset variable
    #   through produces exactly that, and "" would match an empty login.
    # - :published_password - the password is the published default and did not
    #   come from ERROR_DASHBOARD_PASSWORD. Setting that variable, even to the
    #   default, is a deliberate choice (the live demo runs that way). It has to
    #   be THAT variable: setting only ERROR_DASHBOARD_USER used to leave the
    #   password on the published default, and an initializer can hardcode it.
    #
    # Both compare values the way the login does, with to_s: a Symbol holding the
    # published password logs in just the same.
    #
    # @return [Symbol, nil]
    def credentials_problem
      return :blank if self.class.blank_credential?(dashboard_username) ||
                       self.class.blank_credential?(dashboard_password)

      if dashboard_password.to_s == DEFAULT_DASHBOARD_PASSWORD &&
         ENV["ERROR_DASHBOARD_PASSWORD"] != DEFAULT_DASHBOARD_PASSWORD
        return :published_password
      end

      nil
    end

    # True for a credential that cannot be a secret: nil, empty, or only
    # whitespace, including Unicode whitespace such as a no-break space, which
    # String#strip leaves in place. The boot check and the login both use it.
    #
    # @return [Boolean]
    def self.blank_credential?(value)
      value.to_s.blank?
    end

    # Check if basic auth is active with blank credentials or the published
    # default password (see #credentials_problem)
    #
    # Basic auth is active whenever authenticate_with is falsy, not only nil:
    # the login falls back to it for `false` too, which is what
    # `Rails.env.production? && -> { ... }` evaluates to in staging.
    #
    # @return [Boolean]
    def default_credentials?
      !authenticate_with && !credentials_problem.nil?
    end

    # True where default_credentials? has to stop the dashboard: anywhere that is
    # not local development or test. The boot check and the login both use it,
    # so the login still refuses when the boot check was skipped.
    #
    # @return [Boolean]
    def refuse_default_credentials?
      return false unless default_credentials?
      return false unless defined?(Rails) && Rails.respond_to?(:env)

      !Rails.env.development? && !Rails.env.test?
    end

    # One warning per blank credential, naming where the blank came from: an
    # environment variable that is set but empty, or the initializer.
    #
    # @return [Array<String>]
    private def blank_credential_warnings
      {
        "ERROR_DASHBOARD_USER" => [ :dashboard_username, dashboard_username ],
        "ERROR_DASHBOARD_PASSWORD" => [ :dashboard_password, dashboard_password ]
      }.filter_map do |variable, (setting, value)|
        next unless self.class.blank_credential?(value)

        if ENV.key?(variable) && ENV[variable].to_s == value.to_s
          "#{variable} is set but empty, so every dashboard login will be denied. " \
            "Unset it to use the development default, or give it a value."
        else
          "config.#{setting} is blank, so every dashboard login will be denied. " \
            "Remove that line from the initializer to use the development default, or give it a value."
        end
      end
    end

    # Resolve the effective issue tracker provider (auto-detect from git_repository_url).
    # Linear is never auto-detected (it is not a git forge) — set issue_tracker_provider
    # explicitly.
    #
    # @return [Symbol, nil] :github, :gitlab, :codeberg, :linear, or nil
    def effective_issue_tracker_provider
      return issue_tracker_provider&.to_sym if issue_tracker_provider.present?
      return nil if git_repository_url.blank?

      case git_repository_url
      when /github\.com/i then :github
      when /gitlab\.com/i then :gitlab
      when /codeberg\.org/i then :codeberg
      when /gitea\./i, /forgejo\./i then :codeberg # Gitea/Forgejo instances use same API
      end
    end

    # Resolve the effective issue tracker repository ("owner/repo", or Linear team key)
    #
    # @return [String, nil] "owner/repo", Linear team key, or nil
    def effective_issue_tracker_repo
      return issue_tracker_repo if issue_tracker_repo.present?
      # A git URL can never yield a Linear team key — require explicit config
      return nil if effective_issue_tracker_provider == :linear
      return nil if git_repository_url.blank?

      # owner/repo from the normalized URL, so ".git", ".git/" and trailing
      # slashes all name the same repository the View Source links use
      url = Services::RepositoryUrl.normalize(git_repository_url)
      url.match(%r{[:/]([^/]+/[^/]+)\z})&.[](1)
    end

    # Resolve the issue tracker API token (supports string or lambda)
    #
    # @return [String, nil] The resolved token value
    def effective_issue_tracker_token
      return nil if issue_tracker_token.nil?
      issue_tracker_token.respond_to?(:call) ? issue_tracker_token.call : issue_tracker_token
    rescue => e
      nil
    end

    # Resolve the effective API base URL for the issue tracker
    #
    # @return [String] API base URL
    def effective_issue_tracker_api_url
      return issue_tracker_api_url if issue_tracker_api_url.present?

      case effective_issue_tracker_provider
      when :github then "https://api.github.com"
      when :gitlab then "https://gitlab.com/api/v4"
      when :codeberg then "https://codeberg.org/api/v1"
      when :linear then "https://api.linear.app/graphql"
      end
    end

    # Whether the dashboard can show AI Help controls.
    #
    # @return [Boolean]
    def llm_configured?
      effective_llm_provider.present? && effective_llm_api_key.present?
    end

    # Resolve the configured LLM provider.
    #
    # @return [Symbol, nil] :openai, :anthropic, or nil
    def effective_llm_provider
      provider = llm_provider.presence
      provider&.to_sym
    end

    # Resolve the configured LLM API key (supports string or lambda).
    #
    # @return [String, nil]
    def effective_llm_api_key
      return nil if llm_api_key.nil?
      llm_api_key.respond_to?(:call) ? llm_api_key.call : llm_api_key
    rescue => e
      nil
    end

    # Resolve the configured model with provider-specific defaults.
    #
    # @return [String, nil]
    def effective_llm_model
      return llm_model if llm_model.present?

      case effective_llm_provider
      when :openai then "gpt-5"
      when :anthropic then "claude-sonnet-4-20250514"
      end
    end

    # Detect the engine's mount path from the host app routes.
    # Falls back to "/red" if detection fails.
    #
    # @return [String] The mount path (e.g. "/red", "/admin/red", "/error_dashboard")
    def engine_mount_path
      @engine_mount_path ||= detect_engine_mount_path
    end

    # Get the effective user model (auto-detected if not configured)
    #
    # @return [String, nil] User model class name
    def effective_user_model
      return @user_model if @user_model.present?

      RailsErrorDashboard::Helpers::UserModelDetector.detect_user_model
    end

    # Get the effective total users count (auto-detected if not configured)
    # Caches the result for 5 minutes to avoid repeated queries
    #
    # @return [Integer, nil] Total users count
    def effective_total_users
      return @total_users_for_impact if @total_users_for_impact.present?

      # Cache auto-detected value for 5 minutes
      @total_users_cache ||= {}
      cache_key = :auto_detected_count
      cached_at = @total_users_cache[:cached_at]

      if cached_at && (Time.current - cached_at) < 300 # 5 minutes
        return @total_users_cache[cache_key]
      end

      count = RailsErrorDashboard::Helpers::UserModelDetector.detect_total_users

      @total_users_cache[cache_key] = count
      @total_users_cache[:cached_at] = Time.current

      count
    end

    # Clear the total users cache
    def clear_total_users_cache!
      @total_users_cache = {}
    end

    # Detect where the engine is mounted in the host app's routes.
    # @return [String] mount path (default: "/red")
    # Extracted so specs can simulate the gem's absence. rack-attack is in the
    # dev bundle (so specs can drive the real middleware), which means
    # ::Rack::Attack is always defined during the suite and absence can no
    # longer be produced by simply not requiring it.
    def rack_attack_defined?
      defined?(::Rack::Attack) ? true : false
    end

    def detect_engine_mount_path
      return "/red" unless defined?(Rails) && Rails.application

      Rails.application.routes.routes.each do |route|
        app = route.app
        app = app.app if app.respond_to?(:app)
        if app == RailsErrorDashboard::Engine || (app.is_a?(Class) && app <= RailsErrorDashboard::Engine)
          path = route.path.spec.to_s.sub("(.:format)", "").chomp("/")
          return path if path.present?
        end
      rescue => e
        next
      end

      "/red"
    rescue => e
      "/red"
    end
  end
end
