# frozen_string_literal: true

module RailsErrorDashboard
  # What ApplicationJob inherits from in a host that doesn't load Active Job
  # (`rails new --minimal`; hardening-1-0-rc2/REQ-150). With no queue to hand a
  # job to, perform_later runs it on the spot, as Active Job's :inline adapter
  # does. The work RED's own code relies on (retention, batch delete, the storm,
  # swallowed exception and Rack Attack flushes) is then done, not lost.
  #
  # A capture runs in the host's request, so nothing slow may start from one:
  # Engine.turn_off_unloaded_frameworks turns off the settings that would call
  # another service there.
  #
  # RED doesn't load Active Job itself. Other libraries ask defined?(ActiveJob)
  # to see what the host chose (turbo-rails adds its broadcast methods to every
  # model by it), so loading it would change the host.
  #
  # Only the part of Active Job's interface RED's jobs and their callers use.
  class JobWithoutQueue
    class_attribute :queue_name, default: "default", instance_accessor: false
    # Nothing here logs a job's arguments. The setting exists to be assigned.
    class_attribute :log_arguments, default: false, instance_accessor: false

    class << self
      def queue_as(name)
        self.queue_name = name.to_s
      end

      def queue_adapter_name = "none"

      # There is no queue to run a job again from, or to wrap an enqueue to.
      def retry_on(*, **) = nil
      def discard_on(*, **) = nil
      def around_enqueue(*) = nil

      # Runs the job. Never raises: the caller may be the host's request, and a
      # queue would have kept the job's failure from it. Like Active Job, it
      # says on the job whether the work was taken (ApplicationJob.enqueued?),
      # so a caller that keeps what a queue refused keeps it here too.
      # @return [JobWithoutQueue]
      def perform_later(...)
        job = new(...)
        Services::CaptureWriteGuard.send_host_begin
        job.perform_now
        job
      rescue StandardError, ScriptError => e
        Services::CaptureFailureLog.report("#{name} (run without Active Job)", e, job_id: job&.job_id) do
          "#{name} failed: #{e.class} - #{e.message}"
        end
        job&.enqueue_error = e
        job
      end

      def perform_now(...) = new(...).perform_now
    end

    attr_reader :arguments, :executions, :job_id
    attr_accessor :enqueue_error

    def initialize(*arguments)
      @arguments = arguments
      @executions = 0
      @job_id = SecureRandom.uuid
    end
    ruby2_keywords(:initialize)

    def perform_now
      @executions += 1
      perform(*arguments)
    end

    def successfully_enqueued? = enqueue_error.nil?
  end
end
