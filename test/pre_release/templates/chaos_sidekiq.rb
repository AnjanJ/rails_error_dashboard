# frozen_string_literal: true

# The jobs phase R runs in a real Sidekiq process. bin/pre-release-test copies
# this file to the app's app/jobs, so their frames are the app's.
#
# A job that fails with retries on is scheduled an hour ahead: each one is then
# one failure, whenever the phase looks.
module ChaosSidekiq
  module Started
    def started!
      FileUtils.touch(Rails.root.join("tmp", "started_#{self.class.name.demodulize}"))
    end
  end

  class PlainJob
    include Sidekiq::Job
    include Started
    sidekiq_options queue: "critical"
    sidekiq_retry_in { 3600 }
  end

  class PlainArgument < PlainJob
    def perform = raise(ArgumentError, "plain argument failed")
  end

  class PlainNoMethod < PlainJob
    def perform = nil.plain_missing_method
  end

  class NoRetry < PlainJob
    sidekiq_options retry: false
    def perform = raise(IOError, "no retry failed")
  end

  # Fails, and fails again when Sidekiq retries it a few seconds later.
  class RetriedOnce < PlainJob
    sidekiq_options retry: 1
    sidekiq_retry_in { 1 }
    def perform = raise(EOFError, "retried once failed")
  end

  class OwnCause < PlainJob
    def perform
      Integer("not a number")
    rescue ArgumentError
      raise FloatDomainError, "own cause failed"
    end
  end

  # One failure the job reports itself before Sidekiq sees it.
  class ReportedThenRaised < PlainJob
    def perform
      raise RangeError, "reported then raised"
    rescue RangeError => e
      Rails.error.report(e, handled: false)
      raise
    end
  end

  # RED skips a handled warning, so the failure that follows is the first it stores.
  class WarnedThenRaised < PlainJob
    def perform
      raise EncodingError, "warned then raised"
    rescue EncodingError => e
      Rails.error.report(e)
      raise
    end
  end

  # Runs another job inline, which fails, then fails itself.
  class InlineInside < PlainJob
    def perform
      begin
        NoRetry.perform_inline
      rescue IOError
        nil
      end
      raise ZeroDivisionError, "the outer job failed"
    end
  end

  class ActiveArgument < ActiveJob::Base
    include Sidekiq::Job::Options
    sidekiq_retry_in { 3600 }
    def perform(_number) = raise(TypeError, "active argument failed")
  end

  class ActiveKey < ActiveJob::Base
    include Sidekiq::Job::Options
    sidekiq_retry_in { 3600 }
    def perform(_number) = raise(KeyError, "active key failed")
  end

  # Still running when Sidekiq's shutdown timeout ends.
  class Killed < PlainJob
    def perform
      started!
      sleep 120
    end
  end

  # As Killed, and raises an error of its own as it is killed.
  class KilledWithOwnError < PlainJob
    def perform
      started!
      sleep 120
    rescue Sidekiq::Shutdown
      raise "raised while being killed"
    end
  end

  if defined?(Sidekiq::IterableJob)
    class Iterable
      include Sidekiq::IterableJob
      include Started
      sidekiq_options queue: "critical"

      def build_enumerator(cursor:) = array_enumerator((1..1000).to_a, cursor: cursor)

      def each_iteration(_number)
        started!
        sleep 0.1
      end
    end
  end

  class AsyncPlain < PlainJob
    def perform = raise(ThreadError, "async plain failed")
  end

  class AsyncActive < ActiveJob::Base
    include Sidekiq::Job::Options
    sidekiq_retry_in { 3600 }
    def perform(_number) = raise(FiberError, "async active failed")
  end
end

# Diagnostics for phase R only: when a capture gives up waiting for a database
# connection, log how the pool stood, so a failure seen on CI alone says why.
module ChaosSidekiqPoolReport
  def report(site, *rest, **options, &detail)
    pool_report(site) if site.to_s.include?("CaptureWriteGuard.lease")
    super
  end

  def pool_report(site)
    pool = RailsErrorDashboard::ErrorLogsRecord.connection_pool
    owners = pool.connections.map { |connection| connection.owner&.name.to_s }
    Rails.logger.error("[RailsErrorDashboard] DIAGPOOL #{site}: pool #{pool.stat.inspect} " \
      "shared=#{pool.equal?(ActiveRecord::Base.connection_pool)} owners=#{owners.inspect} threads=#{Thread.list.size}")
  rescue StandardError => e
    Rails.logger.error("[RailsErrorDashboard] DIAGPOOL failed: #{e.class}: #{e.message}")
  end
end
RailsErrorDashboard::Services::CaptureFailureLog.singleton_class.prepend(ChaosSidekiqPoolReport)
