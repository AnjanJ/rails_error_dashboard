# frozen_string_literal: true

module RailsErrorDashboard
  module Integrations
    # What RED needs to know about Sidekiq to store a failed job as its own
    # error (hardening-1-0-rc2/REQ-190).
    #
    # Sidekiq runs a job inside the Rails executor, which reports whatever
    # leaves it. For a job Sidekiq will retry, that is a signal of Sidekiq's
    # own with the job's error as its cause, so every failure was one group.
    #
    # An instance is a Sidekiq server middleware. It puts a plain Sidekiq job's
    # class, id, queue and retry count where Rails' error reporter reads its
    # context, as Active Job does with its jobs.
    #
    # Sidekiq needn't be loaded: its classes are known by name.
    class SidekiqJobContext
      # The job failed, and Sidekiq will retry it or has given up on it.
      RETRIED = "Sidekiq::JobRetry::Handled"
      SKIPPED = "Sidekiq::JobRetry::Skip"
      # A job killed at shutdown. Sidekiq puts it back on the queue.
      KILLED = "Sidekiq::Shutdown"

      # Until this release, Skip was raised for every failure Sidekiq had
      # scheduled a retry for. Since, that is Handled, and Skip is an iterable
      # job interrupted by a shutdown, which carries on later.
      SKIP_IS_NO_FAILURE_FROM = Gem::Version.new("7.3.0")

      KEYS = %i[job_class jid queue retry_count].freeze

      class << self
        # Adds the middleware to this process's Sidekiq server, and a check of
        # its database pool at its startup. Does nothing in a process that isn't
        # one: Sidekiq runs the block only there.
        #
        # @return [Boolean] whether Sidekiq took it
        def register!
          return false unless defined?(::Sidekiq) && ::Sidekiq.respond_to?(:configure_server)

          ::Sidekiq.configure_server do |config|
            config.server_middleware { |chain| chain.prepend(self) }
            # By then every capsule is configured, and no job has started.
            config.on(:startup) { warn_of_small_pool(config) }
          end
          true
        rescue StandardError, ScriptError => e
          RailsErrorDashboard::Logger.warn("Sidekiq job details are off: #{e.class} - #{e.message}")
          false
        end

        # The error to store for one that was reported.
        #
        # @return [Exception, nil] nil when it stands for no failure
        def job_error(error)
          case error.class.name
          when RETRIED then error.cause
          when SKIPPED then error.cause unless skip_is_no_failure?
          when KILLED then nil
          else error
          end
        end

        # A job whose class doesn't load never reaches the middleware. Sidekiq's
        # logger has its class and id.
        #
        # @return [Hash] the context, with the running job when it had none
        def add_running_job(context)
          return context if context[:job] || context[:job_class] || context[:request]
          return context unless defined?(::Sidekiq::Context)

          job = ::Sidekiq::Context.current
          job[:jid] ? context.merge(job_class: job[:class], jid: job[:jid]) : context
        rescue StandardError => e
          RailsErrorDashboard::Logger.debug("Sidekiq's context could not be read: #{e.class} - #{e.message}")
          context
        end

        # Whether the processor on this thread is running this job. It isn't for
        # one run with perform_inline, inside another job or a request.
        def processing?(job)
          defined?(::Sidekiq::Context) && ::Sidekiq::Context.current[:jid] == job["jid"]
        end

        private

        # Sidekiq's threads can hold every connection of the pool RED writes
        # with, and a capture doesn't wait long for one
        # (hardening-1-0-rc2/REQ-204). Only that pool is read: a capture takes
        # no connection from the app's own when RED has a separate database.
        # Written as RED's other boot warnings are, since Logger.warn needs
        # enable_internal_logging. Sidekiq stops if a startup block raises.
        def warn_of_small_pool(config)
          threads = config.total_concurrency
          connections = ErrorLogsRecord.connection_pool.size
          # Rails 8.1 has nil for a pool without a limit.
          return if connections.nil? || threads <= connections

          Rails.logger.warn(
            "#{RailsErrorDashboard::Logger::PREFIX} Sidekiq runs #{threads} threads in this process, and the database " \
            "pool RED writes errors with has #{connections} connections. When they are all in use, #{small_pool_cost}. " \
            "Give the pool in config/database.yml at least #{threads} connections, or run fewer threads."
          )
        rescue StandardError, ScriptError => e
          RailsErrorDashboard::Logger.debug("Sidekiq's threads and the database pool were not compared: #{e.class} - #{e.message}")
        end

        def small_pool_cost
          settings = RailsErrorDashboard.configuration
          if settings.async_logging
            return "RED's capture job waits for one up to the pool's checkout_timeout, and after 3 tries the error isn't stored"
          end

          wait = "the pool's checkout_timeout"
          wait = "#{Services::CaptureWriteGuard.connection_timeout} s (capture_connection_timeout)" if settings.isolate_capture_writes
          "a failed job's capture waits at most #{wait} for one, and then the error isn't stored"
        end

        def skip_is_no_failure?
          return true unless defined?(::Sidekiq::VERSION)

          Gem::Version.new(::Sidekiq::VERSION) >= SKIP_IS_NO_FAILURE_FROM
        end
      end

      def call(_instance, job, _queue)
        previous = enter(job)
        failed = true
        result = yield
        failed = false
        result
      ensure
        # The executor reports a failure after this returns, and then clears
        # the context itself. Clearing it here would lose the job.
        leave(previous) if previous && !(failed && reported_later?(job))
      end

      private

      # @return [Hash, nil] what the keys held before, or nil if nothing was set
      def enter(job)
        # Active Job's wrapper. Active Job puts its own job in the context.
        return if job["wrapped"]

        current = ActiveSupport::ExecutionContext.to_h
        ActiveSupport::ExecutionContext.set(
          job_class: job["class"], jid: job["jid"], queue: job["queue"], retry_count: job["retry_count"]
        )
        KEYS.to_h { |key| [ key, current[key] ] }
      rescue StandardError => e
        RailsErrorDashboard::Logger.debug("Sidekiq job details were not set: #{e.class} - #{e.message}")
        nil
      end

      def leave(previous)
        ActiveSupport::ExecutionContext.set(**previous)
      rescue StandardError => e
        RailsErrorDashboard::Logger.debug("Sidekiq job details were not cleared: #{e.class} - #{e.message}")
      end

      def reported_later?(job)
        self.class.processing?(job) && Rails.application.executor.active?
      rescue StandardError
        false
      end
    end
  end
end
