module RailsErrorDashboard
  class Engine < ::Rails::Engine
    isolate_namespace RailsErrorDashboard

    # Connect the error models to a separate database, if one is configured.
    #
    # This must stay the FIRST config.after_initialize in this class body.
    # after_initialize hooks run in the order they are registered, and a
    # class-level hook is registered when this file loads, ahead of any hook an
    # initializer registers later. It used to be registered from inside an
    # initializer, so the class-level hook below ran first and imported boot
    # crashes through the primary connection -- which has no RED tables, so
    # the crash was renamed .failed and never recorded. It can't connect any
    # earlier than after_initialize: ErrorLogsRecord is an autoloaded model.
    config.after_initialize do
      if RailsErrorDashboard.configuration&.use_separate_database
        database_name = RailsErrorDashboard.configuration&.database || :error_dashboard

        # Guard: skip connects_to if the database config doesn't exist yet in database.yml.
        # This happens during `rails generate` when the initializer was just created but
        # the user hasn't added the database.yml entry yet. Logged at error level:
        # RED then uses the main database, and unless that has RED's tables no
        # error is recorded. rails_error_dashboard:verify reports it as FAILED.
        unless RailsErrorDashboard.configuration.separate_database_entry?
          Rails.logger.error "[RailsErrorDashboard] Separate database '#{database_name}' is not configured in database.yml for the '#{Rails.env}' environment. Skipping connects_to: errors are not recorded until it is added. See https://github.com/AnjanJ/rails_error_dashboard/blob/main/docs/guides/DATABASE_OPTIONS.md"
          next
        end

        RailsErrorDashboard::ErrorLogsRecord.connects_to(
          database: { writing: database_name, reading: database_name }
        )
      end
    end

    # Initialize the engine
    initializer "rails_error_dashboard.middleware" do |app|
      # An API-only host runs no cookie or session middleware, and the
      # dashboard's controllers need both (CSRF, the flash, the language
      # picker). They go on the ENGINE's own stack, which Rails::Engine#app
      # builds lazily and only requests routed into the dashboard pass
      # through. The host's stack, and every API endpoint on it, stays as it
      # is: a host action that writes the session still gets Rails'
      # DisabledSessionError.
      if app.config.api_only
        config.middleware.use RailsErrorDashboard::Middleware::DashboardSession
      end

      # Add error catching middleware if enabled
      if RailsErrorDashboard.configuration.enable_middleware
        app.config.middleware.insert_before 0, RailsErrorDashboard::Middleware::ErrorCatcher
      end

      # Add rate limiting middleware if enabled
      if RailsErrorDashboard.configuration.enable_rate_limiting
        app.config.middleware.use RailsErrorDashboard::Middleware::RateLimiter
      end
    end

    # Register the crash-capture at_exit hook as soon as the host's
    # config/initializers have run (so enable_crash_capture is known) and
    # BEFORE Rails' :eager_load! finisher. Every engine initializer runs ahead
    # of the finishers, so this is early enough for a Zeitwerk::NameError, a
    # SyntaxError in a model or a raising initializer to be captured; the old
    # place, config.after_initialize, runs AFTER eager loading and was never
    # reached by exactly the crashes a boot check exists for. The import of
    # earlier crash files stays in after_initialize, where the database is.
    initializer "rails_error_dashboard.crash_capture", after: :load_config_initializers do
      next if ENV["SECRET_KEY_BASE_DUMMY"].present?

      if RailsErrorDashboard.configuration.enable_crash_capture
        RailsErrorDashboard::Services::CrashCapture.enable!
      end
    end

    # The live-updates channel subclasses ActionCable::Channel::Base, so it
    # lives in lib/ (no autoloader or eager load sees it) and is required only
    # when the host loads Action Cable.
    initializer "rails_error_dashboard.live_updates_channel" do
      RailsErrorDashboard::Engine.load_live_updates_channel
    end

    # @return [Boolean] whether the channel is loaded
    def self.load_live_updates_channel
      return false unless defined?(::ActionCable::Channel::Base)

      require "rails_error_dashboard/live_updates_channel"
      true
    end

    # A host picks its frameworks (`rails new --minimal` loads neither Active Job
    # nor Action Mailer), and eager loading loads every file under app/. RED's
    # jobs load without Active Job (JobWithoutQueue); a mailer has nothing to inherit
    # from without Action Mailer, so app/mailers is left out there
    # (hardening-1-0-rc2/REQ-150). turbo-rails does the same with its jobs.
    initializer "rails_error_dashboard.no_action_mailer", after: :load_config_initializers do
      Rails.autoloaders.main.do_not_eager_load(root.join("app/mailers")) unless defined?(::ActionMailer::Base)
    end

    # The settings whose work is sending an email.
    MAILER_SETTINGS = %i[enable_email_notifications enable_scheduled_digests].freeze

    # The settings whose work RED hands to a job from inside the host's request:
    # the capture itself, and calls to other services, which can take seconds.
    QUEUE_SETTINGS = %i[
      async_logging enable_slack_notifications enable_email_notifications enable_discord_notifications
      enable_telegram_notifications enable_pagerduty_notifications enable_webhook_notifications
    ].freeze

    # Turns off the settings this host's frameworks can't serve, with one line
    # for each framework that says so. A capture is then stored where it
    # happens, and no request waits for a notification
    # (hardening-1-0-rc2/REQ-150).
    #
    # @param config [Configuration]
    # @return [void]
    def self.turn_off_unloaded_frameworks(config, logger: Rails.logger)
      unless defined?(::ActionMailer::Base)
        turn_off_settings(config, MAILER_SETTINGS, "Action Mailer", "action_mailer/railtie", logger)
      end
      return if defined?(::ActiveJob::Base)

      # enable_issue_tracking stays on: the dashboard's own issue buttons need
      # no job. Only what a capture or a resolve does with an issue is off.
      also = config.enable_issue_tracking ? [ "enable_issue_tracking's automatic issue updates" ] : []
      turn_off_settings(config, QUEUE_SETTINGS, "Active Job", "active_job/railtie", logger, also: also)
    end

    def self.turn_off_settings(config, settings, framework, railtie, logger, also: [])
      on = settings.select { |setting| config.public_send(setting) }
      on.each { |setting| config.public_send(:"#{setting}=", false) }
      return if on.empty? && also.empty?

      logger.warn(
        "[RailsErrorDashboard] This app doesn't load #{framework}, so these are off: #{(on + also).join(', ')}. " \
        "Errors are still captured. To use them, add `require \"#{railtie}\"` to config/application.rb."
      )
    end
    private_class_method :turn_off_settings

    # Validate configuration after initialization
    initializer "rails_error_dashboard.validate_config", after: :load_config_initializers do
      config.after_initialize do
        begin
          RailsErrorDashboard.configuration.validate!
        rescue ConfigurationError => e
          Rails.logger.error "[RailsErrorDashboard] #{e.message}"
          raise
        end
      end
    end

    # Subscribe to Rails error reporter
    config.after_initialize do
      # Skip all runtime features during Docker asset precompilation.
      # SECRET_KEY_BASE_DUMMY=1 signals a build environment — no database,
      # no credentials, no external services are available. Activating
      # TracePoint hooks, error subscribers, or background jobs here causes
      # infinite retry loops and connection failures.
      if ENV["SECRET_KEY_BASE_DUMMY"].present?
        Rails.logger.info "[RailsErrorDashboard] Build environment detected (SECRET_KEY_BASE_DUMMY) — skipping runtime features."
        next
      end

      # Before anything below reads the settings.
      RailsErrorDashboard::Engine.turn_off_unloaded_frameworks(RailsErrorDashboard.configuration)

      # Resolve the running commit now (three small file reads, memoised, never
      # raises) so that no capture ever pays for it. Skipped when the SHA is
      # configured: then it is never consulted.
      RailsErrorDashboard.detected_git_sha if RailsErrorDashboard.configuration.git_sha.blank?

      # One error-level line if Solid Queue runs RED's jobs with a
      # config/queue.yml that never would (no dispatcher, no worker for RED's
      # queues). Reads the file once; never raises. The dashboard shows a banner.
      RailsErrorDashboard::Services::SolidQueueConfigCheck.log_current_problems

      if RailsErrorDashboard.configuration.enable_error_subscriber
        Rails.error.subscribe(RailsErrorDashboard::ErrorReporter.new)
        # Only the subscriber reads what it adds.
        RailsErrorDashboard::Integrations::SidekiqJobContext.register!
      end

      # Subscribe to AS::Notifications for breadcrumb collection
      if RailsErrorDashboard.configuration.enable_breadcrumbs
        RailsErrorDashboard::Subscribers::BreadcrumbSubscriber.subscribe!
      end

      # Give background jobs a breadcrumb buffer of their own. init_buffer had
      # exactly one caller -- the Rack middleware -- so a job never entered the
      # HTTP stack and had no buffer at all; every subscriber early-returns on
      # `unless current_buffer`, so a failing job's SQL and custom crumbs were
      # dropped in the one place an error is hardest to reproduce.
      #
      # Registered unconditionally and gated at PERFORM time, not here:
      # enable_breadcrumbs defaults to false, and the ActiveJob callback list
      # is fixed once the class loads, so a boot-time gate would leave this
      # permanently unregistered for any host that turns the feature on in an
      # initializer that runs later. Off, it costs one config read per job.
      RailsErrorDashboard::Subscribers::BreadcrumbSubscriber.install_job_buffer!

      # Subscribe to Rack Attack AS::Notifications events (requires Rack::Attack).
      # Breadcrumbs are NOT required — events persist to their own table (issue #143).
      if RailsErrorDashboard.configuration.enable_rack_attack_tracking &&
         defined?(Rack::Attack)
        RailsErrorDashboard::Subscribers::RackAttackSubscriber.subscribe!

        # Drain buffered counts at the end of every request and job.
        #
        # Without this the buffer is only ever drained by a LATER event arriving
        # on the SAME thread (see RackAttackTracker#flush_if_due!), so a rule that
        # matches once stays invisible until the process exits, and counts on a
        # Puma thread that retires are lost outright rather than delayed.
        #
        # to_complete fires after the response body is closed, so the client
        # already has its bytes — this never delays a request (safety rule 2).
        # It also fires when the app raised, and is re-entrant, so nested
        # executor blocks do not double-flush.
        Rails.application.executor.to_complete do
          RailsErrorDashboard::Services::RackAttackTracker.flush_if_due!
        end

        # Buffered counts live on the Puma threads that served the requests and
        # are only written out on the flush interval, which a low-traffic rule
        # may never reach. Without this, everything still buffered at SIGTERM
        # (every deploy) is lost. at_exit, not Signal.trap — trapping would
        # clobber Puma's USR1/USR2 handlers (safety rule 9).
        at_exit { RailsErrorDashboard::Services::RackAttackTracker.flush_all_threads! }
      end

      # Count the host app's missing translations. The handler wrap is the one
      # place RED touches global I18n state, so it runs only when opted in,
      # and here in after_initialize so the handler the host's own
      # initializers configured is the one being wrapped (and delegated to).
      #
      # Same drain points as Rack Attack tracking: to_complete fires after the
      # response body is closed (never delays a request, safety rule 2) and is
      # interval-gated; at_exit drains whatever buffers are still on live
      # threads. Puma joins its worker threads before at_exit runs, so what a
      # worker held at SIGTERM (at most FLUSH_INTERVAL seconds of misses) is
      # lost with it; the hook still covers the main thread, runners and
      # console sessions. at_exit, not Signal.trap (safety rule 9).
      if RailsErrorDashboard.configuration.enable_missing_translation_tracking
        RailsErrorDashboard::Services::MissingTranslationHandler.install!

        Rails.application.executor.to_complete do
          RailsErrorDashboard::Services::MissingTranslationTracker.flush_if_due!
        end

        at_exit { RailsErrorDashboard::Services::MissingTranslationTracker.flush_all_threads! }
      end

      # Drain the storm count buffer at the end of every request and job, and
      # again at process exit.
      #
      # Counted-only events accumulate in this process's memory and were only
      # ever written out by a LATER admit! reaching the flush interval (see
      # Gate#maybe_flush!). That makes the drain conditional on the flood
      # continuing: when the errors stop -- which is exactly when an operator
      # starts looking -- the tail of the burst stays in memory indefinitely,
      # and a deploy drops it.
      #
      # to_complete fires after the response body is closed, so the client
      # already has its bytes and this never delays a request (safety rule 2).
      # It also fires when the app raised, and is re-entrant, so nested
      # executor blocks do not double-flush. The call is interval-gated, so a
      # flood costs a clock read per request rather than an enqueue.
      #
      # at_exit drains unconditionally and writes synchronously: at shutdown a
      # job handed to the queue may never be picked up. at_exit, not
      # Signal.trap -- trapping would clobber Puma's USR1/USR2 handlers
      # (safety rule 9).
      if RailsErrorDashboard.configuration.enable_storm_protection
        Rails.application.executor.to_complete do
          RailsErrorDashboard::Services::StormProtection::Gate.flush_if_due!
        end

        at_exit { RailsErrorDashboard::Services::StormProtection::Gate.drain! }
      end

      # Subscribe to ActionCable AS::Notifications events (requires breadcrumbs + ActionCable)
      if RailsErrorDashboard.configuration.enable_actioncable_tracking &&
         RailsErrorDashboard.configuration.enable_breadcrumbs &&
         defined?(ActionCable)
        RailsErrorDashboard::Subscribers::ActionCableSubscriber.subscribe!
      end

      # Subscribe to ActiveStorage AS::Notifications events (requires breadcrumbs + ActiveStorage)
      if RailsErrorDashboard.configuration.enable_activestorage_tracking &&
         RailsErrorDashboard.configuration.enable_breadcrumbs &&
         defined?(ActiveStorage)
        RailsErrorDashboard::Subscribers::ActiveStorageSubscriber.subscribe!
      end

      # Register OpenTelemetry SpanProcessor for LLM observability — Tier 1 path
      # for hosts already running OTel (ruby_llm, thoughtbot/instrumentation).
      # Internally guards on Integrations::OTel.available? + tracer provider
      # capability, so this is safe to call unconditionally.
      RailsErrorDashboard::Integrations::LlmSpanProcessor.register!

      # Outbound OTel export — warn at boot if the feature is enabled but
      # the OTel API isn't loaded. The Tracer façade silently no-ops in that
      # state, so without this warning users could enable the feature and
      # see zero spans without knowing why. Don't auto-disable — the user
      # may install OTel later in the boot sequence.
      if RailsErrorDashboard.configuration.enable_otel_export &&
         !RailsErrorDashboard::Integrations::Tracer.otel_api_loaded?
        Rails.logger.warn(
          "[RailsErrorDashboard] enable_otel_export = true but the OpenTelemetry API " \
          "(opentelemetry-api gem) isn't loaded. Outbound spans will not emit. " \
          "Add `gem \"opentelemetry-api\"` (or the full opentelemetry-sdk) to your Gemfile."
        )
      end

      # Subscribe to red.llm_call / red.llm_tool_call AS::Notifications — Tier 3
      # path for hosts using direct Net::HTTP / gRPC / local inference servers
      # that aren't covered by OTel or the Faraday middleware.
      if RailsErrorDashboard.configuration.enable_llm_observability &&
         RailsErrorDashboard.configuration.enable_breadcrumbs
        RailsErrorDashboard::Subscribers::LlmCallSubscriber.subscribe!
      end

      # Enable TracePoint(:raise) for local variable and/or instance variable capture
      if RailsErrorDashboard.configuration.enable_local_variables ||
         RailsErrorDashboard.configuration.enable_instance_variables
        RailsErrorDashboard::Services::LocalVariableCapturer.enable!
      end

      # Enable TracePoint(:raise) + TracePoint(:rescue) for swallowed exception detection
      if RailsErrorDashboard.configuration.detect_swallowed_exceptions
        RailsErrorDashboard::Services::SwallowedExceptionTracker.enable!

        # Drain buffered counts at the end of every request and job. Without
        # this the buffer is only ever drained by a LATER rescue on the SAME
        # thread, so a swallowed exception that happens once stays invisible
        # until the process exits. to_complete fires after the response body
        # is closed, so it never delays a request (safety rule 2); the flush is
        # deadline-gated, so a flood is still one write per interval.
        Rails.application.executor.to_complete do
          RailsErrorDashboard::Services::SwallowedExceptionTracker.flush_if_due!
        end
      end

      # Import crash files from a previous process death. The at_exit hook
      # itself is registered by the "rails_error_dashboard.crash_capture"
      # initializer above, before eager loading; enable! here is a no-op when
      # that ran and a fallback when the configuration was only set later.
      if RailsErrorDashboard.configuration.enable_crash_capture
        RailsErrorDashboard::Services::CrashCapture.import!
        RailsErrorDashboard::Services::CrashCapture.enable!
      end

      # Wire issue tracker lifecycle hooks (auto-create, close on resolve, reopen on recur).
      # Each calls the tracker's API from a job, never from the capture itself.
      if RailsErrorDashboard.configuration.enable_issue_tracking && defined?(::ActiveJob::Base)
        config = RailsErrorDashboard.configuration
        config.notification_callbacks[:error_logged] ||= []
        config.notification_callbacks[:error_resolved] ||= []

        # Ensure notification_callbacks entries are arrays (may be lambda from user config)
        unless config.notification_callbacks[:error_logged].is_a?(Array)
          existing = config.notification_callbacks[:error_logged]
          config.notification_callbacks[:error_logged] = [ existing ].compact
        end
        unless config.notification_callbacks[:error_resolved].is_a?(Array)
          existing = config.notification_callbacks[:error_resolved]
          config.notification_callbacks[:error_resolved] = [ existing ].compact
        end

        config.notification_callbacks[:error_logged] << ->(error_log) {
          # Dispatch to appropriate handler based on error state
          if error_log.occurrence_count == 1
            RailsErrorDashboard::Subscribers::IssueTrackerSubscriber.on_error_logged(error_log)
          elsif error_log.respond_to?(:just_reopened) && error_log.just_reopened
            RailsErrorDashboard::Subscribers::IssueTrackerSubscriber.on_error_reopened(error_log)
          else
            RailsErrorDashboard::Subscribers::IssueTrackerSubscriber.on_error_recurred(error_log)
          end
        }

        config.notification_callbacks[:error_resolved] << ->(error_log) {
          RailsErrorDashboard::Subscribers::IssueTrackerSubscriber.on_error_resolved(error_log)
        }
      end
    end
  end
end
