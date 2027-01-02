# frozen_string_literal: true

module RailsErrorDashboard
  module ValueObjects
    # Immutable value object representing error context
    # Extracts and normalizes context information from various sources
    class ErrorContext
      attr_reader :user_id, :request_url, :request_params, :user_agent, :ip_address, :platform,
                  :controller_name, :action_name, :request_id, :session_id,
                  :http_method, :hostname, :content_type, :request_duration_ms, :environment,
                  :occurred_at, :app_version

      # Values that are stored as they are. Any other object is stored as a
      # reference or a class name: see .reference_deep.
      PLAIN_VALUES = [
        nil, true, false, Numeric, String, Symbol, Time, Date, DateTime, ActiveSupport::TimeWithZone
      ].freeze
      private_constant :PLAIN_VALUES

      # The host's params, additional_context and metadata, in the order that
      # lets a later one win (hardening-1-0-rc2/REQ-203). One that isn't a hash
      # goes under its own key, except metadata, which is documented as dropped.
      #
      # LogError calls it too, before a context is queued. Given its own result as
      # params, it returns the same.
      def self.given_params(context)
        %i[params additional_context metadata].each_with_object({}) do |key, result|
          next unless context[key]

          value = reference_deep(context[key])
          if Hash === value
            result.merge!(value)
          elsif key != :metadata
            result[key.to_s] = value
          end
        end
      end

      # A failed job's arguments, and the params a host gives, can hold loaded
      # records, and to_json writes a record as all of its columns. So a record
      # becomes its GlobalID, and any other object that isn't plain data its class
      # name (hardening-1-0-rc2/REQ-189, REQ-203). Only a Hash or an Array is
      # walked, and ActionController::Parameters as the hash it holds: walking
      # any Enumerable would load a relation. As deep as the scrub goes, since an
      # array can hold itself.
      def self.reference_deep(value, depth = 0)
        value = value.to_unsafe_h if ActionController::Parameters === value

        case value
        when *PLAIN_VALUES then value
        # Readable, and none can hold a record's columns.
        when ActiveSupport::Duration then value.iso8601
        when Module then value.name || "anonymous class"
        when Range
          ends = [ value.begin, value.end ]
          return value.class.name unless ends.all? { |item| PLAIN_VALUES.any? { |plain| plain === item } }

          "#{value.begin}#{value.exclude_end? ? "..." : ".."}#{value.end}"
        when Hash, Array
          return Services::EncodingSanitizer::TOO_DEEP if depth >= Services::EncodingSanitizer::MAX_DEPTH
          return value.map { |item| reference_deep(item, depth + 1) } if Array === value

          # A key becomes a string, as to_json makes it: a Struct's holds its values.
          value.each_with_object({}) do |(key, item), result|
            result[reference_deep(key, depth + 1).to_s] = reference_deep(item, depth + 1)
          end
        else
          object_reference(value) || value.class.name || "anonymous class"
        end
      rescue StandardError, ScriptError
        Services::EncodingSanitizer::UNREADABLE
      end

      # nil for an object without one: an unsaved record raises, as it has no id.
      def self.object_reference(value)
        value.to_global_id.to_s if value.respond_to?(:to_global_id)
      rescue StandardError, ScriptError
        nil
      end
      private_class_method :object_reference

      # The user a context names. LogError calls it too, before a context that
      # holds the user's record is queued.
      def self.user_id_of(context)
        context[:current_user]&.id ||
          context[:user_id] ||
          context[:user]&.id ||
          current_attributes_user_id
      end

      # Auto-detect user_id from ActiveSupport::CurrentAttributes
      # Checks for common patterns: Current.user, Current.account (with .id)
      # Returns nil if CurrentAttributes is not used or user is not set
      def self.current_attributes_user_id
        return nil unless defined?(::Current)
        return ::Current.user.id if ::Current.respond_to?(:user) && ::Current.user.respond_to?(:id)

        nil
      rescue => e
        RailsErrorDashboard::Logger.debug("CurrentAttributes user_id detection failed: #{e.message}")
        nil
      end
      private_class_method :current_attributes_user_id

      def initialize(context, source = nil)
        @context = context
        @source = source

        @user_id = self.class.user_id_of(context)
        @request_url = build_request_url
        @request_params = extract_params
        @user_agent = extract_user_agent
        @ip_address = extract_ip_address
        @platform = detect_platform
        @controller_name = extract_controller_name
        @action_name = extract_action_name
        @request_id = extract_request_id
        @session_id = extract_session_id
        @occurred_at = extract_occurred_at
        @app_version = extract_app_version
        @http_method = extract_http_method
        @hostname = extract_hostname
        @content_type = extract_content_type
        @request_duration_ms = extract_request_duration_ms
        @environment = extract_environment
      end

      # Everything a second ErrorContext needs to rebuild THIS context from a
      # plain hash. ErrorReporter hands `to_h` to LogError, which constructs a
      # new ErrorContext from it, so any reader that is not represented here
      # is silently nil on the far side of that hop. request_id/session_id
      # were exactly that: extracted from the request, dropped here, and every
      # occurrence on the main capture path stored nil for both.
      def to_h
        {
          user_id: user_id,
          request_url: request_url,
          request_params: request_params,
          user_agent: user_agent,
          ip_address: ip_address,
          platform: platform,
          controller_name: controller_name,
          action_name: action_name,
          request_id: request_id,
          session_id: session_id,
          http_method: http_method,
          hostname: hostname,
          content_type: content_type,
          request_duration_ms: request_duration_ms,
          environment: environment,
          # Both belong in to_h, not only in the readers: LogError builds a
          # SECOND ErrorContext from this hash on the async path, and a key
          # missing here is silently dropped there. That hop is what lost
          # request_id and session_id before.
          occurred_at: occurred_at,
          app_version: app_version
        }
      end

      private

      # A caller-supplied event time, e.g. a mobile client reporting a failure
      # that happened while it was offline. Never in the future: a client clock
      # can be wrong, and a future row would sort above every real error and
      # never age out of a window.
      def extract_occurred_at
        raw = @context[:occurred_at]
        return nil if raw.blank?

        time = raw.is_a?(String) ? Time.zone.parse(raw) : raw
        return nil unless time.respond_to?(:to_time)

        [ time, Time.current ].min
      rescue StandardError
        nil
      end

      # The release the REPORTER was running, which for a mobile or frontend
      # report is the whole point -- it differs from the server's version.
      def extract_app_version
        @context[:app_version].presence
      end

      def build_request_url
        # Handle both full Rails requests and API-only requests
        if @context[:request]
          begin
            return @context[:request].fullpath
          rescue NoMethodError
            # Fallback for minimal request objects
            return @context[:request].path rescue nil
          end
        end

        return @context[:request_url] if @context[:request_url]
        # A Sidekiq job comes before an Active Job job: one that ran an Active
        # Job job with perform_now has both, and is the job that failed.
        return "Sidekiq: #{@context[:job_class]}" if @context[:job_class]
        return "Background Job: #{@context[:job]&.class}" if @context[:job]
        return "Service: #{@context[:service]}" if @context[:service]
        return @source if @source

        "Rails Application"
      end

      def extract_params
        params = {}

        # HTTP request params
        if @context[:request]
          params = @context[:request].params.except(:controller, :action)
        end

        # Background job params
        if @context[:job]
          params = {
            job_class: @context[:job].class.name,
            job_id: @context[:job].job_id,
            queue: @context[:job].queue_name,
            arguments: self.class.reference_deep(@context[:job].arguments),
            executions: @context[:job].executions
          }
        end

        # Sidekiq params
        if @context[:job_class]
          params = {
            job_class: @context[:job_class],
            job_id: @context[:jid],
            queue: @context[:queue],
            retry_count: @context[:retry_count]
          }
        end

        # What the host added: custom params, additional context (from mobile
        # apps, etc.) and ManualErrorReporter's metadata. String keys, as the
        # walk makes them: to_json writes :queue and "queue" both.
        given = self.class.given_params(@context)
        params = params.stringify_keys.merge!(given) if given.any?

        # Pre-serialized params (from async logging or double-ErrorContext path).
        # LogError creates a second ErrorContext from error_context.to_h which
        # has :request_params as a JSON string but no :request object.
        return @context[:request_params] if params.empty? && @context[:request_params].present?

        # Params read off a live request or job object never passed through the
        # context scrub LogError does, and to_json raises on an invalid byte.
        Services::EncodingSanitizer.scrub_deep(params).to_json
      end

      def extract_user_agent
        return @context[:request]&.user_agent if @context[:request]
        # A plain Sidekiq job (hardening-1-0-rc2/REQ-190); an Active Job names
        # its adapter, whichever it is (hardening-1-0-rc2/REQ-186, M8).
        return "Sidekiq Worker" if @context[:job_class]
        return active_job_user_agent(@context[:job]) if @context[:job]
        return "Active Job" if @source&.to_s&.include?("active_job")
        return @context[:user_agent] if @context[:user_agent]

        "Rails Application"
      end

      def active_job_user_agent(job)
        # A host can put any object in context[:job], not only an Active Job.
        adapter = job.class.queue_adapter_name if job.class.respond_to?(:queue_adapter_name)
        adapter.present? ? "Active Job (#{adapter})" : "Active Job"
      rescue StandardError
        "Active Job"
      end

      def extract_ip_address
        return @context[:request]&.remote_ip if @context[:request]
        return "sidekiq_worker" if @context[:job_class]
        return "background_job" if @context[:job]
        return @context[:ip_address] if @context[:ip_address]

        "application_layer"
      end

      def detect_platform
        # If platform is explicitly provided in context, use it
        return @context[:platform] if @context[:platform].present?

        # Check if it's from a mobile request
        user_agent = extract_user_agent

        return "API" unless user_agent.present? && @context[:request]

        # Only detect platform if we have a valid user agent
        begin
          Services::PlatformDetector.detect(user_agent)
        rescue => e
          # Fallback to API if platform detection fails
          Rails.logger.debug("[RailsErrorDashboard] Platform detection failed: #{e.message}")
          "API"
        end
      end

      def extract_controller_name
        # From Rails request params
        return @context[:request].params[:controller] if @context[:request]&.params&.[](:controller)

        # From explicit context
        return @context[:controller_name] if @context[:controller_name]

        # From Rails controller instance
        return @context[:controller]&.class&.name if @context[:controller]

        nil
      end

      def extract_action_name
        # From Rails request params
        return @context[:request].params[:action] if @context[:request]&.params&.[](:action)

        # From explicit context
        return @context[:action_name] if @context[:action_name]

        # From action parameter
        return @context[:action] if @context[:action]

        nil
      end

      def extract_request_id
        # From Rails request
        return @context[:request]&.request_id if @context[:request]&.respond_to?(:request_id)

        # From explicit context
        return @context[:request_id] if @context[:request_id]

        # From job ID (for background jobs)
        return @context[:jid] if @context[:jid]
        return @context[:job]&.job_id if @context[:job]

        # From CurrentAttributes (if app defines Current.request_id)
        current_attributes_value(:request_id)
      end

      def extract_session_id
        # Session is only available in full Rails mode, not API-only
        return @context[:request]&.session&.id if @context[:request]&.respond_to?(:session) && @context[:request]&.session

        # From explicit context
        return @context[:session_id] if @context[:session_id]

        nil
      end

      def extract_http_method
        return @context[:request]&.method if @context[:request]&.respond_to?(:method)
        return @context[:http_method] if @context[:http_method]

        nil
      end

      def extract_hostname
        return @context[:request]&.host if @context[:request]&.respond_to?(:host)
        return @context[:hostname] if @context[:hostname]

        nil
      end

      def extract_content_type
        if @context[:request]&.respond_to?(:content_type)
          ct = @context[:request].content_type
          # content_type can return a MIME::Type object or string depending on Rails version
          return ct.to_s.presence
        end

        return @context[:content_type] if @context[:content_type]

        nil
      end

      def extract_request_duration_ms
        # Duration is calculated from the start time stored in the Rack env
        if @context[:request]&.respond_to?(:env)
          start_time = @context[:request].env["rails_error_dashboard.request_start"]
          if start_time
            elapsed = (Time.now.to_f - start_time.to_f) * 1000
            return elapsed.round
          end
        end

        return @context[:request_duration_ms] if @context[:request_duration_ms]

        nil
      end

      # An explicit environment from the caller (a sender attributing an event
      # to its own environment). nil means "resolve from configuration".
      def extract_environment
        value = @context[:environment].to_s.strip
        value.empty? ? nil : value
      end

      # Read a single attribute from CurrentAttributes
      # Returns nil if not available
      def current_attributes_value(attribute_name)
        return nil unless defined?(::Current)
        return ::Current.public_send(attribute_name) if ::Current.respond_to?(attribute_name)

        nil
      rescue => e
        RailsErrorDashboard::Logger.debug("CurrentAttributes #{attribute_name} detection failed: #{e.message}")
        nil
      end
    end
  end
end
