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
        guard("read") { Rails.cache.read(key) }
      end

      # @return [Boolean] false when the store raised
      def self.write(key, value, **options)
        guard("write", false) { Rails.cache.write(key, value, **options) }
      end

      # One call to the store, for a caller that reaches it another way (Rails'
      # fragment caching). The block must do nothing but that call: any error in
      # it is taken for the store's.
      # @return [Object] the block's value, or on_error when it raised
      def self.guard(operation, on_error = nil)
        yield
      rescue => e
        log_miss(operation, e)
        on_error
      end

      def self.log_miss(operation, error)
        RailsErrorDashboard::Logger.debug("Dashboard cache #{operation} failed, taken as a miss: #{error.class}: #{error.message}")
      end
      private_class_method :log_miss
    end
  end
end
