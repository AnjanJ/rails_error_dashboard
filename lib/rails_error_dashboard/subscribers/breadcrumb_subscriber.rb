# frozen_string_literal: true

module RailsErrorDashboard
  module Subscribers
    # Registers ActiveSupport::Notifications subscribers for breadcrumb collection.
    #
    # Each subscriber appends breadcrumbs to the thread-local ring buffer via
    # BreadcrumbCollector.add. The subscribers are registered once at boot when
    # enable_breadcrumbs is true.
    #
    # SAFETY RULES (.claude/skills/host-app-safety/SKILL.md):
    # - Every subscriber wrapped in rescue => e; nil
    # - Never raise from subscriber callbacks
    # - Skip if buffer is nil (not in a request context)
    # - Filter out internal gem queries to avoid recursion, and the gem's own
    #   transactions, cache reads and writes: a trail is what the host did
    class BreadcrumbSubscriber
      SQL_MESSAGE_MAX = 200

      # Where a failing job's trail waits for the reporter.
      #
      # ActiveJob reports a job error OUTSIDE the frame that runs
      # `run_callbacks :perform`: perform_now's `rescue Exception` is one frame
      # out (activejob execution.rb), and the report itself fires two frames
      # further out still, from the :execute around-callback that the railtie
      # registers (ExecutionWrapper.wrap's `rescue Exception` ->
      # error_reporter.report). By the time LogError runs, our ensure has
      # already cleared the buffer. So we snapshot on the way out and leave the
      # snapshot here for LogError to pick up.
      JOB_TRAIL_KEY = :rails_error_dashboard_job_breadcrumb_trail

      # Set while a RED model runs a transaction of its own (own_transaction).
      OWN_TRANSACTION_KEY = :rails_error_dashboard_own_transaction

      # Every key RED itself uses in Rails.cache, but the rate limiter's (see
      # own_cache_key?). A store reports a key with its namespace, if any, in
      # front. The names a host could well use too (dashboard_stats, source_code)
      # are matched with what RED puts after them: the cache generation, which is
      # 0 or a clock in milliseconds, or the gem's version. A new use of the
      # cache is added here; own_cache_keys_breadcrumbs_spec.rb fails until it is.
      OWN_CACHE_KEY = %r{
        (?:\A|:)
        (?:
          error_dashboard/application_id/ |
          red/(?:cache_gen\z|(?:columns|retention_overdue|issue_state|issue_comments)/) |
          (?:dashboard_stats/[^/]*|analytics_stats/\d+/[^/]*|filter_options/[^/]*)/(?:0|\d{13,})(?:/|\z) |
          source_code/#{Regexp.escape(RailsErrorDashboard::VERSION)}/ |
          git_blame/ |
          views/rails_error_dashboard/
        )
      }x

      # The file store reports the path of an entry's file, whose name is the key
      # URL-encoded, below two directories named after its checksum.
      FILE_STORE_ENTRY = %r{\A.*/\h{3}/\h{3}/(.+)\z}

      # Event subscriptions managed by this class
      @subscriptions = []

      class << self
        attr_reader :subscriptions

        # Register all breadcrumb subscribers
        # @return [Array] Array of subscription objects
        def subscribe!
          @subscriptions = []

          @subscriptions << subscribe_sql
          @subscriptions << subscribe_controller
          @subscriptions << subscribe_cache_read
          @subscriptions << subscribe_cache_write
          @subscriptions << subscribe_job
          @subscriptions << subscribe_mailer
          @subscriptions << subscribe_deprecation

          @subscriptions
        end

        # Open a breadcrumb buffer around every Active Job perform, so a job
        # that fails outside a request still has an activity trail.
        #
        # Idempotent: the callback list belongs to ActiveJob::Base, and a
        # second registration would open and close the buffer twice per job.
        #
        # The config check is INSIDE the callback, not around this method.
        # enable_breadcrumbs defaults to false and the callback list is fixed
        # once the class loads, so gating registration would permanently
        # disable job breadcrumbs for any host that enables the feature in an
        # initializer running after the engine's.
        # @return [Boolean] true when the callback was installed
        def install_job_buffer!
          return false if @job_buffer_installed
          return false unless defined?(ActiveJob::Base)

          @job_buffer_installed = true
          ActiveSupport.on_load(:active_job) do
            around_perform do |job, block|
              collector = RailsErrorDashboard::Services::BreadcrumbCollector
              subscriber = RailsErrorDashboard::Subscribers::BreadcrumbSubscriber

              # Drop any snapshot a previous perform on this pooled thread left
              # behind. This, not the ensure below, is what bounds the leak:
              # discard_on (and a host rescue_from) can swallow an exception so
              # that nothing is ever reported and nothing ever consumes the
              # snapshot. At most one job's serialized trail survives, and only
              # until this thread's very next perform.
              Thread.current[subscriber::JOB_TRAIL_KEY] = nil

              owned =
                if RailsErrorDashboard.configuration.enable_breadcrumbs &&
                   !subscriber.capture_job?(job)
                  collector.init_buffer_unless_present
                else
                  false
                end

              completed = false
              begin
                block.call
                completed = true
              ensure
                # Snapshot BEFORE clearing, and only when the job did not
                # finish normally -- see JOB_TRAIL_KEY: the error is reported
                # two frames outside this one, long after the clear.
                #
                # `completed`, not a `rescue Exception`, because retry_on and
                # discard_on with `report: true` report the error and then
                # return normally: no exception passes through here, yet the
                # capture still needs the trail.
                #
                # Gated on `owned`: a job running inline inside a request must
                # not copy out -- or clear -- a buffer the request owns.
                if owned && !completed
                  begin
                    trail = collector.current_breadcrumbs
                    Thread.current[subscriber::JOB_TRAIL_KEY] = trail if trail.is_a?(Array) && trail.any?
                  rescue StandardError
                    nil # never raise from the capture path
                  end
                end

                # ensure, always: a worker pool reuses threads, and a
                # thread-local left behind would leak one job's trail into the
                # next (safety rule 4).
                collector.clear_buffer_if_owned(owned)
              end
            end
          end
          true
        rescue StandardError => e
          RailsErrorDashboard::Logger.debug(
            "install_job_buffer! failed: #{e.class} - #{e.message}"
          )
          false
        end

        # Is the job now performing one of the gem's OWN capture jobs?
        #
        # AsyncErrorLoggingJob descends from ActiveJob::Base, so it runs
        # through the around_perform above like any host job. Opening a buffer
        # for it would collect what the gem's own write does that the filters
        # below don't know as the gem's, such as a query without one of its
        # tables. The envelope wins over it in LogError, but a failing job's
        # buffer is snapshotted and stored, and would become the trail on the
        # gem's own failure path. Never open one.
        # @param job [ActiveJob::Base]
        # @return [Boolean]
        def capture_job?(job)
          job.class.name.to_s.start_with?("RailsErrorDashboard::")
        rescue StandardError
          false
        end

        # Runs a transaction of RED's own, and keeps its statements off this
        # thread's trail (hardening-1-0-rc2/REQ-121). BEGIN, SAVEPOINT and COMMIT
        # name no table, and with one database for both they run on the host's
        # connection, so only the model that opens the transaction can tell whose
        # they are. ErrorLogsRecord calls this for every transaction of a RED
        # model. With no trail open it only yields.
        #
        # Rails sends BEGIN at a transaction's first query. A transaction the
        # host has opened and not used yet would send its own inside the block,
        # so it is sent first, while it still counts as the host's.
        # @param model [Class] the model whose connection the transaction uses
        def own_transaction(model)
          return yield if Thread.current[OWN_TRANSACTION_KEY] || !Services::BreadcrumbCollector.current_buffer

          model.with_connection do |connection|
            connection.materialize_transactions
            Thread.current[OWN_TRANSACTION_KEY] = true
            yield
          ensure
            Thread.current[OWN_TRANSACTION_KEY] = nil
          end
        end

        # Remove all breadcrumb subscribers
        def unsubscribe!
          @subscriptions.each do |sub|
            ActiveSupport::Notifications.unsubscribe(sub) if sub
          rescue => e
            nil
          end
          @subscriptions = []
        end

        private

        def subscribe_sql
          ActiveSupport::Notifications.subscribe("sql.active_record") do |*args|
            event = ActiveSupport::Notifications::Event.new(*args)
            handle_sql(event)
          rescue => e
            nil
          end
        end

        def subscribe_controller
          ActiveSupport::Notifications.subscribe("process_action.action_controller") do |*args|
            event = ActiveSupport::Notifications::Event.new(*args)
            handle_controller(event)
          rescue => e
            nil
          end
        end

        def subscribe_cache_read
          ActiveSupport::Notifications.subscribe("cache_read.active_support") do |*args|
            event = ActiveSupport::Notifications::Event.new(*args)
            handle_cache(event, "read")
          rescue => e
            nil
          end
        end

        def subscribe_cache_write
          ActiveSupport::Notifications.subscribe("cache_write.active_support") do |*args|
            event = ActiveSupport::Notifications::Event.new(*args)
            handle_cache(event, "write")
          rescue => e
            nil
          end
        end

        def subscribe_job
          ActiveSupport::Notifications.subscribe("perform.active_job") do |*args|
            event = ActiveSupport::Notifications::Event.new(*args)
            handle_job(event)
          rescue => e
            nil
          end
        end

        def subscribe_mailer
          ActiveSupport::Notifications.subscribe("deliver.action_mailer") do |*args|
            event = ActiveSupport::Notifications::Event.new(*args)
            handle_mailer(event)
          rescue => e
            nil
          end
        end

        def subscribe_deprecation
          ActiveSupport::Notifications.subscribe("deprecation.rails") do |*args|
            event = ActiveSupport::Notifications::Event.new(*args)
            handle_deprecation(event)
          rescue => e
            nil
          end
        end

        # --- Event handlers ---

        def handle_sql(event)
          return unless Services::BreadcrumbCollector.current_buffer

          payload = event.payload
          return unless payload

          # Skip SCHEMA queries (e.g., "SCHEMA" name during migrations/introspection)
          name = payload[:name].to_s
          return if name == "SCHEMA"

          # Skip the statements of RED's own transactions (see own_transaction)
          return if name == "TRANSACTION" && Thread.current[OWN_TRANSACTION_KEY]

          sql = payload[:sql].to_s

          # Skip internal gem queries to avoid recursion
          return if sql.include?("rails_error_dashboard_")

          # Truncate SQL for storage
          message = sql.length > SQL_MESSAGE_MAX ? sql[0, SQL_MESSAGE_MAX] : sql
          duration = event.duration

          Services::BreadcrumbCollector.add("sql", message, duration_ms: duration)
        end

        def handle_controller(event)
          return unless Services::BreadcrumbCollector.current_buffer

          payload = event.payload
          return unless payload

          controller = payload[:controller].to_s
          action = payload[:action].to_s
          message = "#{controller}##{action}"

          Services::BreadcrumbCollector.add("controller", message, duration_ms: event.duration)
        end

        def handle_cache(event, operation)
          return unless Services::BreadcrumbCollector.current_buffer

          payload = event.payload
          return unless payload

          key = payload[:key].to_s
          return if own_cache_key?(key)

          message = "cache #{operation}: #{key}"

          metadata = nil
          if operation == "read" && !payload[:hit].nil?
            metadata = { hit: payload[:hit] }
          end

          Services::BreadcrumbCollector.add("cache", message, duration_ms: event.duration, metadata: metadata)
        end

        # Did RED use this key, not the host? (hardening-1-0-rc2/REQ-121) A sync
        # capture looks its application up in the cache before it harvests the
        # trail, and the dashboard's own pages cache what they show.
        def own_cache_key?(key)
          return false unless key.valid_encoding?

          entry = key[FILE_STORE_ENTRY, 1]
          key = entry.gsub("%2F", "/").gsub("%3A", ":") if entry
          return true if OWN_CACHE_KEY.match?(key)

          # The rate limiter's keys hold the path asked for, always one of the
          # dashboard's; a host's own limiter may well name its keys the same.
          key.match?(/(?:\A|:)rate_limit:/) && key.include?(":#{RailsErrorDashboard.configuration.engine_mount_path}")
        end

        def handle_job(event)
          return unless Services::BreadcrumbCollector.current_buffer

          payload = event.payload
          return unless payload

          job_class = payload[:job]&.class&.name || "UnknownJob"
          Services::BreadcrumbCollector.add("job", job_class, duration_ms: event.duration)
        end

        def handle_mailer(event)
          return unless Services::BreadcrumbCollector.current_buffer

          payload = event.payload
          return unless payload

          mailer = payload[:mailer].to_s
          to = Array(payload[:to]).join(", ")
          message = "#{mailer} to: [#{to}]"

          Services::BreadcrumbCollector.add("mailer", message, duration_ms: event.duration)
        end

        def handle_deprecation(event)
          return unless Services::BreadcrumbCollector.current_buffer

          payload = event.payload
          return unless payload

          message = payload[:message].to_s
          metadata = nil

          if payload[:callstack].is_a?(Array) && payload[:callstack].first
            metadata = { caller: payload[:callstack].first.to_s }
          end

          Services::BreadcrumbCollector.add("deprecation", message, metadata: metadata)
        end
      end
    end
  end
end
