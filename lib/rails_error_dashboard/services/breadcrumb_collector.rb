# frozen_string_literal: true

module RailsErrorDashboard
  module Services
    # Pure service: Collect breadcrumbs (request activity trail) for error context
    #
    # Uses a thread-local ring buffer to capture events during a request lifecycle.
    # Thread.current isolation means no mutex/lock is needed.
    #
    # SAFETY RULES (.claude/skills/host-app-safety/SKILL.md):
    # - Every public method wrapped in rescue => e; nil
    # - Never raise, never block, never allocate large objects
    # - Messages truncated to 500 chars, metadata values to 200 chars
    # - Ring buffer has fixed max size (no unbounded growth)
    class BreadcrumbCollector
      THREAD_KEY = :red_breadcrumbs

      # Where the trail waits while RED's own code runs (without_trail).
      ASIDE_KEY = :red_breadcrumbs_aside

      MAX_MESSAGE_LENGTH = 500
      MAX_METADATA_VALUE_LENGTH = 200
      MAX_METADATA_KEYS = 10

      # Categories whose metadata is emitted by LlmCallEvent#to_breadcrumb_metadata.
      LLM_CATEGORIES = %w[llm llm_tool].freeze

      # Keys on llm / llm_tool crumbs whose values are structured (numeric counts,
      # identifiers, durations, costs) and must not be redacted by the
      # ActiveSupport::ParameterFilter substring matcher. Without this whitelist,
      # the default `:token` pattern matches `input_tokens` / `output_tokens` and
      # corrupts the LlmSummary rollup, sidebar card, and markdown export tokens
      # column. Sensitive-looking fields like tool_arguments / tool_result /
      # error_message are intentionally NOT in this list — they go through the
      # filter as usual because they can carry user-provided content.
      LLM_STRUCTURED_METADATA_KEYS = %w[
        provider model status
        input_tokens output_tokens duration_ms
        tool_name error_class cost_usd
      ].freeze

      # Fixed-size ring buffer — O(1) append, wraps around when full
      class RingBuffer
        def initialize(max_size)
          @max_size = max_size
          @buffer = Array.new(max_size)
          @write_pos = 0
          @count = 0
        end

        def add(entry)
          @buffer[@write_pos] = entry
          @write_pos = (@write_pos + 1) % @max_size
          @count += 1 if @count < @max_size
        end

        def to_a
          return [] if @count == 0

          if @count < @max_size
            @buffer[0...@count]
          else
            # Buffer has wrapped — read from write_pos to end, then start to write_pos
            @buffer[@write_pos...@max_size] + @buffer[0...@write_pos]
          end
        end

        def clear
          @buffer = Array.new(@max_size)
          @write_pos = 0
          @count = 0
        end
      end

      # Initialize a new ring buffer for the current thread (start of request)
      def self.init_buffer
        size = RailsErrorDashboard.configuration.breadcrumb_buffer_size || 40
        Thread.current[THREAD_KEY] = RingBuffer.new(size)
      rescue => e
        RailsErrorDashboard::Logger.debug("BreadcrumbCollector.init_buffer failed: #{e.message}")
        nil
      end

      # Open a buffer ONLY if this thread has none, and say whether we opened
      # it. The caller passes that answer back to clear_buffer_if_owned, so a
      # job performed inline inside a request adds its crumbs to the request's
      # trail and does not tear it down on the way out.
      #
      # Unconditional init/clear here would erase a surrounding request's
      # buffer on every perform_now, the test adapter and the :inline queue.
      # @return [Boolean] true when this caller opened the buffer
      def self.init_buffer_unless_present
        return false if open_trail

        init_buffer
        true
      rescue => e
        RailsErrorDashboard::Logger.debug("BreadcrumbCollector.init_buffer_unless_present failed: #{e.message}")
        false
      end

      # Tear down only what this caller opened (see init_buffer_unless_present).
      def self.clear_buffer_if_owned(owned)
        clear_buffer if owned
      end

      # Clear the ring buffer (end of request — MUST be called in ensure block)
      # A trail set aside is closed too: it must not come back at the scope's end.
      def self.clear_buffer
        Thread.current[THREAD_KEY] = nil
        Thread.current[ASIDE_KEY] = nil
      rescue => e
        RailsErrorDashboard::Logger.debug("BreadcrumbCollector.clear_buffer failed: #{e.message}")
        nil
      end

      # Runs RED's own code: nothing it does is collected (hardening-1-0-rc2/REQ-121).
      # RED works on the host's thread and connection, through the host's queue
      # and cache, so what a statement or a cache key says can't tell whose it
      # is; only who is running can. The trail is set aside for the block, so
      # every subscriber, which collects nothing with no trail open, needs no
      # check of its own. harvest and current_breadcrumbs still read it.
      #
      # Every way into RED from a host's thread goes through here: a capture, a
      # RED job, a dashboard page, a webhook, the rate limiter, the user count, a
      # tracker's own write.
      # A new one must too, and must wrap the host code it calls in with_trail.
      #
      # The block's value and errors are the caller's. With no trail open, or
      # inside another without_trail, it only yields.
      def self.without_trail
        thread = Thread.current
        trail = thread[THREAD_KEY]
        return yield unless trail

        thread[ASIDE_KEY] = trail
        thread[THREAD_KEY] = nil
        begin
          yield
        ensure
          thread[THREAD_KEY] = thread[ASIDE_KEY]
          thread[ASIDE_KEY] = nil
        end
      end

      # Runs host code that RED calls (a plugin, a callback, a setting's lambda)
      # inside without_trail: what it does is the host's activity, so the trail
      # is back for the block. Outside without_trail it only yields.
      def self.with_trail
        thread = Thread.current
        trail = thread[ASIDE_KEY]
        return yield unless trail

        thread[THREAD_KEY] = trail
        thread[ASIDE_KEY] = nil
        begin
          yield
        ensure
          thread[ASIDE_KEY] = thread[THREAD_KEY]
          thread[THREAD_KEY] = nil
        end
      end

      # This thread's trail, set aside or not. current_buffer answers whether
      # crumbs are being collected now; this answers whether there is a trail.
      # @return [RingBuffer, nil]
      def self.open_trail
        Thread.current[THREAD_KEY] || Thread.current[ASIDE_KEY]
      end

      # Add a breadcrumb to the current buffer
      # @param category [String] Event category (sql, controller, cache, job, mailer, custom)
      # @param message [String] Human-readable description
      # @param duration_ms [Float, nil] Duration in milliseconds
      # @param metadata [Hash, nil] Optional key-value pairs
      def self.add(category, message, duration_ms: nil, metadata: nil)
        buffer = Thread.current[THREAD_KEY]
        return unless buffer

        # Check category filter
        allowed = RailsErrorDashboard.configuration.breadcrumb_categories
        if allowed
          cat_sym = category.to_s.to_sym
          return unless allowed.include?(cat_sym)
        end

        # Build breadcrumb entry with compact keys
        entry = {
          t: (Time.now.to_f * 1000).to_i,
          c: category.to_s,
          m: truncate_message(message)
        }

        entry[:d] = duration_ms if duration_ms
        entry[:meta] = truncate_metadata(metadata) if metadata.is_a?(Hash)

        buffer.add(entry)
      rescue => e
        RailsErrorDashboard::Logger.debug("BreadcrumbCollector.add failed: #{e.message}")
        nil
      end

      # Harvest breadcrumbs from the current buffer and clear it
      # @return [Array<Hash>] Array of breadcrumb hashes (empty if none)
      def self.harvest
        # OTel: emit a child span around the harvest so operators see the
        # buffer-drain step in the capture trace. Cheap to compute (single
        # Array#size + JSON byte estimate) and contained to LogError invocations
        # via the parent rails_error_dashboard.capture_error span.
        RailsErrorDashboard::Integrations::Tracer.in_span(
          "breadcrumb_collection",
          kind: :breadcrumbs
        ) do |span|
          buffer = open_trail
          if buffer.nil?
            span&.set_attribute("breadcrumb_count", 0)
            next []
          end

          result = buffer.to_a
          buffer.clear

          # Only pay for attribute computation when a real span is recording.
          # NoopSpan is the singleton returned when OTel is off — skip the work
          # entirely so the harvest path stays free in the common case.
          if span && !span.equal?(RailsErrorDashboard::Integrations::Tracer::NOOP_SPAN)
            span.set_attribute("breadcrumb_count", result.size)
            span.set_attribute("bytes_serialized_estimate", estimate_byte_size(result))
          end

          result
        end
      rescue => e
        RailsErrorDashboard::Logger.debug("BreadcrumbCollector.harvest failed: #{e.message}")
        []
      end

      # Non-destructive read of current breadcrumbs (does NOT clear the buffer)
      # Used by DiagnosticDumpGenerator for on-demand snapshots.
      # @return [Array<Hash>] Array of breadcrumb hashes (empty if none)
      def self.current_breadcrumbs
        buffer = open_trail
        return [] unless buffer
        buffer.to_a
      rescue => e
        RailsErrorDashboard::Logger.debug("BreadcrumbCollector.current_breadcrumbs failed: #{e.message}")
        []
      end

      # Get the buffer crumbs are collected in now: nil while RED's own code runs
      # @return [RingBuffer, nil]
      def self.current_buffer
        Thread.current[THREAD_KEY]
      rescue => e
        RailsErrorDashboard::Logger.debug("BreadcrumbCollector.current_buffer failed: #{e.message}")
        nil
      end

      # Filter sensitive data from breadcrumbs before storage
      # Reuses existing SensitiveDataFilter — no new filter logic
      # @param breadcrumbs [Array<Hash>] Raw breadcrumbs
      # @return [Array<Hash>] Filtered breadcrumbs
      def self.filter_sensitive(breadcrumbs)
        return [] unless breadcrumbs.is_a?(Array)
        return breadcrumbs unless RailsErrorDashboard.configuration.filter_sensitive_data

        # Fails closed, like SensitiveDataFilter: breadcrumbs that can't be
        # filtered are not stored at all.
        filter = SensitiveDataFilter.parameter_filter
        return [] unless filter

        breadcrumbs.map do |crumb|
          filtered = crumb.dup

          # Filter message (SQL queries, key=value patterns)
          if filtered[:m]
            filtered[:m] = SensitiveDataFilter.send(:filter_message, filter, filtered[:m])
          end

          # Filter metadata values
          if filtered[:meta].is_a?(Hash)
            filtered[:meta] = filter_metadata_for_crumb(filter, filtered[:c], filtered[:meta])
          end

          filtered
        end
      rescue => e
        RailsErrorDashboard::Logger.debug("BreadcrumbCollector.filter_sensitive failed: #{e.message}")
        []
      end

      # Apply the sensitive-data filter to a single breadcrumb's metadata hash,
      # with a narrow whitelist for llm/llm_tool crumbs. The default
      # ActiveSupport::ParameterFilter does substring matching (e.g. the `:token`
      # default redacts every key containing "token"), which corrupts the
      # structured numeric metadata emitted by LlmCallEvent. For llm/llm_tool
      # crumbs we filter only the non-whitelisted keys, then merge the
      # untouched structured keys back in.
      def self.filter_metadata_for_crumb(filter, category, metadata)
        return filter.filter(metadata) unless LLM_CATEGORIES.include?(category.to_s)

        structured, rest = metadata.partition { |k, _| LLM_STRUCTURED_METADATA_KEYS.include?(k.to_s) }
        filtered_rest = filter.filter(rest.to_h)
        structured.to_h.merge(filtered_rest)
      end
      private_class_method :filter_metadata_for_crumb

      # Truncate message to MAX_MESSAGE_LENGTH
      def self.truncate_message(message)
        str = message.to_s
        str.length > MAX_MESSAGE_LENGTH ? str[0, MAX_MESSAGE_LENGTH] : str
      rescue => e
        ""
      end
      private_class_method :truncate_message

      # Truncate metadata: limit keys and value lengths
      def self.truncate_metadata(metadata)
        return {} unless metadata.is_a?(Hash)

        result = {}
        metadata.first(MAX_METADATA_KEYS).each do |key, value|
          str_value = value.to_s
          result[key] = str_value.length > MAX_METADATA_VALUE_LENGTH ? str_value[0, MAX_METADATA_VALUE_LENGTH] : str_value
        end
        result
      rescue => e
        {}
      end
      private_class_method :truncate_metadata

      # Rough byte-size estimate without paying the full JSON serialization
      # cost. Sums the (already-truncated) message lengths and metadata string
      # values. Used as the bytes_serialized_estimate attribute on the OTel
      # breadcrumb_collection span.
      def self.estimate_byte_size(breadcrumbs)
        return 0 unless breadcrumbs.is_a?(Array)
        breadcrumbs.sum do |c|
          next 0 unless c.is_a?(Hash)
          # ~12 bytes constant overhead per crumb (timestamp + category key)
          base = 12 + (c[:m] || c["m"]).to_s.bytesize
          meta = c[:meta] || c["meta"]
          base += meta.values.sum { |v| v.to_s.bytesize } if meta.is_a?(Hash)
          base
        end
      rescue StandardError
        0
      end
      private_class_method :estimate_byte_size
    end
  end
end
