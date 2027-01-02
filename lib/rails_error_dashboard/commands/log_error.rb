# frozen_string_literal: true

module RailsErrorDashboard
  module Commands
    # Command: Log an error to the database
    # This is a write operation that creates an ErrorLog record
    class LogError
      # Raised internally when perform_later did not reach the queue, so the
      # one rescue below covers both failure shapes. Never escapes this class.
      class EnqueueFailed < StandardError; end

      # The error store is down right now and may be up in a moment. Worth
      # another attempt from a background worker; indistinguishable from any
      # other failure on a user's request, where nothing is ever re-raised.
      RETRYABLE_STORE_ERRORS = [
        ActiveRecord::ConnectionNotEstablished,
        ActiveRecord::StatementInvalid,
        ActiveRecord::LockWaitTimeout,
        ActiveRecord::Deadlocked
      ].freeze

      # Context keys whose Hash value ErrorContext#extract_params folds into the
      # stored request_params. Each one must be redacted before the payload
      # crosses the queue, or the queue and the database drift apart.
      # :job/:job_class carry live objects rather than Hashes and are skipped by
      # the is_a?(Hash) guard; their arguments reach the payload through
      # :params, which is covered here.
      CONTEXT_PARAM_KEYS = %i[params additional_context metadata].freeze

      # Set by Send Test Error only. The button exists to prove delivery, so
      # its write notifies even when the capture path wouldn't (a second click
      # is occurrence two, which notifies nobody; notification_environments
      # may leave this one out). Carried in the context, so it holds whether
      # the write runs now or in the capture job (hardening-1-0-rc2/REQ-182).
      TEST_ERROR_NOTIFY = :_test_error_notify

      # A capture is RED's own work, so the host's breadcrumb trail is set aside
      # from start to end (hardening-1-0-rc2/REQ-121). The host code it calls
      # (custom_fingerprint, plugins, callbacks, subscribers) gets it back.
      def self.call(exception, context = {})
        Services::BreadcrumbCollector.without_trail { admit(exception, context) }
      end

      def self.admit(exception, context)
        # Filter FIRST (ignore list + static sampling) so ignored exceptions
        # never count toward storm state. _pre_filtered prevents the sync path
        # from re-rolling the sampling dice (rate would square otherwise).
        # The filter + gate run inside this method's rescue: nothing in the
        # capture path may ever raise into the host app.
        begin
          unless Services::ExceptionFilter.should_log?(exception)
            # Preserve the OTel contract: filtered captures still emit a span
            # tagged filtered=true (no-op when OTel export is disabled).
            Integrations::Tracer.in_span(
              "capture_error",
              kind: :capture,
              attributes: build_capture_span_attributes(exception, was_async: false)
            ) do |span|
              span&.set_attribute("rails_error_dashboard.filtered", true)
            end
            return nil
          end
          context = context.merge(_pre_filtered: true)

          # Storm protection gate — BEFORE the async branch, because with
          # SolidQueue the enqueue itself is a DB write. :count_only events are
          # tallied in memory and reconciled by StormFlushJob; nothing else
          # happens for them (that's the point).
          storm_decision = Services::StormProtection::Gate.admit!(exception, context)
          return nil if storm_decision == :count_only
          context = context.merge(_storm_decision: storm_decision) if storm_decision == :lite
        rescue => e
          Services::CaptureFailureLog.report("Commands::LogError.call (pre-checks)", e, exception) do
            "Capture pre-checks failed: #{e.class} - #{e.message}"
          end
          # Fall through and attempt full capture — fail open, never raise
        end

        # Inside an open host transaction the capture waits for it to end, so
        # a rollback can't take it along (hardening-1-0-rc2, REQ-17, REQ-51).
        # After the filter and the storm gate, so a count-only event never
        # waits. Returns nil for a capture that waits.
        if RailsErrorDashboard.configuration.isolate_capture_writes
          context = at_report_time(context) if Services::CaptureWriteGuard.transaction_open?
          Services::CaptureWriteGuard.defer { dispatch(exception, context) }
        else
          Services::CaptureWriteGuard.send_host_begin
          dispatch(exception, context)
        end
      # ScriptError too: NotImplementedError (a queue adapter that can't do
      # what was asked of it) and LoadError pass `rescue => e`, and this is the
      # last layer before the host (hardening-1-0-rc2, REQ-19).
      rescue StandardError, ScriptError => e
        Services::CaptureFailureLog.report("Commands::LogError.call", e, exception) do
          "LogError.call failed: #{e.class} - #{e.message}"
        end
        nil
      end
      private_class_method :admit

      def self.dispatch(exception, context)
        context = with_queue_counts(context)
        if RailsErrorDashboard.configuration.async_logging
          # For async logging, just enqueue the job
          call_async(exception, context)
        else
          # For sync logging, execute immediately
          new(exception, context).call
        end
      end
      private_class_method :dispatch

      # The queue counts of a capture that waited for the host's transaction.
      # They are queries, and one that fails inside the transaction can take
      # it down, so the snapshot taken at the report has none
      # (hardening-1-0-rc2/REQ-179).
      def self.with_queue_counts(context)
        health = context[:_serialized_system_health]
        return context unless health

        context.merge(_serialized_system_health: Services::SystemHealthSnapshot.with_job_queue_counts(health))
      end
      private_class_method :with_queue_counts

      # A capture that waits for the host's transaction is written when it
      # ends, so what belongs to the moment it was reported is taken now: the
      # time (REQ-51), and the breadcrumb trail and system health, which the
      # write would otherwise read at the commit, after more of the
      # transaction had run (maintainer's decision, 2026-11-24). The sync
      # write and call_async both read these keys before their own. The
      # queue counts are left to dispatch, so the report runs no statement in
      # the host's transaction (hardening-1-0-rc2/REQ-179); its BEGIN goes out
      # with the host's own first query.
      def self.at_report_time(context)
        context = context.merge(_captured_at: (normalized_occurred_at(context) || Time.current).iso8601(6))
        return context if storm_lite?(context)

        config = RailsErrorDashboard.configuration
        context = context.merge(_serialized_breadcrumbs: report_trail) if config.enable_breadcrumbs
        if config.enable_system_health
          context = context.merge(_serialized_system_health: Services::SystemHealthSnapshot.capture)
        end
        context
      end
      private_class_method :at_report_time

      # This thread's breadcrumb trail, taken off it. A failing job's snapshot
      # wins over the live buffer: the job that runs the capture is a different
      # thread (and often a different process), so a thread-local left here
      # would never be seen again, and the job's ensure has already cleared
      # the live buffer.
      def self.report_trail
        job_trail = Thread.current[Subscribers::BreadcrumbSubscriber::JOB_TRAIL_KEY]
        Thread.current[Subscribers::BreadcrumbSubscriber::JOB_TRAIL_KEY] = nil
        harvested = Services::BreadcrumbCollector.harvest
        job_trail.is_a?(Array) && job_trail.any? ? job_trail : harvested
      end
      private_class_method :report_trail

      # :lite captures shed context (breadcrumbs/health/locals/ivars) — the
      # storm shedding ladder's first economy. Symbol or string key: the
      # async job round-trips context through the queue serializer.
      def self.storm_lite?(context)
        context[:_storm_decision].to_s == "lite"
      end

      # Build the base OTel span attributes available before any work happens.
      # Kept as a module-level helper so both sync and async paths can call it.
      # @return [Hash<String, Object>]
      def self.build_capture_span_attributes(exception, was_async:)
        # Redact BEFORE truncating. The span leaves the process for a collector
        # the host app may not control, so it is an export boundary and gets the
        # same policy as storage -- otherwise enabling tracing silently widened
        # what counts as safe to emit. filter_attributes returns its input
        # unchanged when filter_sensitive_data is off and rescues internally.
        msg = Services::SensitiveDataFilter.filter_attributes(
          message: Services::CaptureLimits.message(exception.message.to_s)
        )[:message].to_s
        {
          "error.type" => exception.class.name,
          "error.message" => msg.length > 200 ? "#{msg[0, 200]}…" : msg,
          "rails_error_dashboard.environment" => (defined?(Rails) && Rails.env.to_s) || "unknown",
          "rails_error_dashboard.was_async" => was_async
        }
      rescue StandardError
        { "error.type" => "unknown", "rails_error_dashboard.was_async" => was_async }
      end

      # Queue error logging as a background job
      def self.call_async(exception, context = {})
        # Serialize exception data for the job
        # Grouping identity is computed from the RAW message, BEFORE redaction
        # below. ErrorHashGenerator hashes a 500-char prefix of the unredacted
        # message, so redacting first would silently re-group every error whose
        # message contains a filtered key: "password=hunter2" and
        # "password=[FILTERED]" are different fingerprints.
        #
        # application_id is deliberately absent. Resolving it means
        # FindOrCreateApplication -- a DB write -- and this runs on
        # the request thread, where the gem promises no I/O. The worker
        # completes the hash with the application resolved, exactly as
        # FlushStormCounts#canonical_hash does for storm counts -- except for a
        # custom fingerprint, which is already complete and travels marked.
        identity = capture_identity_parts(exception, context)

        # Scrub BEFORE anything is serialized: ActiveJob JSON-encodes the
        # payload on this (the request) thread, and an invalid byte in the
        # message, a backtrace line or the context would raise right here. The
        # identity above is still taken from the raw exception, exactly as the
        # sync path takes it, so grouping is unchanged.
        #
        # Size limits come first of all: the scrub, the redaction below and
        # ActiveJob's JSON encoding all run on this thread, and a megabyte
        # message or body must not cost the request that much work.
        if context[:request_params].is_a?(String)
          context = context.merge(request_params: Services::CaptureLimits.request_params(context[:request_params]))
        end
        # What the host added goes as the one hash the row will hold: a record as
        # its reference, since a queued record is looked up by the job and the
        # capture lost if it is gone, and ActionController::Parameters as a Hash,
        # since the redaction below filters nothing else (hardening-1-0-rc2/REQ-203).
        if CONTEXT_PARAM_KEYS.any? { |key| context[key] }
          given = ValueObjects::ErrorContext.given_params(context)
          context = context.except(*CONTEXT_PARAM_KEYS).merge(params: given)
        end
        # The user goes as the id the row will hold: a record for the same reason,
        # and Current.user because Current is empty where the job runs.
        user_id = ValueObjects::ErrorContext.user_id_of(context)
        context = context.except(:current_user, :user).merge(user_id: user_id)
        # The message is limited below; redaction can then make it longer, so
        # the worker must not limit it again and misreport how much was cut.
        context = context.merge(_message_limited: true)
        context = Services::EncodingSanitizer.scrub_deep(context)
        exception_data = Services::EncodingSanitizer.scrub_deep(
          class_name: exception.class.name,
          message: Services::CaptureLimits.message(exception.message),
          backtrace: exception.backtrace,
          cause_chain: serialize_cause_chain(exception)
        )

        # Redact BEFORE the payload crosses the queue boundary. Until now the
        # filter ran only just before the INSERT, so a durable adapter
        # (Sidekiq/Redis, Solid Queue) persisted the raw secret in its own
        # store, its backups, and any job-argument logging -- even though the
        # error row itself was correctly redacted.
        #
        # Breadcrumbs, locals and instance variables are already filtered by
        # their own collectors (BreadcrumbCollector.filter_sensitive,
        # VariableSerializer.filter_serialized) before they are put in the
        # context above, so this covers the rest: message, cause chain, request
        # params and request URL -- the four keys filter_attributes touches.
        exception_data, context = redact_async_payload(exception_data, context)
        context = context.merge(identity)

        # Stamp WHEN and WHAT RELEASE this event was captured under, before it
        # crosses the queue. Both used to be resolved by the worker from
        # Time.current and its own process configuration, so a queue backed up
        # across a deploy gave the event the drain time and the new release --
        # an error captured at 12:00 under v1 and drained at 14:00 under v2 was
        # stored as 14:00/v2, and release comparison blamed the wrong build.
        # The row's created_at still records when the worker wrote it, so queue
        # lag stays observable. A capture that waited for the host's
        # transaction was stamped when it was reported (at_report_time).
        unless context.key?(:_captured_at)
          context = context.merge(_captured_at: (normalized_occurred_at(context) || Time.current).iso8601(6))
        end
        context = context.merge(_app_version: capture_app_version) unless context.key?(:_app_version)
        context = context.merge(_git_sha: capture_git_sha) unless context.key?(:_git_sha)
        # The root this backtrace's paths are under: a worker on the next
        # release has another (hardening-1-0-rc2/REQ-154).
        root = Services::BacktraceProcessor.rails_root_prefix
        context = context.merge(_root: Services::EncodingSanitizer.scrub(root)) if root

        # Storm shedding: :lite captures skip ALL pre-enqueue context harvest —
        # this is request-thread CPU, the most valuable thing to shed.
        lite = storm_lite?(context)

        # Harvest breadcrumbs NOW (before job dispatch — different thread won't
        # have them), unless they were taken when a capture that waited for
        # the host's transaction was reported.
        if !lite && RailsErrorDashboard.configuration.enable_breadcrumbs && !context.key?(:_serialized_breadcrumbs)
          context = context.merge(_serialized_breadcrumbs: report_trail)
        end

        # Capture system health NOW (metrics are time-sensitive, different thread = different state)
        if !lite && RailsErrorDashboard.configuration.enable_system_health && !context.key?(:_serialized_system_health)
          context = context.merge(_serialized_system_health: Services::SystemHealthSnapshot.capture)
        end

        # Capture local variables NOW (TracePoint attaches to exception, must extract before job dispatch)
        if !lite && RailsErrorDashboard.configuration.enable_local_variables
          begin
            raw_locals = Services::LocalVariableCapturer.extract(exception)
            if raw_locals.is_a?(Hash) && raw_locals.any?
              context = context.merge(_serialized_local_variables: Services::VariableSerializer.call(raw_locals))
            end
          rescue => e
            RailsErrorDashboard::Logger.debug("Async local variable serialization failed: #{e.message}")
          end
        end

        # Capture instance variables NOW (same reason — attached to exception object)
        if !lite && RailsErrorDashboard.configuration.enable_instance_variables
          begin
            raw_ivars = Services::LocalVariableCapturer.extract_instance_vars(exception)
            if raw_ivars.is_a?(Hash) && raw_ivars.any?
              context = context.merge(_serialized_instance_variables: Services::VariableSerializer.call(
                raw_ivars,
                max_count: RailsErrorDashboard.configuration.instance_variable_max_count,
                additional_filter_patterns: RailsErrorDashboard.configuration.instance_variable_filter_patterns
              ))
            end
          rescue => e
            RailsErrorDashboard::Logger.debug("Async instance variable serialization failed: #{e.message}")
          end
        end

        # Everything the job carries is built above, on the request thread.
        # Only the enqueue is deferred: it is the one step that talks to the
        # queue's store (seven statements with Solid Queue on PostgreSQL), and
        # the closure holds plain data, so it reads nothing ErrorCatcher's
        # ensure clears before the callback runs (decision 0009).
        callbacks = response_finished_callbacks
        if callbacks
          callbacks << proc { |*| enqueue_after_response(exception, exception_data, context) }
          nil
        else
          enqueue_async(exception, exception_data, context)
        end
      end

      # The server's rack.response_finished array for the request this thread
      # is serving, or nil outside a request, under a server without the hook,
      # or with the middleware off. ErrorCatcher keeps the env for exactly the
      # length of the request, so a later capture on a reused thread sees nil.
      def self.response_finished_callbacks
        env = Thread.current[:rails_error_dashboard_request_env]
        return nil unless env.is_a?(Hash)

        callbacks = env["rack.response_finished"]
        callbacks if callbacks.is_a?(Array) && !callbacks.frozen?
      end

      # Runs inside the server once the response has gone. Puma rescues a
      # raising callback and logs it only at debug level, so nothing may
      # escape: a failed enqueue already falls back to sync logging, and this
      # rescue covers that fallback failing too. ScriptError too: under :inline
      # the capture job runs here, and NotImplementedError and LoadError pass
      # `rescue => e` (hardening-1-0-rc2, REQ-63).
      def self.enqueue_after_response(exception, exception_data, context)
        enqueue_async(exception, exception_data, context)
        nil
      rescue StandardError, ScriptError => e
        Services::CaptureFailureLog.report("Commands::LogError.enqueue_after_response", e, exception) do
          "Capture after the response failed: #{e.class} - #{e.message}"
        end
        nil
      end

      # Enqueue the async job using ActiveJob, falling back to sync logging.
      # The queue adapter (:sidekiq, :solid_queue, :async) is configured separately
      #
      # With isolate_capture_writes the enqueue runs in the writing role with
      # writes allowed, and a connection it checks out (a queue in a database)
      # waits at most capture_connection_timeout (hardening-1-0-rc2, REQ-18,
      # REQ-20). A queue that needs no connection, such as Sidekiq's, waits for
      # none. This can run after the response, so nothing is leased on the
      # request thread (REQ-53).
      def self.enqueue_async(exception, exception_data, context)
        return enqueue_job(exception, exception_data, context) unless RailsErrorDashboard.configuration.isolate_capture_writes

        Services::CaptureWriteGuard.allow_writes do
          Services::CaptureWriteGuard.lease { enqueue_job(exception, exception_data, context) }
        end
      end

      def self.enqueue_job(exception, exception_data, context)
        begin
          # OTel: emit a capture span around the enqueue itself. The real capture
          # work runs in the job (which starts its own root span via .new(...).call).
          # For the async path the span here measures *enqueue latency only* — used
          # to detect queue-adapter backpressure or Redis slowness.
          Integrations::Tracer.in_span(
            "capture_error",
            kind: :capture,
            attributes: build_capture_span_attributes(exception, was_async: true)
          ) do |_span|
            job = AsyncErrorLoggingJob.perform_later(exception_data, context)

            # A raise is not the only way a handoff fails. From Rails 7.2
            # perform_later swallows ActiveJob::EnqueueError and returns false
            # (an aborting enqueue callback does the same), so without this
            # check the capture is dropped silently: no queued job, no row.
            # The storm gate has always checked this; ordinary capture did not.
            unless ApplicationJob.enqueued?(job)
              raise EnqueueFailed, ApplicationJob.enqueue_failure_reason(job)
            end
          end
        rescue => e
          # The queue's database had no connection within
          # capture_connection_timeout. A sync write would wait for one again,
          # so the capture gives up after that one wait (REQ-20).
          if e.is_a?(ActiveRecord::ConnectionTimeoutError) && RailsErrorDashboard.configuration.isolate_capture_writes
            Services::CaptureFailureLog.report("Commands::LogError.enqueue_job (no connection in time)", e, exception) do
              "Capture gave up: no database connection for the enqueue within the capture's timeout (#{e.class})"
            end
            return nil
          end

          # Queue adapter failed (e.g., Redis down for Sidekiq), or the job
          # never reached the queue. Fall back to sync logging so the error is
          # still captured. Without this rescue, the exception propagates back
          # to ErrorReporter, which re-reports it via Rails.error.report →
          # infinite recursion (issue #114).
          Services::CaptureFailureLog.report("Commands::LogError.enqueue_job", e, exception) do
            "Async enqueue failed (#{e.class}: #{e.message}), falling back to sync logging"
          end
          # The raw exception goes to the sync path, so its message has not
          # been limited, whatever the half-built payload says.
          new(exception, context.except(:_message_limited)).call
        end
      end
      private_class_method :enqueue_job

      # The opaque half of the canonical fingerprint, computed from the RAW
      # exception before the payload is redacted for the queue.
      #
      # This is a digest, not the identity parts themselves: an earlier version
      # shipped `normalized_message` and put the very secret the redaction had
      # just removed straight back on the queue. normalize_message replaces
      # hex, digits and quoted strings -- it has no notion of secrets.
      #
      # Returns the context fragment that carries it to the worker.
      #
      # A custom fingerprint lambda already yields a complete, message-free
      # value: sync capture and the storm gate store it as the error_hash as
      # is. It is marked _identity_custom so the worker passes it through too;
      # completing it with the application id grouped the same error under a
      # different hash whenever it went through the queue.
      #
      # Otherwise _identity is the v2 identity and _identity_v1 the v1 one, so
      # the worker can still find a group created before v2 (REQ-5).
      # _identity_version marks the pair: a job queued by rc.1 or earlier has
      # no version, and its _identity is v1 (REQ-6).
      def self.capture_identity_parts(exception, context)
        identities = Services::ErrorHashGenerator.identities(exception, context)
        return { _identity: identities[:custom], _identity_custom: true } if identities[:custom]

        { _identity: identities[:v2], _identity_v1: identities[:v1], _identity_version: 2 }
      rescue => e
        # No identity simply means the worker recomputes the hash from the
        # (redacted) payload, which is the pre-existing behaviour.
        RailsErrorDashboard::Logger.debug(
          "capture_identity_parts failed: #{e.class} - #{e.message}"
        )
        {}
      end

      # Apply the storage filter to everything secret-bearing that crosses the
      # queue, reusing SensitiveDataFilter so the queue and the database are
      # redacted by ONE policy rather than two that can drift.
      def self.redact_async_payload(exception_data, context)
        return [ exception_data, context ] unless RailsErrorDashboard.configuration.filter_sensitive_data

        filtered = Services::SensitiveDataFilter.filter_attributes(
          message: exception_data[:message],
          request_params: context[:request_params],
          request_url: context[:request_url],
          exception_cause: exception_data[:cause_chain]&.to_json
        )

        exception_data = exception_data.merge(message: filtered[:message])
        if exception_data[:cause_chain] && filtered[:exception_cause]
          begin
            exception_data = exception_data.merge(
              cause_chain: JSON.parse(filtered[:exception_cause], symbolize_names: true)
            )
          rescue JSON::ParserError
            # Keep the filtered-but-unparsed chain out of the payload entirely
            # rather than shipping the raw one.
            exception_data = exception_data.merge(cause_chain: nil)
          end
        end

        context = context.merge(request_params: filtered[:request_params]) if context.key?(:request_params)
        context = context.merge(request_url: filtered[:request_url]) if context.key?(:request_url)

        # request_params is only one of the shapes that becomes the stored
        # params: ErrorContext#extract_params also folds in :params,
        # :additional_context, :metadata and the job/sidekiq keys. Those crossed
        # the queue raw, so the row was redacted while the secret sat in the
        # queue's backing store -- exactly the drift this method exists to
        # prevent. ParameterFilter takes a Hash directly; filter_json_string is
        # no use here because these are Hashes, not JSON strings.
        param_filter = Services::SensitiveDataFilter.parameter_filter
        if param_filter
          CONTEXT_PARAM_KEYS.each do |key|
            value = context[key]
            next unless value.is_a?(Hash)

            context = context.merge(key => param_filter.filter(value))
          end
        else
          # No filter, no params: withheld rather than queued raw (fail closed).
          context = context.except(*CONTEXT_PARAM_KEYS)
        end

        # The raw session ID must not sit in Redis / Solid Queue either.
        if context[:session_id]
          context = context.merge(session_id: Services::SensitiveDataFilter.digest_session_id(context[:session_id]))
        end

        [ exception_data, context ]
      rescue => e
        # Never fail a capture over redaction, and never ship the raw payload
        # either: withhold what redaction was meant to clean (fail closed). The
        # identity was taken from the raw exception, so grouping is unchanged.
        Services::CaptureFailureLog.report("Commands::LogError.redact_async_payload", e) do
          "Async payload redaction failed: #{e.class} - #{e.message}"
        end
        withheld = Services::SensitiveDataFilter::FILTERED_REPLACEMENT
        exception_data = exception_data.merge(message: withheld, cause_chain: nil)
        context = context.except(*CONTEXT_PARAM_KEYS, :session_id)
        context = context.merge(request_params: withheld) unless context[:request_params].nil?
        context = context.merge(request_url: withheld) unless context[:request_url].nil?
        [ exception_data, context ]
      end

      # A capture's context as RED stores it, for the detail a failed capture
      # writes at debug (hardening-1-0-rc2, REQ-57, REQ-59): the fields
      # ErrorContext keeps, filtered as the async payload is. Never the hash as
      # given: it can hold the request itself, whose inspect carries the URL
      # with its query string. With filter_sensitive_data off the row keeps the
      # raw params and URL, but the log never gets them, at any level.
      # @param context [Hash]
      # @return [Hash]
      def self.loggable_context(context)
        stored = ValueObjects::ErrorContext.new(context, context[:source]).to_h
        return redact_async_payload({}, stored).last if RailsErrorDashboard.configuration.filter_sensitive_data

        withheld = Services::SensitiveDataFilter::FILTERED_REPLACEMENT
        stored.except(:session_id).merge(request_params: withheld, request_url: withheld)
      rescue StandardError
        {}
      end

      # A reported exception's message as RED stores it.
      # @param exception [Exception]
      # @return [String]
      def self.loggable_message(exception)
        Services::SensitiveDataFilter.filter_attributes(message: exception.message.to_s)[:message]
      rescue StandardError
        Services::SensitiveDataFilter::FILTERED_REPLACEMENT
      end

      # Serialize cause chain for async job serialization
      # Returns an array of hashes (not JSON string) for ActiveJob compatibility
      def self.serialize_cause_chain(exception)
        return nil unless exception.respond_to?(:cause) && exception.cause

        chain = []
        current = exception.cause
        seen = Set.new
        depth = 0

        while current && depth < 5
          break if seen.include?(current.object_id)
          seen.add(current.object_id)

          chain << {
            class_name: current.class.name,
            # The same 1,000 characters the sync CauseChainExtractor keeps: the
            # filter runs over these on the request thread.
            message: current.message&.to_s&.slice(0, Services::CauseChainExtractor::MAX_MESSAGE_LENGTH),
            backtrace: current.backtrace&.first(20)&.map { |line| Services::BacktraceProcessor.shorten_gem_path(Services::EncodingSanitizer.scrub(line)) }
          }

          current = current.respond_to?(:cause) ? current.cause : nil
          depth += 1
        end

        chain.empty? ? nil : chain
      rescue => e
        RailsErrorDashboard::Logger.debug("Cause chain serialization failed: #{e.message}")
        nil
      end
      private_class_method :serialize_cause_chain

      # @param exception [Exception] the exception to capture
      # @param context [Hash] request/job context
      # @param worker [Boolean] true when a background job is the caller.
      #   The capture path's blanket rescue exists so a failing capture can
      #   never break a user's request (safety rule 1). A worker has the
      #   opposite obligation: if the error store was unreachable, the job did
      #   NOT deliver the capture, and saying otherwise discards the payload.
      #   In worker mode an unreachable-store failure is re-raised so Active
      #   Job can retry it; every other failure is still swallowed.
      def initialize(exception, context = {}, worker: false)
        @exception = exception
        # Invalid bytes anywhere in the context would raise as soon as it is
        # JSON-encoded (ErrorContext does that in its constructor). A clean
        # context costs one scan and its strings come back as the same objects.
        @context = Services::EncodingSanitizer.scrub_deep(context)
        @worker = worker
      end

      # The sync write. With isolate_capture_writes it runs in the writing role
      # with writes allowed, holding one connection of RED's pool, and any
      # connection checkout waits at most capture_connection_timeout
      # (hardening-1-0-rc2, REQ-18, REQ-20). RED's own capture job (worker:
      # true) isn't the host's request: it keeps the pool's own wait, and a
      # connection timeout there is retried (maintainer's decision,
      # 2026-11-24).
      #
      # Its writes have one time limit between them for SQLite's write lock,
      # before Rails 8: as long as it waits for a connection in the host's
      # request, longer in RED's own job (hardening-1-0-rc2/REQ-130).
      def call
        wait = @worker ? ErrorLogsRecord::WRITE_WAIT : Services::CaptureWriteGuard.connection_timeout
        ErrorLogsRecord.with_write_wait(wait) do
          next capture if @worker || !RailsErrorDashboard.configuration.isolate_capture_writes

          Services::CaptureWriteGuard.allow_writes do
            Services::CaptureWriteGuard.lease(ErrorLogsRecord) { capture }
          end
        end
      end

      def capture
        # OTel: parent capture span. Wraps the entire sync capture path so
        # operators can audit how long error capture takes from their existing
        # tracing pipeline. Child spans (breadcrumbs, health, notifications)
        # nest under this one automatically via OTel context propagation.
        #
        # The span lives INSIDE the rescue clause — if span setup itself fails,
        # the Tracer runs this block once with a no-op span, and anything that
        # still escapes is caught by the outer rescue below. Defense in depth.
        # When this block raises, the façade records the exception on the span
        # and re-raises it exactly once; it never re-runs the block.
        Integrations::Tracer.in_span(
          "capture_error",
          kind: :capture,
          attributes: self.class.build_capture_span_attributes(@exception, was_async: false)
        ) do |span|
        started_at = Time.current
        # Check if this exception should be logged (ignore list + sampling).
        # Skipped when self.call already filtered (re-rolling the sampling
        # dice here would square the effective rate).
        if !@context[:_pre_filtered] && !Services::ExceptionFilter.should_log?(@exception)
          span&.set_attribute("rails_error_dashboard.filtered", true)
          next nil
        end

        # Storm shedding: :lite captures keep the error + occurrence row but
        # shed context payloads (breadcrumbs/health/locals/ivars).
        storm_lite = self.class.storm_lite?(@context)
        span&.set_attribute("rails_error_dashboard.storm_degraded", true) if storm_lite

        error_context = ValueObjects::ErrorContext.new(@context, @context[:source])

        # When the application can't be looked up, the capture ends as after
        # any failed write, in the rescue below: one failure line and nil, or a
        # raise in a worker, whose job tries again. It isn't filed under another
        # application (hardening-1-0-rc2/REQ-112), nor asked for twice: on a
        # starved pool that waits twice, on the request's thread (REQ-21).
        application = FindOrCreateApplication.call
        span&.set_attribute("rails_error_dashboard.application", application.name.to_s) if application.respond_to?(:name)

        # Build error attributes
        truncated_backtrace = Services::BacktraceProcessor.truncate(@exception.backtrace, root: capture_root)
        attributes = {
          application_id: application.id,
          # The reported type wins over the reconstructed class: an async
          # capture of a type with no Ruby class here (a frontend error) is
          # rebuilt as StandardError, and that name must not become the group
          # identity. Falls back to the real class for every ordinary capture.
          error_type: reported_error_type || @exception.class.name,
          # Limited before the filter, so its regexes see bounded input; the
          # fingerprint below hashes the raw message, so grouping is unchanged.
          # An async capture's message was limited on the request thread.
          message: @context[:_message_limited] ? @exception.message : Services::CaptureLimits.message(@exception.message),
          backtrace: truncated_backtrace,
          user_id: ErrorLog.storable_user_id(error_context.user_id),
          request_url: error_context.request_url,
          request_params: Services::CaptureLimits.request_params(error_context.request_params),
          user_agent: error_context.user_agent,
          ip_address: error_context.ip_address,
          platform: error_context.platform,
          controller_name: error_context.controller_name,
          action_name: error_context.action_name,
          # Three sources, most specific first. A caller-supplied event time
          # (ManualErrorReporter documents it, already clamped to not-future by
          # ErrorContext) beats the capture-time stamp carried across the queue
          # (see call_async), which in turn beats this worker's clock. Ordinary
          # synchronous captures supply neither and fall through to now.
          occurred_at: error_context.occurred_at || captured_at_from_context || Time.current
        }

        # Enriched request context (if columns exist)
        enrich_with_request_context(attributes, error_context)

        # Extract exception cause chain (if column exists)
        if ErrorLog.column_names.include?("exception_cause")
          cause_json = Services::CauseChainExtractor.call(@exception)
          # Fall back to pre-serialized cause chain from async job context
          cause_json ||= build_cause_json_from_context
          attributes[:exception_cause] = cause_json
        end

        # Generate error hash for deduplication (including controller/action context and application)
        #
        # On the async path the identity was captured from the RAW exception
        # before the payload was redacted for the queue; completing it here
        # with application_id keeps grouping identical to the sync path, where
        # the hash is taken before filter_attributes runs.
        #
        # error_hash_v1 is the rc.1 hash, or nil. The lookup falls back to it
        # and moves a group it finds that way to error_hash (REQ-5).
        error_hash, error_hash_v1 = queued_hashes(application) || captured_hashes(application, error_context)

        #  Calculate backtrace signature for fuzzy matching (if column exists)
        if ErrorLog.column_names.include?("backtrace_signature")
          attributes[:backtrace_signature] = Services::BacktraceProcessor.calculate_signature(
            truncated_backtrace,
            locations: @exception.backtrace_locations
          )
        end

        #  Add git/release info if columns exist
        if ErrorLog.column_names.include?("git_sha")
          # The release the event was CAPTURED under, carried across the queue,
          # falling back to this process's own for a synchronous capture.
          attributes[:git_sha] = context_value(:_git_sha) || capture_git_sha
        end

        if ErrorLog.column_names.include?("app_version")
          # Same precedence as occurred_at above. The reporter's own version
          # wins over this server's -- for a mobile or frontend report they are
          # different and the client's is the useful one (documented by
          # ManualErrorReporter, previously discarded) -- then the release the
          # event was CAPTURED under carried across the queue, then this
          # process's own.
          attributes[:app_version] = error_context.app_version ||
                                      context_value(:_app_version) ||
                                      capture_app_version
        end

        # Add environment snapshot (if column exists)
        if ErrorLog.column_names.include?("environment_info")
          attributes[:environment_info] = Services::EnvironmentSnapshot.snapshot.to_json
        end

        # Environment awareness (if column exists). context wins so a sender
        # elsewhere can attribute an event to its own environment.
        if ErrorLog.column_names.include?("environment")
          attributes[:environment] = resolve_environment
        end

        # Where the backtrace this row is created with came from. Not part of
        # the fingerprint: a client report and a server capture of one error
        # stay one group.
        if ErrorLog.column_names.include?("backtrace_source")
          attributes[:backtrace_source] = capture_source
        end

        # Neutralise invalid bytes BEFORE filtering: the filter runs regexes,
        # which raise on an invalid string, and PostgreSQL rejects the INSERT.
        attributes = Services::EncodingSanitizer.scrub_deep(attributes)

        # Apply sensitive data filtering (on by default)
        attributes = Services::SensitiveDataFilter.filter_attributes(attributes)
        # [FILTERED] is longer than many values it replaces: params that were
        # just under the limit can be over it now.
        attributes[:request_params] = Services::CaptureLimits.request_params(attributes[:request_params])

        # Fit string metadata to its columns (after hashing, before writing)
        attributes = ErrorLog.clamp_string_attributes(attributes)

        # Harvest breadcrumbs (if enabled and column exists)
        if !storm_lite && ErrorLog.column_names.include?("breadcrumbs") && RailsErrorDashboard.configuration.enable_breadcrumbs
          # The envelope wins when there is one, an empty one included.
          #
          # An async capture, and one that waited for the host's transaction,
          # took its trail when it was reported and carries it here. What is on
          # this thread's trail by now is a worker's activity, or what the host
          # has done since the report: not this error's, so it is neither
          # stored nor taken from the error it does belong to
          # (hardening-1-0-rc2/REQ-139). Whoever opened that trail closes it: a
          # job's around_perform, a request's ErrorCatcher.
          serialized = @context[:_serialized_breadcrumbs] || @context["_serialized_breadcrumbs"]

          # A failing job's trail, snapshotted by the around_perform on its way
          # out. Active Job reports a job error two frames OUTSIDE the callback
          # that owns the buffer, so by now the live buffer is already gone and
          # a current-thread harvest returns nothing -- the snapshot is the only
          # surviving copy. Consumed here, whoever wrote it.
          job_trail = Thread.current[Subscribers::BreadcrumbSubscriber::JOB_TRAIL_KEY]
          Thread.current[Subscribers::BreadcrumbSubscriber::JOB_TRAIL_KEY] = nil

          raw_breadcrumbs =
            if serialized.is_a?(Array)
              serialized
            else
              current = Services::BreadcrumbCollector.harvest
              job_trail.is_a?(Array) && job_trail.any? ? job_trail : current
            end

          if raw_breadcrumbs.is_a?(Array) && raw_breadcrumbs.any?
            filtered = Services::BreadcrumbCollector.filter_sensitive(raw_breadcrumbs)
            attributes[:breadcrumbs] = Services::EncodingSanitizer.scrub_deep(filtered).to_json
          end
        end

        # Capture system health snapshot (if enabled and column exists)
        if !storm_lite && ErrorLog.column_names.include?("system_health") && RailsErrorDashboard.configuration.enable_system_health
          health_data = @context[:_serialized_system_health] || Services::SystemHealthSnapshot.capture
          attributes[:system_health] = Services::EncodingSanitizer.scrub_deep(health_data).to_json
        end

        # Capture local variables (if enabled and column exists)
        if !storm_lite && ErrorLog.column_names.include?("local_variables") && RailsErrorDashboard.configuration.enable_local_variables
          begin
            # Sync path: extract from exception ivar
            raw_locals = Services::LocalVariableCapturer.extract(@exception)
            # Async path fallback: use pre-serialized locals from call_async context
            raw_locals ||= @context[:_serialized_local_variables]
            if raw_locals.is_a?(Hash) && raw_locals.any?
              serialized = raw_locals == @context[:_serialized_local_variables] ? raw_locals : Services::VariableSerializer.call(raw_locals)
              attributes[:local_variables] = Services::EncodingSanitizer.scrub_deep(serialized).to_json
            end
          rescue => e
            RailsErrorDashboard::Logger.debug("Local variable serialization failed: #{e.message}")
          end
        end

        # Capture instance variables (if enabled and column exists)
        if !storm_lite && ErrorLog.column_names.include?("instance_variables") && RailsErrorDashboard.configuration.enable_instance_variables
          begin
            # Sync path: extract from exception ivar
            raw_ivars = Services::LocalVariableCapturer.extract_instance_vars(@exception)
            # Async path fallback: use pre-serialized ivars from call_async context
            raw_ivars ||= @context[:_serialized_instance_variables]
            if raw_ivars.is_a?(Hash) && raw_ivars.any?
              serialized = if raw_ivars == @context[:_serialized_instance_variables]
                raw_ivars
              else
                Services::VariableSerializer.call(
                  raw_ivars,
                  max_count: RailsErrorDashboard.configuration.instance_variable_max_count,
                  additional_filter_patterns: RailsErrorDashboard.configuration.instance_variable_filter_patterns
                )
              end
              attributes[:instance_variables] = Services::EncodingSanitizer.scrub_deep(serialized).to_json
            end
          rescue => e
            RailsErrorDashboard::Logger.debug("Instance variable serialization failed: #{e.message}")
          end
        end

        # Find existing error or create new one
        # This ensures accurate occurrence tracking.
        #
        # _context_fidelity travels with the attributes so the grouping command
        # can tell a full capture from a shed one. A :lite capture carries no
        # context payloads by design, and must not be recorded as though it
        # refreshed the snapshot -- nor allowed to overwrite a good backtrace.
        # It is stripped before the INSERT (it is a signal, not a column).
        #
        # Only the SHED case is asserted here. "This capture was complete" and
        # "the stored snapshot is complete" are different claims: when the
        # grouping command keeps an earlier occurrence's user or locals beside
        # this one's URL, the row displays a mixture, and only that command can
        # see it. Passing nil lets it decide between "full" and "partial".
        #
        # The size net runs last, on everything the row and its occurrence
        # context will hold: MySQL rejects the whole INSERT for one TEXT value
        # over 65,535 bytes, and that used to lose the error.
        #
        # _application is the application found above. A new group is
        # validated against it, so the capture doesn't read the row it has just
        # read (hardening-1-0-rc2/REQ-99).
        #
        # _retry_limit is the one time limit for the retries of this write and
        # of the occurrence's below (hardening-1-0-rc2/REQ-172).
        attributes = ErrorLog.clamp_text_attributes(attributes)
        retry_limit = FindOrIncrementError::RetryLimit.new
        error_log = ErrorLog.find_or_increment_by_hash(
          error_hash,
          attributes.merge(error_hash: error_hash, _error_hash_v1: error_hash_v1, _context_fidelity: storm_lite ? "lite" : nil,
                           _application: application, _retry_limit: retry_limit)
        )

        # OTel: now that the error_log exists, attach its id + dedup flag + severity
        # to the parent capture span so operators can correlate to dashboard URLs.
        if span && error_log
          span.set_attribute("rails_error_dashboard.error_id", error_log.id) if error_log.id
          span.set_attribute("rails_error_dashboard.deduplicated", error_log.occurrence_count.to_i > 1)
          span.set_attribute("rails_error_dashboard.severity", error_log.severity.to_s) if error_log.respond_to?(:severity) && error_log.severity
        end

        #  Track individual error occurrence for co-occurrence analysis (if table exists)
        if defined?(ErrorOccurrence) && ErrorOccurrence.table_exists?
          begin
            occurrence_attrs = {
              error_log: error_log,
              occurred_at: attributes[:occurred_at],
              user_id: ErrorLog.storable_user_id(attributes[:user_id], model: ErrorOccurrence),
              request_id: error_context.request_id,
              # Digest, not the raw ID -- it is a bearer credential. Idempotent,
              # so a value already digested at the queue boundary passes through.
              session_id: Services::SensitiveDataFilter.storable_session_id(error_context.session_id)
            }
            # The release THIS event happened under. The group keeps its first
            # release; per-release counts come from here (ReleaseTimeline).
            occurrence_columns = ErrorOccurrence.column_names
            occurrence_attrs[:app_version] = attributes[:app_version] if occurrence_columns.include?("app_version")
            occurrence_attrs[:git_sha] = attributes[:git_sha] if occurrence_columns.include?("git_sha")
            occurrence_attrs[:capture_source] = capture_source if occurrence_columns.include?("capture_source")
            occurrence_attrs = Services::EncodingSanitizer.scrub_deep(occurrence_attrs)
            store_occurrence(ErrorOccurrence.clamp_string_attributes(occurrence_attrs), attributes, retry_limit)
          rescue => e
            Services::CaptureFailureLog.report("Commands::LogError#capture (occurrence)", e, @exception) do
              "Failed to create error occurrence: #{e.message}"
            end
          end
        end

        # Send notifications for new errors and reopened errors (with throttling).
        # Muted errors skip notification dispatch but still fire plugin events.
        if error_log.occurrence_count == 1
          maybe_notify(error_log, first_occurrence: true) { Services::NotificationThrottler.severity_meets_minimum?(error_log) }
          PluginRegistry.dispatch(:on_error_logged, error_log)
          trigger_callbacks(error_log)
          emit_instrumentation_events(error_log)
        elsif error_log.just_reopened
          maybe_notify(error_log, respect_cooldown: true) { Services::NotificationThrottler.severity_meets_minimum?(error_log) }
          PluginRegistry.dispatch(:on_error_reopened, error_log)
          trigger_callbacks(error_log)
          emit_instrumentation_events(error_log)
        else
          maybe_notify(error_log) { Services::NotificationThrottler.threshold_reached?(error_log) }
          PluginRegistry.dispatch(:on_error_recurred, error_log)
        end
        notify_test_error(error_log, started_at) if @context[TEST_ERROR_NOTIFY]

        #  Check for baseline anomalies
        check_baseline_anomaly(error_log)

        error_log
        end
      rescue => e
        # Don't let error logging cause more errors - fail silently
        # CRITICAL: Log but never propagate exception
        # The Context line prints the context as RED stores it: @context holds
        # request.params and the URL before RED filters them, and printed
        # passwords and tokens at :error in 1.0.0-rc.1 (hardening-1-0-rc2,
        # REQ-57, REQ-59).
        Services::CaptureFailureLog.report("Commands::LogError#capture", e, @exception) do
          [
            "LogError command failed: #{e.class} - #{e.message}",
            ("Original exception: #{@exception.class} - #{self.class.loggable_message(@exception)}" if @exception),
            "Context: #{self.class.loggable_context(@context).inspect[0, 500]}",
            e.backtrace&.first(5)&.join("\n")
          ]
        end

        # A worker must not report a delivery it did not make. Only the
        # store-unavailable failures are re-raised (they are worth another
        # attempt); a payload problem would fail identically on every retry,
        # so it stays swallowed here as it always has.
        raise if @worker && RETRYABLE_STORE_ERRORS.any? { |klass| e.is_a?(klass) }

        nil # Explicitly return nil, never raise
      end
      private :capture

      private

      # The occurrence and its own copy of the context the error row just got, in
      # one transaction (hardening-1-0-rc2/REQ-136; see RecordOccurrenceContext).
      # A deadlock ends both on MySQL, so the occurrence is then written again,
      # alone: its context is never worth it. And again, by the rule its group is
      # written by (FindOrIncrementError#again?): until the capture's retry_limit
      # is over, which its group's write may have started, but not once the
      # write was done nor inside a caller's transaction
      # (hardening-1-0-rc2/REQ-155, REQ-172). The first deadlock always gets a
      # second try, or the group would count an event with no row: on PostgreSQL,
      # which finds a deadlock after a second, the group's own uses up the time.
      def store_occurrence(occurrence_attrs, attributes, retry_limit)
        deadlocked = false
        begin
          written = false
          ErrorOccurrence.write_transaction do
            occurrence = ErrorOccurrence.create(occurrence_attrs)
            RecordOccurrenceContext.call(occurrence, attributes) if occurrence.persisted? && !deadlocked
            written = true
          end
        rescue ActiveRecord::Deadlocked
          over = !retry_limit.left.positive?
          raise if written || ErrorOccurrence.current_transaction.open? || (deadlocked && over)

          deadlocked = true
          retry
        end
      end

      # Dispatch notification if error is not muted and the throttle check passes.
      # Muted errors skip notifications but still fire plugin events/callbacks.
      # During a storm (breaker not closed) per-error notifications are
      # suppressed — a single storm notification replaces them.
      #
      # respect_cooldown is true only for the reopened path, which is the only one
      # the cooldown has ever applied to: a first occurrence and a threshold
      # milestone always notify. They still stamp the row, so an error reopened
      # minutes after its first notification is throttled.
      def maybe_notify(error_log, respect_cooldown: false, first_occurrence: false)
        return if error_log.muted?
        # wont_fix: the team has decided not to act on this error, so its
        # recurrences are counted and nothing else. Plugin events still fire,
        # exactly as they do for a muted error.
        return if error_log.status.to_s == "wont_fix"
        return if Services::StormProtection::Gate.notifications_suppressed?
        return unless Services::NotificationThrottler.environment_allowed?(error_log)
        return unless yield
        return if first_occurrence && burst_capped?

        # Claim, THEN send. The claim is a conditional UPDATE only one process can
        # win, so N workers reopening the same error send one notification, not
        # N. Recording after sending is what let every process through. The
        # jobs get the claim's time, so one that fails on every retry can hand
        # the claim back (hardening-1-0-rc2, REQ-31).
        claimed_at = Time.current
        return unless Services::NotificationThrottler.claim!(error_log, respect_cooldown: respect_cooldown, at: claimed_at)

        Services::ErrorNotificationDispatcher.call(error_log, claimed_at: claimed_at)
      rescue => e
        # The error row is already written by the time we get here. A channel
        # that cannot be reached (Redis down for the Slack job's enqueue, a
        # broken webhook config) must not take the capture down with it: the
        # caller asked us to record an error, and we did. Log, don't raise.
        Services::CaptureFailureLog.report("Commands::LogError#maybe_notify", e, @exception) do
          "Failed to dispatch notification for error #{error_log&.id}: #{e.class} - #{e.message}"
        end
      end

      # Send Test Error's write (TEST_ERROR_NOTIFY): if nothing above notified
      # during this write, notify now, past the throttle and the environment
      # list, as the button promises. Read from the row, not from a flag of
      # maybe_notify's, because a claim another process won also counts.
      def notify_test_error(error_log, since)
        stamp = error_log.class.where(id: error_log.id).pick(:last_notified_at)
        return if stamp.present? && stamp >= since

        Services::ErrorNotificationDispatcher.call(error_log)
      rescue => e
        Services::CaptureFailureLog.report("Commands::LogError#notify_test_error", e, @exception) do
          "Failed to dispatch the test error's notification for error #{error_log&.id}: #{e.class} - #{e.message}"
        end
      end

      # A bad deploy can produce hundreds of DISTINCT new errors, each a first
      # occurrence the per-error cooldown never sees. Past
      # config.notification_burst_limit per window, new-error notifications are
      # held back and ONE summary says so. Asked only for first occurrences that
      # were otherwise going to notify, and before the cooldown claim, so a
      # suppressed error is not stamped as notified. The error itself is already
      # stored; only the notification is dropped.
      def burst_capped?
        # Nothing can notify, so there is nothing to cap, and no summary to enqueue.
        return false unless Services::ErrorNotificationDispatcher.any_channel?

        case Services::NotificationThrottler.burst_decision
        when :summarize
          config = RailsErrorDashboard.configuration
          NotificationBurstSummaryJob.perform_later(
            limit: config.notification_burst_limit.to_i,
            window_seconds: config.notification_burst_window_seconds.to_i,
            locale: ApplicationJob.enqueue_locale
          )
          true
        when :suppress
          true
        else
          false
        end
      rescue => e
        # Fail-open: a cap that cannot decide must not cost a notification.
        RailsErrorDashboard::Logger.debug("burst cap check failed: #{e.class}: #{e.message}")
        false
      end

      # The environment this error is attributed to: an explicit context value
      # (truncated to the column) or the process-wide resolution. Never nil.
      def resolve_environment
        name = @context[:environment].to_s.strip
        return name[0, 64] unless name.empty?

        RailsErrorDashboard.configuration.current_environment
      end

      # Find or create application for multi-app support
      # Complete the fingerprint the request thread started, if it sent one.
      # The request thread hashed the identity parts into an opaque value (no
      # message text crosses the queue); this adds the application, which only
      # a worker can resolve. Same two stages as the sync path, so a capture
      # groups onto the same row whether it travelled through the queue or not.
      # A marked custom fingerprint is already the canonical hash, as it is on
      # the sync and storm paths. A job queued before the marker existed has
      # none and is completed as it was then, so it lands where it was headed.
      #
      # Returns [error_hash, error_hash_v1], or nil when no identity was sent.
      # A job queued by rc.1 or earlier has no _identity_version: its
      # _identity is v1, and it is counted under v1 alone (REQ-6).
      def queued_hashes(application)
        opaque = @context[:_identity]
        return nil unless opaque.is_a?(String) && opaque.present?
        return [ opaque, nil ] if @context[:_identity_custom] == true

        completed = Services::ErrorHashGenerator.complete(opaque, application.id)
        return [ completed, nil ] unless @context[:_identity_version] == 2

        v1 = @context[:_identity_v1]
        [ completed, v1.is_a?(String) && v1.present? ? Services::ErrorHashGenerator.complete(v1, application.id) : nil ]
      rescue => e
        RailsErrorDashboard::Logger.debug(
          "queued_hashes failed: #{e.class} - #{e.message}"
        )
        nil
      end

      # [error_hash, error_hash_v1] from the exception itself: the sync path,
      # or a job whose identity was lost. Controller and action come from the
      # error context, as rc.1's ErrorHashGenerator.call took them.
      def captured_hashes(application, error_context)
        identities = Services::ErrorHashGenerator.identities(
          @exception, @context,
          controller_name: error_context.controller_name,
          action_name: error_context.action_name
        )
        return [ identities[:custom], nil ] if identities[:custom]

        [
          Services::ErrorHashGenerator.complete(identities[:v2], application.id),
          Services::ErrorHashGenerator.complete(identities[:v1], application.id)
        ]
      rescue => e
        # A fault in the v2 recipe must not lose the capture: group it as
        # rc.1 did.
        RailsErrorDashboard::Logger.debug(
          "captured_hashes failed: #{e.class} - #{e.message}"
        )
        [
          Services::ErrorHashGenerator.call(
            @exception,
            controller_name: error_context.controller_name,
            action_name: error_context.action_name,
            application_id: application.id,
            context: @context
          ),
          nil
        ]
      end

      # Trigger notification callbacks for error logging: host code, on the
      # host's trail.
      def trigger_callbacks(error_log)
        Services::BreadcrumbCollector.with_trail { run_callbacks_for(error_log) }
      end

      def run_callbacks_for(error_log)
        # Trigger general error_logged callbacks
        RailsErrorDashboard.configuration.notification_callbacks[:error_logged].each do |callback|
          callback.call(error_log)
        rescue => e
          Services::CaptureFailureLog.report("Commands::LogError#trigger_callbacks (error_logged)", e, @exception) do
            "Error in error_logged callback: #{e.message}"
          end
        end

        # Trigger critical_error callbacks if this is a critical error
        if error_log.critical?
          RailsErrorDashboard.configuration.notification_callbacks[:critical_error].each do |callback|
            callback.call(error_log)
          rescue => e
            Services::CaptureFailureLog.report("Commands::LogError#trigger_callbacks (critical_error)", e, @exception) do
              "Error in critical_error callback: #{e.message}"
            end
          end
        end
      end

      # Emit ActiveSupport::Notifications instrumentation events
      def emit_instrumentation_events(error_log)
        # Payload for instrumentation subscribers
        payload = {
          error_log: error_log,
          error_id: error_log.id,
          error_type: error_log.error_type,
          message: error_log.message,
          severity: error_log.severity,
          platform: error_log.platform,
          occurred_at: error_log.occurred_at
        }

        # The subscribers are host code, on the host's trail.
        Services::BreadcrumbCollector.with_trail do
          # Emit general error_logged event
          ActiveSupport::Notifications.instrument("error_logged.rails_error_dashboard", payload)

          # Emit critical_error event if this is a critical error
          if error_log.critical?
            ActiveSupport::Notifications.instrument("critical_error.rails_error_dashboard", payload)
          end
        end
      rescue => e
        # AS::Notifications re-raises subscriber exceptions to the instrumenting
        # caller (fanout.rb#iterate_guarding_exceptions), so a host subscriber
        # on error_logged.rails_error_dashboard would otherwise abort a capture
        # whose row is already persisted.
        Services::CaptureFailureLog.report("Commands::LogError#emit_instrumentation_events", e, @exception) do
          "Failed to emit instrumentation events for error #{error_log&.id}: #{e.class} - #{e.message}"
        end
      end

      #  Check if error exceeds baseline and send alert if needed
      def check_baseline_anomaly(error_log)
        config = RailsErrorDashboard.configuration

        # Return early if baseline alerts are disabled or error is muted
        return unless config.enable_baseline_alerts
        return if error_log.muted?
        return if error_log.status.to_s == "wont_fix" # see maybe_notify
        return unless Services::NotificationThrottler.environment_allowed?(error_log)
        return unless defined?(Queries::BaselineStats)
        return unless defined?(BaselineAlertJob)

        # Get baseline anomaly info
        anomaly = error_log.baseline_anomaly(sensitivity: config.baseline_alert_threshold_std_devs)

        # Return if no anomaly detected
        return unless anomaly[:anomaly]

        # baseline_alert_severities lists ERROR severities (critical/high/
        # medium/low, as validated), not anomaly levels. Comparing it with
        # anomaly[:level] (elevated/high/critical) skipped every anomaly below
        # threshold + 1 sigma, and :medium/:low never matched at all.
        return unless config.baseline_alert_severities.include?(error_log.severity)

        # Enqueue alert job (which will handle throttling)
        BaselineAlertJob.perform_later(error_log.id, anomaly, ApplicationJob.enqueue_locale)

        RailsErrorDashboard::Logger.info(
          "Baseline alert queued for #{error_log.error_type} on #{error_log.platform}: " \
          "#{anomaly[:level]} (#{anomaly[:std_devs_above]&.round(1)}σ above baseline)"
        )
      rescue => e
        # Don't let baseline alerting cause errors
        Services::CaptureFailureLog.report("Commands::LogError#check_baseline_anomaly", e, @exception) do
          "Failed to check baseline anomaly: #{e.message}"
        end
      end

      # Add enriched request context fields if columns exist
      def enrich_with_request_context(attributes, error_context)
        column_names = ErrorLog.column_names

        attributes[:http_method] = error_context.http_method if column_names.include?("http_method")
        attributes[:hostname] = error_context.hostname if column_names.include?("hostname")
        attributes[:content_type] = error_context.content_type if column_names.include?("content_type")
        attributes[:request_duration_ms] = error_context.request_duration_ms if column_names.include?("request_duration_ms")
      end

      # Build cause chain JSON from pre-serialized async job context
      # Used when exception was reconstructed and has no Ruby cause
      def build_cause_json_from_context
        serialized = @context[:_serialized_cause_chain]
        return nil unless serialized.is_a?(Array) && serialized.any?

        chain = serialized.map do |entry|
          entry = entry.symbolize_keys if entry.respond_to?(:symbolize_keys)
          {
            class_name: entry[:class_name],
            message: entry[:message]&.to_s&.slice(0, 1000),
            backtrace: entry[:backtrace]&.first(20)
          }
        end

        chain.to_json
      rescue => e
        RailsErrorDashboard::Logger.debug("Failed to build cause JSON from context: #{e.message}")
        nil
      end

      # "#{Rails.root}/" where the error was raised, as call_async sent it: this
      # process's own for a synchronous capture, and for a job queued before the
      # root travelled (hardening-1-0-rc2/REQ-154).
      def capture_root
        root = context_value(:_root)
        root.is_a?(String) && root.end_with?("/") ? root : Services::BacktraceProcessor.rails_root_prefix
      end

      # The error type as REPORTED, carried across the queue by
      # AsyncErrorLoggingJob. Symbol or string key: ActiveJob's serializer
      # turns symbol keys into strings on the way through.
      def reported_error_type
        return nil unless @context.is_a?(Hash)

        (@context[:_reported_error_type] || @context["_reported_error_type"]).presence
      rescue StandardError
        nil
      end

      # Detect app version from VERSION file (fallback)
      def detect_version_from_file
        self.class.detect_version_from_file
      end

      # --- Capture-time envelope -------------------------------------------
      #
      # The release THIS process is running, resolved on the capture thread so
      # it can be stamped onto the payload before it crosses the queue. The
      # worker reads the stamp instead of asking its own configuration, which
      # is what made a queued event inherit the release it was drained under.

      # ONE normalization of a caller-supplied event time, shared by both
      # transports.
      #
      # ErrorContext#extract_occurred_at already parses Strings, clamps a
      # future time and rescues bad input -- but it runs in the WORKER on the
      # async path, long after this method's caller has already had to
      # serialize the value. Stamping the envelope by calling .iso8601 on the
      # raw input therefore raised NoMethodError for a String (a documented
      # ManualErrorReporter input form), the outer rescue in .call swallowed
      # it, and the capture vanished: nothing enqueued, no row, nothing logged
      # at error level. The sync path accepted the identical input.
      #
      # Normalizing here keeps ONE policy -- including the future clamp -- and
      # returns nil rather than raising, so an unparseable value costs the
      # timestamp and never the error itself (Safety Rule 1).
      # @return [Time, nil]
      def self.normalized_occurred_at(context)
        raw = context[:occurred_at] || context["occurred_at"]
        return nil if raw.nil? || (raw.respond_to?(:empty?) && raw.empty?)

        time = raw.is_a?(String) ? Time.zone.parse(raw) : raw
        return nil unless time.respond_to?(:to_time)

        [ time.to_time, Time.current ].min
      rescue StandardError => e
        RailsErrorDashboard::Logger.debug(
          "Unparseable occurred_at (#{e.class}); using capture time"
        )
        nil
      end

      def self.capture_app_version
        RailsErrorDashboard.configuration.app_version ||
          ENV["APP_VERSION"] ||
          detect_version_from_file
      end

      def self.capture_git_sha
        RailsErrorDashboard.configuration.git_sha ||
          ENV["GIT_SHA"] ||
          ENV["HEROKU_SLUG_COMMIT"] ||
          ENV["RENDER_GIT_COMMIT"] ||
          RailsErrorDashboard.detected_git_sha
      end

      def self.detect_version_from_file
        version_file = Rails.root.join("VERSION")
        return File.read(version_file).strip if File.exist?(version_file)
        nil
      rescue => e
        RailsErrorDashboard::Logger.debug("Could not detect version: #{e.message}")
        nil
      end

      # Symbol or string key: the async job round-trips the context through the
      # queue serializer, which turns symbol keys into strings.
      # "client" for a ManualErrorReporter report, "server" for every other
      # capture. Only the exact marker ManualErrorReporter sets counts.
      def capture_source
        context_value(:_capture_source) == "client" ? "client" : "server"
      end

      def context_value(key)
        return nil unless @context.is_a?(Hash)

        (@context[key] || @context[key.to_s]).presence
      rescue StandardError
        nil
      end

      def capture_app_version
        self.class.capture_app_version
      end

      def capture_git_sha
        self.class.capture_git_sha
      end

      # The capture-time stamp an async payload carries, or nil for a
      # synchronous capture (which has no queue hop and is already "now").
      def captured_at_from_context
        raw = context_value(:_captured_at)
        return nil if raw.blank?

        Time.zone ? Time.zone.parse(raw.to_s) : Time.parse(raw.to_s)
      rescue StandardError
        nil
      end
    end
  end
end
