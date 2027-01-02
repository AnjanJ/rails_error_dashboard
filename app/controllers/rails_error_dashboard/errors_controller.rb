# frozen_string_literal: true

module RailsErrorDashboard
  class ErrorsController < ApplicationController
    # Authentication is declared once, on ApplicationController, and prepended.
    # Re-declaring it here moved it to the END of the chain, behind the CSRF check.
    before_action :set_application_context
    before_action :check_default_credentials
    before_action :load_storm_banner, except: :live_streams
    before_action :drop_nested_text, only: %i[resolve assign snooze mute update_status link_issue batch_action create_diagnostic_dump]
    before_action :refuse_nul_in_form, only: %i[resolve assign snooze mute update_status link_issue batch_action create_diagnostic_dump]
    before_action :refuse_nul_in_filter, only: :index
    around_action :refuse_text_over_limit, only: %i[resolve snooze mute update_status link_issue batch_action create_diagnostic_dump]

    # Longest name the actor columns take: MySQL's limit for a string column,
    # and a comment's for its author. A longer one is cut, as an assignee's is.
    ACTOR_NAME_LIMIT = 255

    # Longest text each form takes, in characters (hardening-1-0-rc2/REQ-141):
    # the forms stop there, and refuse_text_over_limit refuses what comes past
    # them. A reason or a comment is stored in an ErrorComment, 10,000 at most,
    # after the words the command puts before it, so the longest of those comes
    # off. 16,000 four-byte characters fit MySQL's 65,535-byte text column.
    #
    # A lambda is what the field's column holds on this database: 255 on MySQL,
    # nil for no limit on PostgreSQL and SQLite. Its form has no maxlength,
    # which cuts a pasted link without a word, and half a link is wrong.
    COMMENT_LIMIT = 10_000
    TEXT_LIMITS = {
      "resolve" => { resolution_reference: -> { ErrorLog.columns_hash["resolution_reference"]&.limit }, resolution_comment: 16_000 },
      "snooze" => { reason: COMMENT_LIMIT - "Snoozed for #{Commands::SnoozeError::MAX_SNOOZE_HOURS} hours: ".length },
      "mute" => { reason: COMMENT_LIMIT - "Muted notifications: ".length },
      "update_status" => { comment: COMMENT_LIMIT - "Status changed to in_progress: ".length },
      "link_issue" => { issue_url: -> { ErrorLog.columns_hash["external_issue_url"]&.limit } },
      "create_diagnostic_dump" => { note: -> { DiagnosticDump.columns_hash["note"]&.limit } }
    }.freeze

    # The fields above that are stored in a comment.
    COMMENT_FIELDS = %i[reason comment].freeze

    # Every text field of the forms, and the key of its name in a message.
    TEXT_FIELDS = {
      reason: :reason,
      comment: :comment,
      resolution_comment: :resolution_comment,
      resolution_reference: :resolution_reference,
      issue_url: :issue_url,
      note: :note,
      resolved_by_name: :name,
      muted_by: :name,
      assigned_to: :assigned_to
    }.freeze

    # A flash is kept in the session, by default a cookie of 4 KB, and a
    # reason in one can repeat a stored link of any length.
    MAX_FLASH_REASON = 500

    FILTERABLE_PARAMS = %i[
      error_type
      unresolved
      platform
      environment
      application_id
      search
      severity
      timeframe
      frequency
      status
      assigned_to
      assignee_name
      priority_level
      hide_snoozed
      hide_muted
      reopened
      user_id
      app_version
      git_sha
      sort_by
      sort_direction
    ].freeze

    # Batch action param => the key naming its outcome. English happens to form
    # all four by adding "d"/"ed"; most languages do not, so each outcome is
    # named rather than derived from the param.
    BATCH_OUTCOMES = {
      "resolve" => "resolved",
      "mute" => "muted",
      "unmute" => "unmuted",
      "delete" => "deleted"
    }.freeze

    # Named once: the check and the message that reports it were both writing
    # 4000, and the copy that drifts is the one the user reads.
    AI_HELP_QUESTION_LIMIT = 4000

    # Cached in place of nil when the issue tracker has nothing to say, so that
    # "nothing" is remembered for the TTL like any other answer.
    NO_PLATFORM_DATA = "none"

    # Past any real page, and small enough that its OFFSET fits every database.
    MAX_COUNTLESS_PAGE = 1_000_000_000

    # The initializer every "not enabled" notice points at. A path, not prose.
    INITIALIZER_PATH = "config/initializers/rails_error_dashboard.rb"

    def overview
      # Get dashboard stats using Query (pass application filter)
      @stats = Queries::DashboardStats.call(application_id: @current_application_id)

      # Get platform health summary (if enabled, pass application filter)
      if RailsErrorDashboard.configuration.enable_platform_comparison
        comparison = Queries::PlatformComparison.new(days: 7, application_id: @current_application_id)
        @platform_health = comparison.platform_health_summary
        @platform_scores = comparison.platform_stability_scores
      else
        @platform_health = {}
        @platform_scores = {}
      end

      # Get correlation summary (if enabled, pass application filter)
      if RailsErrorDashboard.configuration.enable_error_correlation
        correlation = Queries::ErrorCorrelation.new(days: 7, application_id: @current_application_id)
        @problematic_releases = correlation.problematic_releases.first(3)
        @time_correlated_errors = correlation.time_correlated_errors.first(3)
        @multi_error_users = correlation.multi_error_users(min_error_types: 2, emails_for: 5).first(5)
      else
        @problematic_releases = []
        @time_correlated_errors = []
        @multi_error_users = []
      end

      # Get critical alerts using Query
      # Loaded here: the view asks whether there are any, for the first and for
      # how many, which was three queries on the relation.
      @critical_alerts = Queries::CriticalAlerts.call(application_id: @current_application_id).to_a
    end

    def index
      # Use Query to get filtered errors. Each row's application is preloaded
      # exactly when the list has a column for it: a preload the page doesn't
      # read is as much a finding for a host's Bullet as a load per row.
      errors_query = Queries::ErrorsList.call(filter_params)
      errors_query = errors_query.includes(:application) if show_application_column?

      @pagy, @errors = paginate_errors(errors_query)

      # Get dashboard stats using Query (pass application filter)
      @stats = Queries::DashboardStats.call(application_id: @current_application_id)

      # Which Turbo streams this page listens to: its application's (or the
      # global ones), and new-row prepends only when a new row belongs on top.
      @live_streams = Services::ErrorBroadcaster.streams_for_view(
        application_id: @current_application_id,
        filtered: live_prepend_unsafe?
      )
      # Where the page renews them: this list's own query string, unchanged,
      # so the renewal sees exactly the params this page saw.
      @live_renew_url = [ live_streams_errors_path, request.query_string.presence ].compact.join("?")

      # Get filter options using Query (pass application filter)
      filter_options = Queries::FilterOptions.call(application_id: @current_application_id)
      @error_types = filter_options[:error_types]
      @platforms = filter_options[:platforms]
      @environments = filter_options[:environments]
      @assignees = filter_options[:assignees]
    end

    # Fresh live-update tokens for an open error list, before its current ones
    # expire. The layout's renewal script calls this with the list's own query
    # string, so streams_for_view returns the same streams the page has.
    #
    # Behind the dashboard's authentication like every page, which is the
    # point: a viewer who can no longer open the dashboard can no longer renew,
    # and their live feed ends when its tokens expire.
    def live_streams
      response.headers["Cache-Control"] = "no-store"
      return head(:not_found) unless Services::ErrorBroadcaster.available?

      streams = Services::ErrorBroadcaster.streams_for_view(
        application_id: @current_application_id,
        filtered: live_prepend_unsafe?
      )
      tokens = streams.transform_values { |stream| Services::LiveStreamToken.issue(stream) }
      return head(:service_unavailable) if tokens.value?(nil)

      render json: { tokens: tokens }
    end

    def show
      # Eagerly load the comments: the audit trail (workflow comments from
      # snooze/mute/status changes), which the discussion card lists. The
      # cascade patterns are not preloaded: the cascades card reads them
      # through Queries::ErrorCascades, and nothing read the preloaded ones
      # (hardening-1-0-rc2/REQ-96).
      @error = ErrorLog.includes(:comments).find(params[:id])
      # An array: the formatter and two partials each ask whether there are
      # any, which on a relation is a query apiece.
      @related_errors = @error.related_errors(limit: 5, application_id: @current_application_id).to_a
      @error_markdown = Services::MarkdownErrorFormatter.call(@error, related_errors: @related_errors)

      # ?occurrence=ID: the context cards show that occurrence's stored context
      @occurrence_context = find_occurrence_context(@error)
      @snapshot = @occurrence_context ? ValueObjects::OccurrenceSnapshot.build(@error, @occurrence_context) : @error
      @captured_occurrences = captured_occurrences(@error)

      # Fetch platform issue state and comments if linked
      @platform_issue = fetch_platform_issue(@error)
      @platform_comments = fetch_platform_comments(@error)

      # Dispatch plugin event for error viewed
      RailsErrorDashboard::PluginRegistry.dispatch(:on_error_viewed, @error)
    end

    def resolve
      name, verified = recorded_actor(params[:resolved_by_name])
      @error = Commands::ResolveError.call(
        params[:id],
        resolved_by_name: name,
        resolved_by_verified: verified,
        resolution_comment: params[:resolution_comment],
        resolution_reference: params[:resolution_reference]
      )

      redirect_to error_path(@error, **app_context_params)
    end

    # Phase 3: Workflow Integration Actions (via Commands)

    def assign
      result = Commands::AssignError.call(params[:id], assigned_to: params[:assigned_to])
      unless result[:success]
        flash[:alert] = result[:reason] == :open_duplicate ? open_duplicate_alert(result[:open_error]) : red_t("red.flash.assign.blank")
      end
      redirect_to error_path(result[:error], **app_context_params)
    end

    def unassign
      @error = Commands::UnassignError.call(params[:id])
      redirect_to error_path(@error, **app_context_params)
    end

    def update_priority
      result = Commands::UpdateErrorPriority.call(params[:id], priority_level: params[:priority_level])
      flash[:alert] = red_t("red.flash.priority.invalid") unless result[:success]
      redirect_to error_path(result[:error], **app_context_params)
    end

    def snooze
      # The raw value, not to_i: "abc".to_i is 0 and a nested parameter has no
      # to_i at all. The command decides what a number of hours is.
      result = Commands::SnoozeError.call(params[:id], hours: params[:hours], reason: params[:reason],
                                                        actor_name: dashboard_actor_name)
      unless result[:success]
        flash[:alert] = red_t("red.flash.snooze.invalid_hours", max: red_number(Commands::SnoozeError::MAX_SNOOZE_HOURS))
      end
      redirect_to error_path(result[:error], **app_context_params)
    end

    def unsnooze
      @error = Commands::UnsnoozeError.call(params[:id])
      redirect_to error_path(@error, **app_context_params)
    end

    def mute
      name, verified = recorded_actor(params[:muted_by])
      @error = Commands::MuteError.call(params[:id], muted_by: name, muted_by_verified: verified, reason: params[:reason])
      redirect_to error_path(@error, **app_context_params)
    end

    def unmute
      @error = Commands::UnmuteError.call(params[:id])
      redirect_to error_path(@error, **app_context_params)
    end

    def update_status
      # The status form asks for no name: only dashboard_actor's is recorded.
      name, verified = recorded_actor(nil)
      result = Commands::UpdateErrorStatus.call(params[:id], status: params[:status], comment: params[:comment],
                                                actor_name: name, actor_verified: verified)
      error = result[:error]

      # The command refuses some transitions; saying nothing made a refused
      # change look like a successful one.
      if result[:success]
        flash[:notice] = red_t("red.flash.status.updated", status: status_flash_label(error.status))
      elsif result[:reason] == :open_duplicate
        flash[:alert] = open_duplicate_alert(result[:open_error])
      elsif result[:reason] == :invalid_transition
        flash[:alert] = red_t("red.flash.status.invalid_transition",
                              from: status_flash_label(error.status), to: status_flash_label(params[:status]))
      else
        flash[:alert] = red_t("red.flash.status.unknown")
      end
      redirect_to error_path(error, **app_context_params)
    end

    def create_issue
      dashboard_url = error_url(params[:id])
      result = Commands::CreateIssue.call(params[:id], dashboard_url: dashboard_url)

      if result[:success]
        flash[:notice] = red_t("red.flash.issue.created")
        flash[:new_issue_url] = result[:issue_url]
      else
        flash[:alert] = red_t("red.flash.issue.create_failed", reason: result[:error].to_s.truncate(MAX_FLASH_REASON))
      end
      redirect_to error_path(params[:id], anchor: "issue-tracking", **app_context_params)
    end

    def link_issue
      result = Commands::LinkExistingIssue.call(params[:id], issue_url: params[:issue_url])

      if result[:success]
        flash[:notice] = red_t("red.flash.issue.linked")
      else
        flash[:alert] = red_t("red.flash.issue.link_failed", reason: result[:error])
      end
      redirect_to error_path(params[:id], anchor: "issue-tracking", **app_context_params)
    end

    def ai_help
      unless RailsErrorDashboard.configuration.llm_configured?
        render json: { error: red_t("red.flash.ai_help.not_configured") }, status: :not_found
        return
      end

      question = params[:question].to_s.strip
      if question.blank?
        render json: { error: red_t("red.flash.ai_help.blank_question") }, status: :unprocessable_entity
        return
      end

      if question.length > AI_HELP_QUESTION_LIMIT
        render json: {
          error: red_t("red.flash.ai_help.question_too_long",
                       limit: red_number(AI_HELP_QUESTION_LIMIT))
        }, status: :unprocessable_entity
        return
      end

      error = ErrorLog.find(params[:id])
      related_errors = error.related_errors(limit: 5, application_id: @current_application_id).to_a
      context = Services::MarkdownErrorFormatter.call(error, related_errors: related_errors)

      response.headers["Content-Type"] = "text/event-stream"
      response.headers["Cache-Control"] = "no-cache"
      response.headers["X-Accel-Buffering"] = "no"
      # Rack::ETag reads a whole body to digest it unless the response has a
      # validator. On Rails 7.2 it takes this one for an array: the answer came
      # in one piece, and the server then read the body again, which sent the
      # question to the provider twice.
      response.headers["Last-Modified"] = Time.now.httpdate

      self.response_body = Enumerator.new do |stream|
        begin
          result = Services::LlmClient.stream(error: error, question: question, context: context) do |text|
            stream << sse_event("chunk", text: text)
          end
          stream << sse_event("done", result)
        rescue Services::LlmClient::ConfigurationError, Services::LlmClient::RequestError => e
          stream << sse_event("error", error: e.message)
        end
      end
    end

    def analytics
      days = days_param(default: 30)
      @days = days

      # Use Query to get analytics data (pass application filter)
      analytics = Queries::AnalyticsStats.call(days, application_id: @current_application_id)

      @error_stats = analytics[:error_stats]
      @errors_over_time = analytics[:errors_over_time]
      @errors_by_type = analytics[:errors_by_type]
      @errors_by_platform = analytics[:errors_by_platform]
      @errors_by_environment = analytics[:errors_by_environment]
      @errors_by_hour = analytics[:errors_by_hour]
      @top_users = analytics[:top_users]
      @resolution_rate = analytics[:resolution_rate]

      # Get recurring issues data (pass application filter)
      recurring = Queries::RecurringIssues.call(days, application_id: @current_application_id)
      @recurring_data = recurring

      # Get release correlation data (pass application filter)
      correlation = Queries::ErrorCorrelation.new(days: days, application_id: @current_application_id)
      @errors_by_version = correlation.errors_by_version
      @problematic_releases = correlation.problematic_releases
      @release_comparison = calculate_release_comparison

      # Get MTTR data (pass application filter)
      mttr_data = Queries::MttrStats.call(days, application_id: @current_application_id)
      @mttr_stats = mttr_data
      @overall_mttr = mttr_data[:overall_mttr]
      @mttr_by_platform = mttr_data[:mttr_by_platform]
    end

    def platform_comparison
      # Check if feature is enabled
      unless RailsErrorDashboard.configuration.enable_platform_comparison
        flash[:alert] = feature_disabled_message("platform_comparison")
        redirect_to errors_path(**app_context_params)
        return
      end

      days = days_param(default: 7)
      @days = days

      # Use Query to get platform comparison data (pass application filter)
      comparison = Queries::PlatformComparison.new(days: days, application_id: @current_application_id)

      @error_rate_by_platform = comparison.error_rate_by_platform
      @severity_distribution = comparison.severity_distribution_by_platform
      @resolution_times = comparison.resolution_time_by_platform
      @top_errors_by_platform = comparison.top_errors_by_platform
      @stability_scores = comparison.platform_stability_scores
      @cross_platform_errors = comparison.cross_platform_errors
      @daily_trends = comparison.daily_trend_by_platform
      @platform_health = comparison.platform_health_summary
    end

    def batch_action
      error_ids = params[:error_ids] || []
      action_type = params[:action_type]

      result = case action_type
      when "resolve"
        name, verified = recorded_actor(params[:resolved_by_name])
        Commands::BatchResolveErrors.call(
          error_ids,
          resolved_by_name: name,
          resolved_by_verified: verified,
          resolution_comment: params[:resolution_comment]
        )
      when "mute"
        name, verified = recorded_actor(params[:muted_by])
        Commands::BatchMuteErrors.call(error_ids, muted_by: name, muted_by_verified: verified, reason: params[:reason])
      when "unmute"
        Commands::BatchUnmuteErrors.call(error_ids)
      when "delete"
        Commands::BatchDeleteErrors.call(error_ids)
      else
        { success: false, count: 0, errors: [ red_t("red.commands.invalid_action") ] }
      end

      if result[:success]
        # One key per outcome rather than "Successfully #{action_type}d": the
        # original conjugated English past tense by appending a "d" to the raw
        # param, which no other language can be asked to do.
        #
        # An unrecognized action cannot reach here (the case above returns
        # success: false), but the lookup still degrades rather than raising —
        # a flash message is never worth a 500 on the error dashboard.
        outcome = BATCH_OUTCOMES[action_type]
        flash[:notice] = if outcome
          red_tp("red.flash.batch.#{outcome}", count: result[:count])
        else
          red_t("red.commands.invalid_action")
        end
      else
        # A batch command reports a refused write instead of raising it, so the
        # comment refuse_text_over_limit would name is named here.
        field = text_over_limit(stored: true)
        reason = result[:errors].join(", ")
        flash[:alert] = if field
          text_over_limit_alert(field)
        elsif action_type == "delete" && result[:count] > 0
          # Those can't be got back, so the count is said
          # (hardening-1-0-rc2/REQ-157).
          red_tp("red.flash.batch.deleted_before_failure", count: result[:count], reason: reason)
        else
          red_t("red.flash.batch.failed", reason: reason)
        end
      end

      redirect_to errors_path(**app_context_params)
    end

    def correlation
      # Check if feature is enabled
      unless RailsErrorDashboard.configuration.enable_error_correlation
        flash[:alert] = feature_disabled_message("error_correlation")
        redirect_to errors_path(**app_context_params)
        return
      end

      days = days_param(default: 30)
      @days = days
      correlation = Queries::ErrorCorrelation.new(days: days, application_id: @current_application_id)

      @errors_by_version = correlation.errors_by_version
      @errors_by_git_sha = correlation.errors_by_git_sha
      @problematic_releases = correlation.problematic_releases
      # The page lists the first 20 and counts the rest (correlation.html.erb).
      @multi_error_users = correlation.multi_error_users(min_error_types: 2, emails_for: 20)
      @time_correlated_errors = correlation.time_correlated_errors
      @period_comparison = correlation.period_comparison
      @platform_specific_errors = correlation.platform_specific_errors
    end

    def releases
      days = days_param(default: 30)
      @days = days
      result = Queries::ReleaseTimeline.call(days, application_id: @current_application_id)
      all_releases = result[:releases]
      @summary = result[:summary]
      # Taken from every release, before pagination: the summary cards describe
      # the whole period, not the page in view.
      @current_release = all_releases.find { |r| r[:current] }
      @problematic_release_count = all_releases.count { |r| r[:problematic] }

      @pagy, @releases = pagy(:offset, all_releases, limit: per_page_param)
    end

    def storms
      result = Queries::StormHistory.call
      @active_storm = result[:active]
      @storm_events = result[:events]
    end

    def user_impact
      days = days_param(default: 30)
      @days = days
      result = Queries::UserImpactSummary.call(days, application_id: @current_application_id)
      all_entries = result[:entries]
      @summary = result[:summary]

      @pagy, @entries = pagy(:offset, all_entries, limit: per_page_param)
    end

    def deprecations
      unless RailsErrorDashboard.configuration.enable_breadcrumbs
        flash[:alert] = feature_disabled_message("breadcrumbs", plural: true)
        redirect_to errors_path(**app_context_params)
        return
      end

      days = days_param(default: 30)
      @days = days
      result = Queries::DeprecationWarnings.call(days, application_id: @current_application_id)
      all_deprecations = result[:deprecations]

      # Summary stats (computed before pagination)
      @unique_count = all_deprecations.size
      @total_count = all_deprecations.sum { |d| d[:count] }
      @affected_count = all_deprecations.flat_map { |d| d[:error_ids] }.uniq.size

      @pagy, @deprecations = pagy(:offset, all_deprecations, limit: per_page_param)
    end

    def n_plus_one_summary
      unless RailsErrorDashboard.configuration.enable_breadcrumbs
        flash[:alert] = feature_disabled_message("breadcrumbs", plural: true)
        redirect_to errors_path(**app_context_params)
        return
      end

      days = days_param(default: 30)
      @days = days
      result = Queries::NplusOneSummary.call(days, application_id: @current_application_id)
      all_patterns = result[:patterns]

      # Summary stats (computed before pagination)
      @unique_count = all_patterns.size
      @total_count = all_patterns.sum { |p| p[:count] }
      @affected_count = all_patterns.flat_map { |p| p[:error_ids] }.uniq.size

      @pagy, @patterns = pagy(:offset, all_patterns, limit: per_page_param)
    end

    def cache_health_summary
      unless RailsErrorDashboard.configuration.enable_breadcrumbs
        flash[:alert] = feature_disabled_message("breadcrumbs", plural: true)
        redirect_to errors_path(**app_context_params)
        return
      end

      days = days_param(default: 30)
      @days = days
      result = Queries::CacheHealthSummary.call(days, application_id: @current_application_id)
      all_entries = result[:entries]

      # Summary stats (computed before pagination)
      @errors_with_cache = all_entries.size
      non_nil_rates = all_entries.map { |e| e[:hit_rate] }.compact
      @avg_hit_rate = non_nil_rates.any? ? (non_nil_rates.sum / non_nil_rates.size).round(1) : nil
      @total_cache_ops = all_entries.sum { |e| e[:reads] + e[:writes] }

      @pagy, @entries = pagy(:offset, all_entries, limit: per_page_param)
    end

    def job_health_summary
      unless RailsErrorDashboard.configuration.enable_system_health
        flash[:alert] = feature_disabled_message("system_health")
        redirect_to errors_path(**app_context_params)
        return
      end

      days = days_param(default: 30)
      @days = days
      result = Queries::JobHealthSummary.call(days, application_id: @current_application_id)
      all_entries = result[:entries]

      # Summary stats (computed before pagination)
      @errors_with_jobs = all_entries.size
      @total_failed = all_entries.sum { |e| e[:failed] || e[:errored] || 0 }
      @adapters_detected = all_entries.map { |e| e[:adapter] }.uniq

      @pagy, @entries = pagy(:offset, all_entries, limit: per_page_param)
    end

    def database_health_summary
      unless RailsErrorDashboard.configuration.enable_system_health
        flash[:alert] = feature_disabled_message("system_health")
        redirect_to errors_path(**app_context_params)
        return
      end

      days = days_param(default: 30)
      @days = days

      # Live database health (display-time only)
      @live_health = Services::DatabaseHealthInspector.call

      # Separate host vs gem tables from live data
      all_tables = @live_health[:tables] || []
      @host_tables = all_tables.reject { |t| t[:gem_table] }
      @gem_tables = all_tables.select { |t| t[:gem_table] }

      # Historical connection pool stats
      result = Queries::DatabaseHealthSummary.call(days, application_id: @current_application_id)
      all_entries = result[:entries]

      # Summary stats (computed before pagination)
      @errors_with_pool = all_entries.size
      @max_utilization = all_entries.map { |e| e[:utilization] }.max || 0
      @total_dead = all_entries.sum { |e| e[:dead] }
      @total_waiting = all_entries.sum { |e| e[:waiting] }

      @pagy, @entries = pagy(:offset, all_entries, limit: per_page_param)
    end

    def swallowed_exceptions
      unless RailsErrorDashboard.configuration.detect_swallowed_exceptions
        flash[:alert] = feature_disabled_message("swallowed_exceptions")
        redirect_to errors_path(**app_context_params)
        return
      end

      days = days_param(default: 30)
      @days = days
      result = Queries::SwallowedExceptionSummary.call(days, application_id: @current_application_id)
      all_entries = result[:entries]

      # Summary stats (computed before pagination)
      @unique_count = all_entries.size
      @total_rescue_count = all_entries.sum { |e| e[:rescue_count] }
      @total_raise_count = all_entries.sum { |e| e[:raise_count] }

      @pagy, @entries = pagy(:offset, all_entries, limit: per_page_param)
    end

    def rack_attack_summary
      unless RailsErrorDashboard.configuration.enable_rack_attack_tracking
        flash[:alert] = feature_disabled_message("rack_attack", options: "enable_rack_attack_tracking = true", set: true)
        redirect_to errors_path(**app_context_params)
        return
      end

      # Distinguishes "gem not installed" from "installed but no rules matched"
      # in the empty state — both otherwise render an identical blank page.
      @rack_attack_missing = !defined?(::Rack::Attack)

      days = days_param(default: 30)
      @days = days
      result = Queries::RackAttackSummary.call(days, application_id: @current_application_id)
      all_events = result[:events]

      # Summary stats (computed before pagination)
      @unique_rules = all_events.size
      @total_events = all_events.sum { |e| e[:count] }
      @unique_ips = all_events.flat_map { |e| e[:ips] }.uniq.size
      # Events matched by a recognised AI agent. Counts requests, not addresses —
      # one agent rotates through many IPs, so unique_ips overstates it (#170).
      @ai_events = all_events.sum { |e| e[:ai_count].to_i }
      # Counts the tracker's LRU eviction dropped; shown so the totals above are
      # never silently understated.
      @overflow_count = result[:overflow_count].to_i

      @pagy, @events = pagy(:offset, all_events, limit: per_page_param)
    end

    def missing_translations
      unless RailsErrorDashboard.configuration.enable_missing_translation_tracking
        flash[:alert] = feature_disabled_message("missing_translations", options: "enable_missing_translation_tracking = true", set: true)
        redirect_to errors_path(**app_context_params)
        return
      end

      days = days_param(default: 30)
      @days = days
      result = Queries::MissingTranslationSummary.call(days, application_id: @current_application_id)
      all_entries = result[:entries]

      # Summary stats (computed before pagination). The list is one row per
      # (locale, key), so the badge and pagination count rows; the tile
      # counts distinct keys, which is what "how many keys are missing" means.
      @entry_count = all_entries.size
      @unique_keys = all_entries.map { |e| e[:key] }.uniq.size
      @total_misses = all_entries.sum { |e| e[:count] }
      @locale_count = result[:locales].size
      # Misses the tracker's bounded buffer dropped; shown so the total above
      # is never silently understated.
      @overflow_count = result[:overflow_count].to_i

      @pagy, @entries = pagy(:offset, all_entries, limit: per_page_param)
    end

    def boot_errors
      unless RailsErrorDashboard.configuration.enable_crash_capture
        flash[:alert] = feature_disabled_message("boot_errors", options: "enable_crash_capture = true", set: true)
        redirect_to errors_path(**app_context_params)
        return
      end

      days = days_param(default: 30)
      @days = days
      result = Queries::BootErrors.call(days, application_id: @current_application_id)
      all_entries = result[:entries]

      # Summary stats (computed before pagination)
      @entry_count = all_entries.size
      @unresolved_count = result[:unresolved_count]
      @total_occurrences = all_entries.sum { |e| e[:count] }

      @pagy, @entries = pagy(:offset, all_entries, limit: per_page_param)
    end

    def actioncable_health_summary
      unless RailsErrorDashboard.configuration.enable_actioncable_tracking &&
             RailsErrorDashboard.configuration.enable_breadcrumbs
        flash[:alert] = feature_disabled_message("actioncable", options: "enable_actioncable_tracking and enable_breadcrumbs")
        redirect_to errors_path(**app_context_params)
        return
      end

      days = days_param(default: 30)
      @days = days
      result = Queries::ActionCableSummary.call(days, application_id: @current_application_id)
      all_channels = result[:channels]

      # Summary stats (computed before pagination)
      @unique_channels = all_channels.size
      @total_events = all_channels.sum { |c| c[:total_events] }
      @total_rejections = all_channels.sum { |c| c[:rejection_count] }

      @pagy, @channels = pagy(:offset, all_channels, limit: per_page_param)
    end

    def llm_health_summary
      unless RailsErrorDashboard.configuration.enable_llm_observability &&
             RailsErrorDashboard.configuration.enable_breadcrumbs
        @feature_disabled = true
        @days = days_param(default: 30)
        @models = []
        @totals = Queries::LlmHealthSummary.blank_totals
        @pagy = nil
        return
      end

      days = days_param(default: 30)
      @days = days
      result = Queries::LlmHealthSummary.call(days, application_id: @current_application_id)
      @totals = result[:totals]
      all_models = result[:models]

      @pagy, @models = pagy(:offset, all_models, limit: per_page_param)
    end

    def activestorage_health_summary
      unless RailsErrorDashboard.configuration.enable_activestorage_tracking &&
             RailsErrorDashboard.configuration.enable_breadcrumbs
        flash[:alert] = feature_disabled_message("activestorage", options: "enable_activestorage_tracking and enable_breadcrumbs")
        redirect_to errors_path(**app_context_params)
        return
      end

      days = days_param(default: 30)
      @days = days
      # Live reachability of the configured service, shown above the
      # historical breadcrumb stats. One existence check per page load.
      @storage_probe = Services::ActiveStorageProbe.call
      result = Queries::ActiveStorageSummary.call(days, application_id: @current_application_id)
      all_services = result[:services]

      # Summary stats (computed before pagination)
      @unique_services = all_services.size
      @total_operations = all_services.sum { |s| s[:total_operations] }
      @errors_with_storage = all_services.sum { |s| s[:error_count] }

      @pagy, @services = pagy(:offset, all_services, limit: per_page_param)
    end

    def diagnostic_dumps
      unless RailsErrorDashboard.configuration.enable_diagnostic_dump
        flash[:alert] = feature_disabled_message("diagnostic_dumps", plural: true)
        redirect_to errors_path(**app_context_params)
        return
      end

      scope = DiagnosticDump.recent
      scope = scope.where(application_id: @current_application_id) if @current_application_id.present?
      @total_dumps = scope.count
      # The newest dump overall; the "latest" cards must not change with the page.
      @latest_dump = scope.first

      @pagy, @dumps = pagy(:offset, scope, limit: per_page_param)
    end

    def create_diagnostic_dump
      unless RailsErrorDashboard.configuration.enable_diagnostic_dump
        flash[:alert] = red_t("red.flash.diagnostic_dump.disabled")
        redirect_to errors_path(**app_context_params)
        return
      end

      dump = Services::DiagnosticDumpGenerator.call
      application = Commands::FindOrCreateApplication.call

      DiagnosticDump.write_transaction do
        DiagnosticDump.create!(
          application_id: application.id,
          dump_data: dump.to_json,
          captured_at: Time.current,
          note: params[:note].presence
        )
      end

      flash[:notice] = red_t("red.flash.diagnostic_dump.captured")
      redirect_to diagnostic_dumps_errors_path
    rescue => e
      flash[:alert] = red_t("red.flash.diagnostic_dump.failed", message: e.message)
      redirect_to diagnostic_dumps_errors_path
    end

    def enable_coverage
      unless RailsErrorDashboard.configuration.enable_coverage_tracking
        flash[:alert] = red_t("red.flash.coverage.not_enabled")
        redirect_to errors_path(**app_context_params)
        return
      end

      if Services::CoverageTracker.enable!
        flash[:notice] = red_t("red.flash.coverage.enabled")
      else
        flash[:alert] = red_t("red.flash.coverage.unavailable")
      end
      redirect_back fallback_location: errors_path
    end

    def disable_coverage
      Services::CoverageTracker.disable!
      flash[:notice] = red_t("red.flash.coverage.disabled")
      redirect_back fallback_location: errors_path
    end

    def test_error
      exception = RailsErrorDashboard::TestError.new(
        "[RED Test] This is a test error sent from the dashboard to verify " \
        "that error capture and notification delivery are working correctly. " \
        "It is safe to resolve or delete this error."
      )
      exception.set_backtrace(caller)

      # The context a real capture gets: ErrorReporter builds it with
      # ErrorContext, so the raw request never reaches the queue, which can't
      # serialize it. Passing the request itself made every click under
      # async_logging log a capture failure and write synchronously, so the
      # button passed with no worker running (hardening-1-0-rc2/REQ-182).
      #
      # The capture path notifies on a first occurrence and then on the 10th,
      # 50th...: a second click within 24 hours is occurrence two and would
      # notify nobody, which reads as "notifications are broken".
      # TEST_ERROR_NOTIFY makes the write notify anyway, now or in the job.
      source = "dashboard.test_error"
      context = ValueObjects::ErrorContext.new({ request: request }, source).to_h
        .merge(source: source, Commands::LogError::TEST_ERROR_NOTIFY => true)
      error_log = Commands::LogError.call(exception, context)

      # No row back under async_logging means the capture is queued: it
      # appears once the app's job worker has run it.
      queued = error_log.nil? && RailsErrorDashboard.configuration.async_logging
      flash[:notice] = red_t(queued ? "red.flash.test_error.queued" : "red.flash.test_error.logged")
      redirect_to errors_path(**app_context_params)
    rescue => e
      flash[:alert] = red_t("red.flash.test_error.failed", message: e.message)
      redirect_to settings_path(**app_context_params)
    end

    def settings
      @config = RailsErrorDashboard.configuration
    end

    private

    # "X is not enabled. Enable it in <initializer>" was written out eleven
    # times with only the feature name changing. One helper, so the wording
    # cannot drift page to page — and the initializer path is interpolated
    # rather than translated, because it is a path.
    #
    # English agrees the verb and pronoun with the feature name, so a plural
    # feature ("Breadcrumbs are... Enable them") needs a different key from a
    # singular one ("System health is... Enable it"). The caller says which;
    # inferring it from the English string would be guessing at grammar.
    #
    # @param feature [String] a key under red.flash.features
    # @param plural [Boolean] whether the feature name takes a plural verb
    # @param options [String, nil] config option names to cite instead
    # @param set [Boolean] use "Set" rather than "Enable" for those options
    def feature_disabled_message(feature, plural: false, options: nil, set: false)
      name = red_t("red.flash.features.#{feature}")

      if options
        key = set ? "red.flash.not_enabled_set_options" : "red.flash.not_enabled_options"
        red_t(key, feature: name, options: options, file: INITIALIZER_PATH)
      else
        key = plural ? "red.flash.not_enabled_plural" : "red.flash.not_enabled"
        red_t(key, feature: name, file: INITIALIZER_PATH)
      end
    end

    def calculate_release_comparison
      return {} if @errors_by_version.empty? || @errors_by_version.count < 2

      versions_sorted = @errors_by_version.sort_by { |_, data| data[:last_seen] || Time.at(0) }.reverse
      latest = versions_sorted.first
      previous = versions_sorted.second

      return {} if latest.nil? || previous.nil?

      {
        latest_version: latest[0],
        latest_count: latest[1][:count],
        latest_critical: latest[1][:critical_count],
        previous_version: previous[0],
        previous_count: previous[1][:count],
        previous_critical: previous[1][:critical_count],
        change_percentage: previous[1][:count] > 0 ? ((latest[1][:count] - previous[1][:count]).to_f / previous[1][:count] * 100).round(1) : 0.0
      }
    end

    def sse_event(event, payload)
      "event: #{event}\ndata: #{payload.to_json}\n\n"
    end

    def filter_params
      scalar_params(FILTERABLE_PARAMS)
    end

    # The list's page of rows, loaded: the view's `any?` then reads the page it
    # is about to list instead of asking the database a question of its own.
    #
    # raise_range_error makes pagy 43.x raise Pagy::RangeError on out-of-range
    # pages (e.g. ?page=999999) so application_controller.rb's rescue_from can
    # redirect to a valid page. Without this, pagy 43.x silently returns an
    # empty result and users see "All clear!" instead of their data.
    #
    # A search is counted up to a cap (hardening-1-0-rc2/REQ-117). Above it the
    # last page is unknown, so Pagy's countless paginator reads one row past the
    # page to learn whether there is a next one, and @pagy.count stays nil.
    def paginate_errors(errors_query)
      options = { limit: per_page_param, raise_range_error: true }

      if filter_params[:search].present?
        count = Queries::ErrorsList.search_count(errors_query)
        if count > Queries::ErrorsList::SEARCH_COUNT_CAP
          return pagy(:countless, errors_query, page: countless_page_param, **options)
        end

        options[:count] = count
      end

      pagy_object, errors = pagy(:offset, errors_query, **options)
      [ pagy_object, errors.load ]
    end

    # The page as an Integer. Left to read the param itself, the countless
    # paginator also takes the last page from it ("2+9999" in the URL) and
    # numbers pages that may not exist; and before pagy 43.9 it passes a page
    # of any size on to the database, which refuses the OFFSET.
    def countless_page_param
      params[:page].to_s.to_i.clamp(1, MAX_COUNTLESS_PAGE)
    end

    # Coerce params[:days] into a sane integer in [1, 365]. Without clamping,
    # a request like ?days=99999999 would scan the full table on every health
    # query, defeating index pruning and burning CPU.
    def days_param(default:)
      # days[x]=1 and days[]=7 are not numbers; to_i on them raised.
      raw = params[:days]
      raw = default unless raw.is_a?(String) && raw.present?
      raw.to_i.clamp(1, 365)
    end

    def set_application_context
      # application_id[x]=1 is not an id. Left in params, the nested value reached
      # url_for in the layout ("unable to convert unpermitted parameters to hash")
      # and every page answered 500. An array of ids is still allowed.
      params.delete(:application_id) if params[:application_id].is_a?(ActionController::Parameters)

      @current_application_id = params[:application_id].presence
      @applications = Application.ordered_by_name.pluck(:name, :id)
    end

    # The error list has an Application column when there is more than one
    # application to tell apart and the list isn't already filtered to one.
    # The view draws the column by it and the action preloads by it, so the
    # two cannot disagree.
    def show_application_column?
      @applications.size > 1 && params[:application_id].blank?
    end
    helper_method :show_application_column?

    # True when a brand-new error cannot simply be put on top of this list: any
    # filter other than the application is active (the row may not match it), a
    # sort is chosen, or this is not the first page.
    def live_prepend_unsafe?
      other_filters = FILTERABLE_PARAMS - [ :application_id ]
      other_filters.any? { |key| params[key].present? } || params[:page].to_s.to_i > 1
    end

    # Preserves the application_id param across redirects
    def app_context_params
      @current_application_id.present? ? { application_id: @current_application_id } : {}
    end

    # Cache key for one linked issue's platform data. Includes the repository
    # (or Linear team), because provider + number alone is not unique: issue 42
    # exists in every repository, and Linear numbers issues per team.
    def issue_cache_key(kind, error)
      repo = error.respond_to?(:external_issue_repo) ? error.external_issue_repo : nil
      [ "red", kind, error.external_issue_provider, repo.presence || "-", error.external_issue_number ].join("/")
    end

    # The status labels the index and show pages already use; an unlabelled
    # value ("new" has no key) falls back to the raw text.
    def status_flash_label(status)
      red_t("red.errors.row.status.#{status}", default: status.to_s.tr("_", " "))
    end

    # A resolved error couldn't be reopened because an open error holds its
    # group (REQ-79). The message names the open error; the error page links it
    # from the id left here, since a flash is shown as text.
    def open_duplicate_alert(open_error)
      return red_t("red.flash.open_duplicate.unknown") unless open_error

      flash[:open_duplicate_id] = open_error.id
      red_t("red.flash.open_duplicate.named", id: open_error.id)
    end

    # reason[]=... or reason[x]=... is not text: no limit counts it, and its
    # comment was refused with a 500. The form counts as having sent none.
    def drop_nested_text
      TEXT_FIELDS.each_key do |key|
        params.delete(key) if params[key].is_a?(Array) || params[key].is_a?(ActionController::Parameters)
      end
    end

    # A NUL byte is refused on every database (hardening-1-0-rc2/REQ-141).
    # PostgreSQL stores none and searches for none, and raises an ArgumentError
    # for either; MySQL and SQLite would keep one nobody can see.
    def refuse_nul_in_form
      field = TEXT_FIELDS.keys.find { |key| nul?(params[key]) }
      redirect_to_form(nul_alert(TEXT_FIELDS[field])) if field
    end

    # Back to the list without the filters that have one.
    def refuse_nul_in_filter
      refused, kept = filter_params.partition { |_, value| nul?(value) }
      return if refused.empty?

      flash[:alert] = nul_alert(refused.any? { |key, _| key == :search } ? :search : :filter)
      redirect_to errors_path(kept.to_h)
    end

    def nul?(text)
      text.is_a?(String) && text.include?("\0")
    end

    def nul_alert(name)
      red_t("red.flash.text_nul", field: red_t("red.flash.text_too_long.fields.#{name}"))
    end

    # The one place a form's text over its limit is answered: back to the page it
    # came from, with a message naming the field and its limit, and nothing
    # stored. Asked before the command runs, so that every database answers the
    # same, and counted as the form counts it: a line break is one character
    # there and two in the request. A comment is stored with both, so one the
    # form let through can still be refused by the write, which is the rescue.
    def refuse_text_over_limit
      field = text_over_limit
      return redirect_text_over_limit(field) if field

      yield
    rescue ActiveRecord::RecordInvalid, ActiveRecord::ValueTooLong
      # Refused for anything else: the dashboard's error page, as before.
      raise unless (field = text_over_limit(stored: true))

      redirect_text_over_limit(field)
    end

    # The first field over its limit, or nil. stored: true counts a comment's
    # line breaks as the two characters it stores.
    def text_over_limit(stored: false)
      text_limits.find do |field, limit|
        text = params[field]
        next unless text.is_a?(String)

        text = text.gsub("\r\n", "\n") unless stored && COMMENT_FIELDS.include?(field)
        text.length > limit
      end&.first
    end

    # A batch takes the text its action takes for one error. A field with no
    # limit here is left out.
    def text_limits
      limits = TEXT_LIMITS.fetch(action_name == "batch_action" ? params[:action_type].to_s : action_name, {})
      limits.transform_values { |limit| limit.respond_to?(:call) ? limit.call : limit }.compact
    end

    def redirect_text_over_limit(field)
      redirect_to_form(text_over_limit_alert(field))
    end

    # Back to the page the form is on, with why nothing was stored.
    def redirect_to_form(alert)
      flash[:alert] = alert
      return redirect_to(errors_path(**app_context_params)) if action_name == "batch_action"
      return redirect_to(diagnostic_dumps_errors_path) if action_name == "create_diagnostic_dump"

      anchor = { anchor: "issue-tracking" } if action_name == "link_issue"
      redirect_to error_path(params[:id], **anchor.to_h, **app_context_params)
    end

    def text_over_limit_alert(field)
      red_t("red.flash.text_too_long.#{COMMENT_FIELDS.include?(field) ? "with_lines" : "single"}",
            field: red_t("red.flash.text_too_long.fields.#{TEXT_FIELDS.fetch(field)}"),
            limit: red_number(text_limits.fetch(field)))
    end

    # The name to record for a resolve, a mute or a status change, and whether it is verified:
    # config.dashboard_actor's answer for whoever is signed in when it gives one,
    # else the name typed in the form, unverified. Assigning doesn't come here:
    # the assignee is who should investigate, not who acted.
    def recorded_actor(typed)
      name = dashboard_actor_name
      return [ name, true ] if name

      typed = typed.strip.truncate(ACTOR_NAME_LIMIT, omission: "") if typed.is_a?(String)
      [ typed.presence, false ]
    end

    # config.dashboard_actor, run in this controller as authenticate_with is, so
    # it reaches current_user. nil when it is unset, answers nil or blank, or
    # raises: a broken setting must not stop the resolve or the mute.
    def dashboard_actor_name
      actor = RailsErrorDashboard.configuration.dashboard_actor
      return unless actor

      name = Services::BreadcrumbCollector.with_trail { instance_exec(&actor) } # host code
      name.to_s.strip.presence&.truncate(ACTOR_NAME_LIMIT, omission: "")
    rescue => e
      Rails.logger.error("[RailsErrorDashboard] dashboard_actor raised #{e.class}: #{e.message}")
      nil
    end

    # Looked up through the error, so another error's occurrence id finds
    # nothing. nil (the page shows the latest snapshot) when there is no id, it
    # is foreign or unknown, or its context is no longer kept.
    def find_occurrence_context(error)
      return if params[:occurrence].blank?
      # An app that updated the gem but has not migrated yet
      return unless ErrorOccurrenceContext.table_exists?

      error.occurrence_contexts.find_by(error_occurrence_id: params[:occurrence])
    end

    # This error's occurrences that still have a stored context, newest first.
    # The context table is read for its occurrence ids only, so listing them
    # never loads the stored payloads.
    def captured_occurrences(error)
      return [] unless ErrorOccurrenceContext.table_exists?

      error.error_occurrences
        .where(id: ErrorOccurrenceContext.where(error_log_id: error.id).select(:error_occurrence_id))
        .order(occurred_at: :desc, id: :desc)
        .select(:id, :occurred_at, :app_version, :git_sha)
        .to_a
    end

    def fetch_platform_issue(error)
      return nil unless error.external_issue_url.present? && error.external_issue_number.present?
      return nil unless RailsErrorDashboard.configuration.enable_issue_tracking

      # The repository belongs in the key: two repositories sharing an issue
      # number would otherwise read each other's cached state.
      cache_key = issue_cache_key("issue_state", error)
      #
      # The negative result is cached too, as NO_PLATFORM_DATA rather than nil.
      # `return nil unless client` used to leave the METHOD, so the block never
      # finished and nothing was written; a raising client skipped the write the
      # same way. Either meant one API attempt (and its timeout) per page view.
      cached = Services::DashboardCache.fetch(cache_key, expires_in: 60.seconds) do
        fetch_issue_state(error) || NO_PLATFORM_DATA
      end
      cached == NO_PLATFORM_DATA ? nil : cached
    rescue => e
      nil
    end

    def fetch_issue_state(error)
      client = Services::IssueTrackerClient.for_error(error)
      return nil unless client

      result = client.fetch_issue(number: error.external_issue_number)
      result[:success] ? result : nil
    rescue => e
      nil
    end

    def fetch_platform_comments(error)
      return [] unless error.external_issue_url.present? && error.external_issue_number.present?
      return [] unless RailsErrorDashboard.configuration.enable_issue_tracking

      # Cache for 60 seconds to avoid API hammering on page refreshes
      cache_key = issue_cache_key("issue_comments", error)
      # (an empty list is cached like any other answer -- see fetch_platform_issue)
      Services::DashboardCache.fetch(cache_key, expires_in: 60.seconds) do
        fetch_issue_comments(error)
      end || []
    rescue => e
      []
    end

    def fetch_issue_comments(error)
      client = Services::IssueTrackerClient.for_error(error)
      return [] unless client

      result = client.fetch_comments(number: error.external_issue_number, per_page: 20)
      result[:success] ? Array(result[:comments]) : []
    rescue => e
      []
    end

    def check_default_credentials
      @default_credentials_warning = RailsErrorDashboard.configuration.default_credentials?
    end

    def load_storm_banner
      @storm_banner_loaded = true
      @storm_banner_event = Queries::StormHistory.banner_event
    end
  end
end
