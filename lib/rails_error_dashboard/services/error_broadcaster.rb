# frozen_string_literal: true

require "concurrent/map"

module RailsErrorDashboard
  module Services
    # Infrastructure service: Turbo Stream broadcasting for real-time UI updates
    #
    # Handles broadcasting new errors and error updates via Turbo Streams.
    # Safely no-ops when Turbo/ActionCable is unavailable.
    #
    # IMPORTANT: Broadcasting failures MUST NOT block error logging.
    # All public methods rescue exceptions and log them.
    #
    # NOTE: Turbo broadcasts render partials via ApplicationController.render,
    # which is the HOST app's controller — engine route helpers (error_path, etc.)
    # are NOT available there. We render via the engine's own controller renderer
    # and pass pre-rendered HTML to the broadcast to ensure route helpers work.
    class ErrorBroadcaster
      # Stream names, in ONE place for the view (red_live_updates_tags) and for
      # this class. Two kinds, because a subscription is all-or-nothing per
      # stream and the index needs them separately: a view filtered by platform
      # wants row REPLACES (harmless: they only touch rows already on the page)
      # but not PREPENDS (a new row may not match its filter).
      #
      # Every kind exists globally and per application
      # ("rails_error_dashboard:error_list_app_7"), so a view filtered to one
      # application never receives another's rows.
      #
      # Pages are subscribed through LiveUpdatesChannel with short-lived tokens
      # (LiveStreamToken), never through Turbo::StreamsChannel, whose signed
      # names never expire. The names changed in 0.17.0 for the same reason:
      # pages served before then carry Turbo tokens for the old names
      # ("error_list", ...), and nothing is broadcast to those any more.
      #
      # There is no stats stream: no built-in page has a stats target, and the
      # payload was a full DashboardStats computation on the capture path.
      STREAMS = {
        list: "rails_error_dashboard:error_list",
        updates: "rails_error_dashboard:error_updates"
      }.freeze

      # A publish runs on the thread that commits the row, in the host's request
      # for a sync capture. One that fails, or takes longer than SLOW_PUBLISH,
      # pauses live updates for PUBLISH_PAUSE (hardening-1-0-rc2/REQ-169).
      # Healthy adapters take a few milliseconds.
      SLOW_PUBLISH = 0.5 # seconds
      PUBLISH_PAUSE = 60 # seconds

      # A frame of a cable adapter: Rails' own and most gems' are under
      # action_cable/subscription_adapter/, and Solid Cable's writer is under
      # solid_cable/.
      CABLE_ADAPTER_FRAME = %r{(?:^|/)(?:action_cable/subscription_adapter|solid_cable)/}

      # Column visibility (which optional cells a row has) used to be two
      # SELECT DISTINCT scans per broadcast. It changes about never.
      COLUMN_VISIBILITY_TTL = 60.seconds

      # @param kind [Symbol] :list (new rows) or :updates (row replaces)
      # @param application_id [Integer, String, nil] nil/blank for the global stream
      # @return [String]
      def self.stream_name(kind, application_id = nil)
        base = STREAMS.fetch(kind)
        return base if application_id.blank?

        # to_i: the id reaches here from a request parameter in the view.
        "#{base}_app_#{application_id.to_s[/\A\d+\z/].to_i}"
      end

      # The streams a dashboard index page subscribes to, by kind.
      # @param application_id [Integer, String, nil] the page's application filter
      # @param filtered [Boolean] any OTHER filter, a sort or a later page is active,
      #   so a new row cannot simply be put on top of the list
      # @return [Hash{Symbol => String}]
      def self.streams_for_view(application_id: nil, filtered: false)
        kinds = filtered ? %i[updates] : %i[list updates]
        kinds.to_h { |kind| [ kind, stream_name(kind, application_id) ] }
      end

      # Broadcast a new error (prepend to the error list)
      # @param error_log [ErrorLog] The newly created error
      def self.broadcast_new(error_log)
        return unless error_log
        return unless publishable?(error_log)

        each_row_html(error_log) do |application_id, html|
          publish do
            Turbo::StreamsChannel.broadcast_prepend_to(
              stream_name(:list, application_id),
              target: "error_list",
              html: html
            )
          end
        end
      rescue => e
        Rails.logger.error("[RailsErrorDashboard] Failed to broadcast new error: #{e.class} - #{e.message}")
        Rails.logger.debug("[RailsErrorDashboard] Backtrace: #{e.backtrace&.first(3)&.join("\n")}")
      end

      # Broadcast an error update (replace its row in the error list)
      # @param error_log [ErrorLog] The updated error
      def self.broadcast_update(error_log)
        return unless error_log
        return unless publishable?(error_log)

        each_row_html(error_log) do |application_id, html|
          publish do
            Turbo::StreamsChannel.broadcast_replace_to(
              stream_name(:updates, application_id),
              target: "error_#{error_log.id}",
              html: html
            )
          end
        end
      rescue => e
        Rails.logger.error("[RailsErrorDashboard] Failed to broadcast error update: #{e.class} - #{e.message}")
        Rails.logger.debug("[RailsErrorDashboard] Backtrace: #{e.backtrace&.first(3)&.join("\n")}")
      end

      # The rows of a batch, as an array, with what broadcasting each one's
      # update reads of it loaded for all of them: the application, whose name
      # is in the global table's row when there is more than one. One query a
      # batch where every row's broadcast ran its own
      # (hardening-1-0-rc2/REQ-98).
      #
      # Loads nothing when no row will go out with that cell: live updates off
      # (the default), a storm, or a single application. And a convenience
      # like the broadcast itself: if it fails, the batch has its rows and each
      # broadcast reads what it needs, as before.
      # @param errors [ActiveRecord::Relation, Array<ErrorLog>]
      # @return [Array<ErrorLog>]
      def self.rows_for_broadcast(errors)
        rows = errors.to_a
        begin
          if rows.any? && available? && calm? && !publishing_paused? && column_visibility(nil)[:application]
            ActiveRecord::Associations::Preloader.new(records: rows, associations: :application).call
          end
        rescue => e
          Rails.logger.debug("[RailsErrorDashboard] Failed to load a batch's applications for its broadcasts: #{e.class} - #{e.message}")
        end
        rows
      end

      # Yields [application_id_or_nil, row_html] once per row stream. The global
      # table has an Application column when there is more than one application;
      # an application's own table never does, so the two need different cells.
      # Rendered once when they come out the same.
      def self.each_row_html(error_log)
        render = lambda do |visibility, show_application|
          render_partial("rails_error_dashboard/errors/error_row",
            error: error_log, show_platform: visibility[:platform],
            show_environment: visibility[:environment], show_application: show_application)
        end

        global = column_visibility(nil)
        yield nil, render.call(global, global[:application])

        application_id = error_log.application_id
        return if application_id.blank?

        yield application_id, render.call(column_visibility(application_id), false)
      end

      # Which optional columns the index table shows, for the global view or for
      # one application -- the same rule the index itself applies. Kept in this
      # process for COLUMN_VISIBILITY_TTL, or until a user action that could
      # change it (a batch delete, AnalyticsCacheManager.clear); another
      # process's answer is at most the TTL old.
      #
      # Never through Rails.cache (hardening-1-0-rc2/REQ-163). This runs on the
      # capture's thread, where a store that hangs holds the host's request for
      # as long as the store's own timeouts let it, once for each call.
      def self.column_visibility(application_id)
        # Held from before the queries: an answer read while forget_columns runs
        # goes into the map it dropped.
        kept = @columns
        now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        columns, read_at = kept[application_id]
        return columns if columns && now - read_at < COLUMN_VISIBILITY_TTL

        read_columns(application_id).tap { |fresh| kept[application_id] = [ fresh, now ].freeze }
      end

      # The next broadcast in this process reads the columns again.
      def self.forget_columns
        @columns = Concurrent::Map.new
        nil
      end
      forget_columns

      def self.read_columns(application_id)
        scope = application_id ? ErrorLog.where(application_id: application_id) : ErrorLog.all
        {
          platform: scope.platform_listed.distinct.pluck(:platform).compact.size > 1,
          environment: ErrorLog.column_names.include?("environment") &&
            scope.distinct.pluck(:environment).compact.size > 1,
          application: application_id.nil? && Application.count > 1
        }.freeze
      end
      private_class_method :read_columns

      # Live updates are a convenience; during a storm they are load. While the
      # breaker is anything but :closed nothing is broadcast -- the page catches
      # up on its next load. Fails towards broadcasting: Gate.state itself
      # answers :closed when storm protection is off or unreadable.
      def self.calm?
        StormProtection::Gate.state == :closed
      rescue StandardError
        true
      end

      # Whether this row goes out now.
      #
      # The row of a failure inside the cable adapter never does
      # (hardening-1-0-rc2/REQ-170). Solid Cable writes on a thread of its own
      # and reports a failed write to Rails.error, so publishing the row of that
      # failure makes the next one, without end. It is stored like any other
      # error; the list shows it on its next load.
      def self.publishable?(error_log)
        return false unless available? && calm? && !publishing_paused?
        return true unless error_log.backtrace.to_s.match?(CABLE_ADAPTER_FRAME)

        # Captured just now, not an old one that somebody resolves.
        if error_log.previously_new_record? || error_log.saved_change_to_occurrence_count?
          pause_publishing("the cable adapter failed: #{error_log.error_type}")
        end
        false
      end
      private_class_method :publishable?

      # Runs the block, one publish to the cable, and pauses live updates if it
      # fails or is slow. While they pause, it does nothing.
      #
      # One at a time in a process. A Redis client sends one command at a time,
      # so with a Redis that hung, five threads waited 2, 4, 6, 8 and 10 s. Now
      # one finds out, and the others give up after SLOW_PUBLISH.
      def self.publish
        return if publishing_paused? || !take_publish_turn

        begin
          started = monotonic_now
          yield
          took = monotonic_now - started
          pause_publishing("a publish took #{took.round(1)} s") if took > SLOW_PUBLISH
        rescue => e
          pause_publishing("a publish failed: #{e.class}") unless row_too_long?(e)
          raise
        ensure
          @publish_lock.synchronize do
            @publisher = nil
            @publish_done.signal
          end
        end
      end
      private_class_method :publish

      # @return [Boolean] false when this publish is to be left out
      def self.take_publish_turn
        me = [ Thread.current, Fiber.current ]
        @publish_lock.synchronize do
          # A host's code that runs inside the publish may capture an error.
          return false if @publisher == me

          give_up_at = monotonic_now + SLOW_PUBLISH
          # A publisher that is not alive was another thread's before a fork.
          while @publisher && @publisher.first.alive?
            left = give_up_at - monotonic_now
            if left <= 0
              pause_publishing("a publish has taken over #{SLOW_PUBLISH} s")
              return false
            end
            @publish_done.wait(@publish_lock, left)
          end
          if publishing_paused?
            @publish_done.signal # the next one waiting has to leave too
            return false
          end

          @publisher = me
          true
        end
      end
      private_class_method :take_publish_turn

      # PostgreSQL's NOTIFY takes at most 8,000 bytes: its adapter refuses a row
      # with a long message, and nothing is wrong with the cable.
      def self.row_too_long?(error)
        error.class.name == "PG::InvalidParameterValue"
      end
      private_class_method :row_too_long?

      def self.publishing_paused?
        paused_until = @publishing_paused_until
        !paused_until.nil? && monotonic_now < paused_until
      end

      def self.pause_publishing(reason)
        return if publishing_paused?

        @publishing_paused_until = monotonic_now + PUBLISH_PAUSE
        Rails.logger.warn("[RailsErrorDashboard] Live updates pause for #{PUBLISH_PAUSE} s: #{reason}")
      end
      private_class_method :pause_publishing

      # Ends a pause.
      def self.resume_publishing
        @publishing_paused_until = nil
      end

      def self.monotonic_now
        Process.clock_gettime(Process::CLOCK_MONOTONIC)
      end
      private_class_method :monotonic_now

      @publish_lock = Mutex.new
      @publish_done = ConditionVariable.new

      # Render a partial using the engine's controller renderer.
      # This ensures engine route helpers (error_path, etc.) are available,
      # unlike Turbo's default ApplicationController.render which uses the host app's context.
      def self.render_partial(partial, **locals)
        RailsErrorDashboard::ApplicationController.render(
          partial: partial,
          locals: locals
        )
      end

      # Check if live updates are switched on and the broadcasting
      # infrastructure is available. The one gate for both ends: the ErrorLog
      # commit callbacks reach it through broadcast_*, and the index asks it
      # before rendering stream tags, so the two cannot disagree.
      # Returns false when config.enable_live_updates is off (the default:
      # broadcasting runs on the capture path), when Turbo/ActionCable isn't
      # loaded, when RED's LiveUpdatesChannel isn't (nobody could subscribe),
      # or when the ActionCable pubsub adapter can't be reached (e.g.,
      # Redis down). Uses a 60-second cooldown after failure to avoid
      # hammering a dead Redis on every error (issue #114).
      # @return [Boolean]
      def self.available?
        return false unless RailsErrorDashboard.configuration.enable_live_updates
        return false unless defined?(Turbo)
        return false unless defined?(ActionCable)
        return false unless defined?(RailsErrorDashboard::LiveUpdatesChannel)

        # Circuit breaker: skip broadcast attempts for 60s after a failure
        if @broadcast_unavailable_until && Time.current < @broadcast_unavailable_until
          return false
        end

        # Verify the pubsub adapter is reachable — without this,
        # broadcast_* calls attempt Redis and fail loudly when it's down
        server = ActionCable.server
        return false unless server.respond_to?(:pubsub)

        server.pubsub
        @broadcast_unavailable_until = nil
        true
      rescue LoadError, StandardError => e
        @broadcast_unavailable_until = Time.current + 60
        RailsErrorDashboard::Logger.debug("Broadcast not available (pausing 60s): #{e.message}")
        false
      end
    end
  end
end
