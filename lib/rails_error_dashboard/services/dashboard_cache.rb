# frozen_string_literal: true

module RailsErrorDashboard
  module Services
    # Infrastructure service: Rails.cache for the dashboard's pages, where a
    # cache error is a miss (hardening-1-0-rc2/REQ-138). The store is the host's
    # and may raise on any call (a Redis or a database that is down); what the
    # pages keep in it can always be computed again.
    class DashboardCache
      # The cached value, or the block's. The block runs at most once, whatever
      # the store does, and an error of its own is the caller's to handle.
      def self.fetch(key, **options)
        ran = false
        value = nil
        block_error = nil
        Rails.cache.fetch(key, **options) do
          ran = true
          value = yield
        rescue => e
          block_error = e
          raise
        end
      rescue => e
        raise if block_error

        log_miss("fetch", e)
        ran ? value : yield
      end

      # @return [Object, nil] the cached value; nil when there is none or the store raised
      def self.read(key)
        Rails.cache.read(key)
      rescue => e
        log_miss("read", e)
        nil
      end

      # @return [Boolean] false when the store raised
      def self.write(key, value, **options)
        Rails.cache.write(key, value, **options)
      rescue => e
        log_miss("write", e)
        false
      end

      def self.log_miss(operation, error)
        RailsErrorDashboard::Logger.debug("Dashboard cache #{operation} failed, taken as a miss: #{error.class}: #{error.message}")
      end
      private_class_method :log_miss
    end
  end
end
