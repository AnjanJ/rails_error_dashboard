require "rails_error_dashboard/version"
require "rails_error_dashboard/engine"
require "rails_error_dashboard/i18n_store"
require "rails_error_dashboard/current"
require "rails_error_dashboard/translation"
require "rails_error_dashboard/configuration_error"
require "rails_error_dashboard/deprecation"
require "rails_error_dashboard/test_error"
require "rails_error_dashboard/configuration"
require "rails_error_dashboard/logger"
require "rails_error_dashboard/manual_error_reporter"
require "rails_error_dashboard/webhooks"

# Required dependencies
require "pagy"
require "groupdate"

# Optional dependencies — features degrade gracefully without these
begin; require "browser"; rescue LoadError; end
begin; require "httparty"; rescue LoadError; end
begin; require "chartkick"; rescue LoadError; end
begin; require "turbo-rails"; rescue LoadError; end


# Core library files
require "rails_error_dashboard/value_objects/error_context"
require "rails_error_dashboard/value_objects/llm_call_event"
require "rails_error_dashboard/value_objects/occurrence_snapshot"
require "rails_error_dashboard/integrations/o_tel"
require "rails_error_dashboard/integrations/tracer"
require "rails_error_dashboard/integrations/llm_span_processor"
require "rails_error_dashboard/integrations/llm_middleware"
require "rails_error_dashboard/helpers/user_model_detector"
require "rails_error_dashboard/services/llm_cost_estimator"
require "rails_error_dashboard/services/platform_detector"
require "rails_error_dashboard/services/backtrace_parser"
require "rails_error_dashboard/services/similarity_calculator"
require "rails_error_dashboard/services/cascade_detector"
require "rails_error_dashboard/services/baseline_calculator"
require "rails_error_dashboard/services/baseline_alert_throttler"
require "rails_error_dashboard/services/pattern_detector"
require "rails_error_dashboard/services/error_normalizer"
require "rails_error_dashboard/services/exception_filter"
require "rails_error_dashboard/services/error_hash_generator"
require "rails_error_dashboard/services/error_notification_dispatcher"
require "rails_error_dashboard/services/localized_time_formatter"
require "rails_error_dashboard/services/notification_helpers"
require "rails_error_dashboard/services/slack_payload_builder"
require "rails_error_dashboard/services/discord_payload_builder"
require "rails_error_dashboard/services/telegram_payload_builder"
require "rails_error_dashboard/services/pagerduty_payload_builder"
require "rails_error_dashboard/services/webhook_payload_builder"
require "rails_error_dashboard/services/baseline_alert_payload_builder"
require "rails_error_dashboard/services/backtrace_processor"
require "rails_error_dashboard/services/severity_classifier"
require "rails_error_dashboard/services/priority_score_calculator"
require "rails_error_dashboard/services/error_broadcaster"
require "rails_error_dashboard/services/live_stream_token"
require "rails_error_dashboard/services/analytics_cache_manager"
require "rails_error_dashboard/services/pearson_correlation"
require "rails_error_dashboard/services/statistical_classifier"
require "rails_error_dashboard/services/source_code_reader"
require "rails_error_dashboard/services/git_blame_reader"
require "rails_error_dashboard/services/git_head_reader"
require "rails_error_dashboard/services/solid_queue_config_check"
require "rails_error_dashboard/services/repository_url"
require "rails_error_dashboard/services/github_link_generator"
require "rails_error_dashboard/services/cause_chain_extractor"
require "rails_error_dashboard/services/environment_snapshot"
require "rails_error_dashboard/services/system_health_snapshot"
require "rails_error_dashboard/services/encoding_sanitizer"
require "rails_error_dashboard/services/stored_time"
require "rails_error_dashboard/services/capture_limits"
require "rails_error_dashboard/services/capture_write_guard"
require "rails_error_dashboard/services/capture_failure_log"
require "rails_error_dashboard/services/sensitive_data_filter"
require "rails_error_dashboard/services/url_safety"
require "rails_error_dashboard/services/notification_throttler"
require "rails_error_dashboard/services/breadcrumb_collector"
require "rails_error_dashboard/services/n_plus_one_detector"
require "rails_error_dashboard/services/curl_generator"
require "rails_error_dashboard/services/rspec_generator"
require "rails_error_dashboard/services/markdown_error_formatter"
require "rails_error_dashboard/services/llm_client"
require "rails_error_dashboard/services/issue_tracker_client"
require "rails_error_dashboard/services/github_issue_client"
require "rails_error_dashboard/services/gitlab_issue_client"
require "rails_error_dashboard/services/codeberg_issue_client"
require "rails_error_dashboard/services/linear_issue_client"
require "rails_error_dashboard/services/storm_protection/circuit_breaker"
require "rails_error_dashboard/services/storm_protection/fingerprint_buckets"
require "rails_error_dashboard/services/storm_protection/count_buffer"
require "rails_error_dashboard/services/storm_protection/gate"
require "rails_error_dashboard/services/database_health_inspector"
require "rails_error_dashboard/services/cache_analyzer"
require "rails_error_dashboard/services/llm_summary"
require "rails_error_dashboard/services/variable_serializer"
require "rails_error_dashboard/services/local_variable_capturer"
require "rails_error_dashboard/services/swallowed_exception_tracker"
require "rails_error_dashboard/services/rack_attack_tracker"
require "rails_error_dashboard/services/webhook_signer"
require "rails_error_dashboard/services/webhook_delivery"
require "rails_error_dashboard/services/telegram_delivery"
require "rails_error_dashboard/services/resolution_callbacks"
require "rails_error_dashboard/services/missing_translation_tracker"
require "rails_error_dashboard/services/missing_translation_handler"
require "rails_error_dashboard/services/active_storage_probe"
require "rails_error_dashboard/services/ai_agent_classifier"
require "rails_error_dashboard/services/crash_capture"
require "rails_error_dashboard/services/diagnostic_dump_generator"
require "rails_error_dashboard/services/coverage_tracker"
require "rails_error_dashboard/services/digest_builder"
require "rails_error_dashboard/queries/latest_group_by_type"
require "rails_error_dashboard/queries/user_impact_summary"
require "rails_error_dashboard/queries/storm_history"
require "rails_error_dashboard/subscribers/breadcrumb_subscriber"
require "rails_error_dashboard/subscribers/rack_attack_subscriber"
require "rails_error_dashboard/subscribers/action_cable_subscriber"
require "rails_error_dashboard/subscribers/active_storage_subscriber"
require "rails_error_dashboard/subscribers/llm_call_subscriber"
require "rails_error_dashboard/subscribers/issue_tracker_subscriber"
require "rails_error_dashboard/queries/co_occurring_errors"
require "rails_error_dashboard/queries/action_cable_summary"
require "rails_error_dashboard/queries/active_storage_summary"
require "rails_error_dashboard/queries/error_cascades"
require "rails_error_dashboard/queries/baseline_stats"
require "rails_error_dashboard/queries/platform_comparison"
require "rails_error_dashboard/queries/user_emails"
require "rails_error_dashboard/queries/error_correlation"
require "rails_error_dashboard/commands/record_occurrence_context"
require "rails_error_dashboard/commands/log_error"
require "rails_error_dashboard/commands/resolve_error"
require "rails_error_dashboard/commands/create_issue"
require "rails_error_dashboard/commands/link_existing_issue"
require "rails_error_dashboard/commands/counter_rows"
require "rails_error_dashboard/commands/flush_storm_counts"
require "rails_error_dashboard/commands/backfill_environments"
require "rails_error_dashboard/services/issue_body_formatter"
require "rails_error_dashboard/commands/batch_resolve_errors"
require "rails_error_dashboard/commands/batch_delete_errors"
require "rails_error_dashboard/commands/assign_error"
require "rails_error_dashboard/commands/unassign_error"
require "rails_error_dashboard/commands/update_error_priority"
require "rails_error_dashboard/commands/snooze_error"
require "rails_error_dashboard/commands/unsnooze_error"
require "rails_error_dashboard/commands/mute_error"
require "rails_error_dashboard/commands/unmute_error"
require "rails_error_dashboard/commands/batch_mute_errors"
require "rails_error_dashboard/commands/batch_unmute_errors"
require "rails_error_dashboard/commands/update_error_status"
require "rails_error_dashboard/commands/add_error_comment"  # Used internally by workflow commands (snooze, mute, status changes)
require "rails_error_dashboard/commands/increment_cascade_detection"
require "rails_error_dashboard/commands/calculate_cascade_probability"
require "rails_error_dashboard/commands/find_or_increment_error"
require "rails_error_dashboard/commands/find_or_create_application"
require "rails_error_dashboard/commands/upsert_cascade_pattern"
require "rails_error_dashboard/commands/upsert_baseline"
require "rails_error_dashboard/commands/flush_swallowed_exceptions"
require "rails_error_dashboard/commands/flush_rack_attack_events"
require "rails_error_dashboard/commands/flush_missing_translations"
require "rails_error_dashboard/commands/scrub_invalid_encoding"
require "rails_error_dashboard/commands/backfill_resolved_at"
require "rails_error_dashboard/queries/uninstall_plan"
require "rails_error_dashboard/commands/drop_all_tables"
require "rails_error_dashboard/queries/errors_list"
# Before the queries that use it: window volume is shared by dashboard and
# analytics, and both would otherwise rescue a NameError into a silent zero.
require "rails_error_dashboard/queries/event_volume"
require "rails_error_dashboard/queries/dashboard_stats"
require "rails_error_dashboard/queries/analytics_stats"
require "rails_error_dashboard/queries/filter_options"
require "rails_error_dashboard/queries/similar_errors"
require "rails_error_dashboard/queries/recurring_issues"
require "rails_error_dashboard/queries/unresolved_twin"
require "rails_error_dashboard/queries/mttr_stats"
require "rails_error_dashboard/queries/critical_alerts"
require "rails_error_dashboard/queries/deprecation_warnings"
require "rails_error_dashboard/queries/n_plus_one_summary"
require "rails_error_dashboard/queries/cache_health_summary"
require "rails_error_dashboard/queries/job_health_summary"
require "rails_error_dashboard/queries/database_health_summary"
require "rails_error_dashboard/queries/swallowed_exception_summary"
require "rails_error_dashboard/queries/rack_attack_summary"
require "rails_error_dashboard/queries/health_status"
require "rails_error_dashboard/queries/missing_translation_summary"
require "rails_error_dashboard/queries/boot_errors"
require "rails_error_dashboard/queries/llm_health_summary"
require "rails_error_dashboard/queries/release_timeline"
require "rails_error_dashboard/error_reporter"
require "rails_error_dashboard/middleware/error_catcher"
require "rails_error_dashboard/middleware/rate_limiter"
require "rails_error_dashboard/middleware/dashboard_session"

# Plugin system
require "rails_error_dashboard/plugin"
require "rails_error_dashboard/plugin_registry"

module RailsErrorDashboard
  class << self
    attr_writer :configuration

    # Get or initialize configuration
    def configuration
      @configuration ||= Configuration.new
    end

    # Configure the gem
    def configure
      yield(configuration)
    end

    # Reset configuration to defaults
    def reset_configuration!
      @configuration = Configuration.new
    end
  end

  # The commit this process is running, read from .git once and remembered.
  #
  # LogError stamps every error with a SHA. When neither config.git_sha nor a
  # platform ENV variable supplies one it used to run `git rev-parse` in a
  # subprocess PER CAPTURED ERROR. The answer cannot change while the process
  # lives, so it is resolved once (the engine does it at boot, so normally
  # not even the first capture pays for it) and nil is remembered too: an app
  # with no repository must not go looking again for every error.
  #
  # @return [String, nil] short SHA
  def self.detected_git_sha
    return @detected_git_sha if defined?(@detected_git_sha)

    @detected_git_sha = begin
      Services::GitHeadReader.call(defined?(Rails) && Rails.respond_to?(:root) ? Rails.root : nil)
    rescue => e
      RailsErrorDashboard::Logger.debug("Could not detect git SHA: #{e.class}: #{e.message}")
      nil
    end
  end

  # Forget the memo (specs).
  def self.reset_detected_git_sha!
    remove_instance_variable(:@detected_git_sha) if defined?(@detected_git_sha)
  end

  # The name errors are filed under: config.application_name, then the
  # APPLICATION_NAME variable, then the Rails app's module name. Capture, the
  # storm and event flushers, the crash import, the diagnostic dumps and the
  # backfill all use this one chain, or the same app's rows end up under two
  # Applications, or under none. The storm and burst messages, the tracer and
  # the dashboard name the app with it too (hardening-1-0-rc2/REQ-112).
  #
  # @return [String]
  def self.resolved_application_name
    configuration.application_name.presence ||
      ENV["APPLICATION_NAME"].presence ||
      (defined?(Rails) && Rails.application&.class&.module_parent_name) ||
      "Rails Application"
  end

  # Register a plugin
  # @param plugin [Plugin] The plugin instance to register
  # @return [Boolean] True if registered successfully, false otherwise
  def self.register_plugin(plugin)
    PluginRegistry.register(plugin)
  end

  # Unregister a plugin by name
  # @param plugin_name [String] The name of the plugin to unregister
  def self.unregister_plugin(plugin_name)
    PluginRegistry.unregister(plugin_name)
  end

  # Get all registered plugins
  # @return [Array<Plugin>] List of registered plugins
  def self.plugins
    PluginRegistry.plugins
  end

  # Register a callback for when any error is logged
  # @param block [Proc] The callback to execute, receives error_log as parameter
  # @example
  #   RailsErrorDashboard.on_error_logged do |error_log|
  #     puts "Error logged: #{error_log.error_type}"
  #   end
  def self.on_error_logged(&block)
    configuration.notification_callbacks[:error_logged] << block if block_given?
  end

  # Register a callback for when a critical error is logged
  # @param block [Proc] The callback to execute, receives error_log as parameter
  # @example
  #   RailsErrorDashboard.on_critical_error do |error_log|
  #     PagerDuty.trigger(error_log)
  #   end
  def self.on_critical_error(&block)
    configuration.notification_callbacks[:critical_error] << block if block_given?
  end

  # Register a callback for when an error is resolved
  # @param block [Proc] The callback to execute, receives error_log as parameter
  # @example
  #   RailsErrorDashboard.on_error_resolved do |error_log|
  #     Slack.notify("Error #{error_log.id} resolved")
  #   end
  def self.on_error_resolved(&block)
    configuration.notification_callbacks[:error_resolved] << block if block_given?
  end

  # Add a custom breadcrumb to the current request's trail
  # No-ops if breadcrumbs are disabled or no buffer is initialized.
  # @param message [String] Human-readable description
  # @param metadata [Hash, nil] Optional key-value pairs
  # @example
  #   RailsErrorDashboard.add_breadcrumb("checkout started", { cart_id: 123 })
  def self.add_breadcrumb(message, metadata = nil)
    return unless configuration.enable_breadcrumbs
    Services::BreadcrumbCollector.add("custom", message, metadata: metadata)
  end
end
