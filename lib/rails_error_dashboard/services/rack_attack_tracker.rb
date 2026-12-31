# frozen_string_literal: true

module RailsErrorDashboard
  module Services
    # Buffers Rack::Attack events in a thread-local hash and flushes them to the
    # database asynchronously.
    #
    # WHY THIS EXISTS (issue #143): Rack::Attack events were previously only
    # recorded as breadcrumbs. Breadcrumbs are harvested exclusively by LogError,
    # so an event was only ever persisted if an unrelated exception happened to be
    # raised later in the same request. A throttled request returns HTTP 429 and
    # raises nothing, so the event was always discarded when ErrorCatcher cleared
    # the buffer. This tracker persists events independently of error capture.
    #
    # Events are aggregated by (rule, match_type, discriminator, path, method) and
    # counted, rather than stored one row per event — a rate-limit flood is exactly
    # when we must not do one INSERT per request.
    #
    # SAFETY RULES (.claude/skills/host-app-safety/SKILL.md):
    # - Zero I/O in the record path (hash lookup + integer increment)
    # - Never raises — every public method wrapped in rescue
    # - Thread-local state, no mutex needed
    # - LRU eviction bounds memory (rotating-IP attacks cannot grow it unbounded)
    # - Async flush via background job
    class RackAttackTracker
      COUNTS_THREAD_KEY = :red_rack_attack_counts

      # Monotonic timestamp of the moment the buffer became non-empty — the
      # DEADLINE clock, not a "last flush" clock.
      #
      # WHY THE DISTINCTION MATTERS: this used to hold the last flush time and be
      # seeded lazily inside maybe_flush! with `||= now`, which meant the very
      # first event of a buffer set the clock to now and then compared `now - now
      # >= interval` — false, always. A rule that matched once and never again
      # therefore never flushed at all, and a manual `curl` test showed an empty
      # table indefinitely (issue #170, third report). Seeding when the buffer
      # STARTS filling makes the guarantee "buffered data is never older than
      # flush_interval", which is the property the dashboard actually needs.
      DEADLINE_THREAD_KEY = :red_rack_attack_deadline_at

      # Kept as an alias so a host or spec holding the old key name still clears
      # the right slot. Both are cleared together in reset!.
      FLUSH_THREAD_KEY = :red_rack_attack_last_flush

      # Field length caps — must match the column limits in the migration so that
      # truncation happens before the value ever reaches the unique upsert index.
      MAX_RULE_LENGTH          = 250
      MAX_DISCRIMINATOR_LENGTH = 191
      MAX_PATH_LENGTH          = 191
      MAX_METHOD_LENGTH        = 10
      MAX_USER_AGENT_LENGTH    = 191

      # Reserved rule/match_type used to account for counts dropped by LRU
      # eviction. Without this the evicted count vanishes silently and the
      # dashboard under-reports with no indication anything was lost — the same
      # problem StormProtection::CountBuffer solves with an overflow counter.
      # Fallback when configuration is unreadable. Must match
      # Configuration#rack_attack_flush_interval's default.
      DEFAULT_FLUSH_INTERVAL = 5

      OVERFLOW_RULE       = "__overflow__"
      OVERFLOW_MATCH_TYPE = "overflow"

      # Separator for the composite buffer key. Chosen because it cannot appear in
      # an HTTP method and is vanishingly unlikely in a rule name or path.
      KEY_SEPARATOR = ""

      class << self
        # Record a single Rack::Attack event. Called from the AS::Notifications
        # subscriber on every throttle/blocklist/track match.
        #
        # @param rule [String] matched rule name (env["rack.attack.matched"])
        # @param match_type [String] "throttle" | "blocklist" | "track"
        # @param discriminator [String] rate-limit key (usually IP or user id)
        # @param path [String] request path
        # @param http_method [String] request method
        # @param user_agent [String] client user agent, for AI/crawler attribution
        def record(rule:, match_type:, discriminator: nil, path: nil, http_method: nil,
                   user_agent: nil)
          return unless enabled?

          key = build_key(
            truncate(rule, MAX_RULE_LENGTH),
            match_type.to_s,
            truncate(discriminator, MAX_DISCRIMINATOR_LENGTH),
            truncate(path, MAX_PATH_LENGTH),
            truncate(http_method, MAX_METHOD_LENGTH),
            truncate(user_agent, MAX_USER_AGENT_LENGTH)
          )

          counts = (Thread.current[COUNTS_THREAD_KEY] ||= {})

          # Start the deadline the moment the buffer goes from empty to non-empty.
          # Doing it here (rather than lazily at flush-check time) is what makes
          # "never older than flush_interval" true for a buffer that receives
          # exactly one event and then goes quiet.
          Thread.current[DEADLINE_THREAD_KEY] ||= monotonic_now if counts.empty?

          counts[key] = (counts[key] || 0) + 1

          # LRU eviction — bounds memory under rotating-discriminator attacks.
          # Loops because the overflow bucket occupies a slot of its own once
          # created, so a single eviction may not bring the map back under cap.
          # evict_oldest! returns false once only the overflow key is left, which
          # guarantees termination even if max_cache_size is misconfigured to 0.
          while counts.size > max_cache_size
            break unless evict_oldest!(counts)
          end

          maybe_flush!
          nil
        rescue => e
          RailsErrorDashboard::Logger.debug(
            "RackAttackTracker.record failed: #{e.class} - #{e.message}"
          )
          nil
        end

        # Flush buffered counts to the database (async by default).
        # Clears the thread-local buffer before dispatching so a slow/failed
        # flush cannot double-count on the next call.
        def flush!(sync: false)
          counts = Thread.current[COUNTS_THREAD_KEY]
          return if counts.nil? || counts.empty?

          snapshot = counts.dup
          counts.clear
          # Buffer is empty again, so there is nothing to be late: clear the
          # deadline. The next record! reseeds it. Leaving a stale timestamp
          # here would make the very next event look instantly overdue.
          Thread.current[DEADLINE_THREAD_KEY] = nil
          Thread.current[FLUSH_THREAD_KEY] = nil

          dispatch_flush(snapshot, sync: sync)
          nil
        rescue => e
          RailsErrorDashboard::Logger.debug(
            "RackAttackTracker.flush! failed: #{e.class} - #{e.message}"
          )
          nil
        end

        # Flush every live thread's buffer, not just the caller's.
        #
        # WHY: flush! only ever sees Thread.current. Buffers live on the Puma
        # threads that served the requests, so at shutdown (and from a background
        # job) the caller's own buffer is empty while the real counts sit on
        # threads nobody is asking. Without this, everything buffered at SIGTERM
        # is lost, and a rule that matches once and then sees no further traffic
        # on that thread is never persisted at all.
        #
        # Thread#[] reads another thread's fiber-locals directly, so no thread
        # registry is needed — the same approach SwallowedExceptionTracker uses.
        # sync: true because callers are already off the request path.
        def flush_all_threads!
          # The application every thread's rows are filed under, looked up
          # once, by the first thread that has something to flush.
          application_id = :lookup
          Thread.list.each do |thread|
            # Rescue per thread, not just around the whole loop: one thread
            # whose write fails must not strand the buffers of every thread
            # after it in the list.
            begin
              counts = thread[COUNTS_THREAD_KEY]
              next if counts.nil? || counts.empty?

              snapshot = counts.dup
              counts.clear
              thread[DEADLINE_THREAD_KEY] = nil
              thread[FLUSH_THREAD_KEY] = nil

              application_id = Commands::FlushRackAttackEvents.current_application_id if application_id == :lookup
              dispatch_flush(snapshot, sync: true, application_id: application_id)
            rescue => e
              RailsErrorDashboard::Logger.debug(
                "RackAttackTracker.flush_all_threads! skipped a thread: #{e.class} - #{e.message}"
              )
            end
          end
          nil
        rescue => e
          RailsErrorDashboard::Logger.debug(
            "RackAttackTracker.flush_all_threads! failed: #{e.class} - #{e.message}"
          )
          nil
        end

        # Drain this thread's buffer at the end of a unit of work (a request or a
        # job), if it has been waiting longer than flush_interval.
        #
        # WHY THIS EXISTS (issue #170, third report): before this, the ONLY
        # in-process drain was maybe_flush! inside record, so the buffer could
        # only ever be flushed by a LATER event landing on the SAME thread. Two
        # consequences, both reported as "no events are recorded at all":
        #
        #   1. A rule that matched once showed nothing until the process exited.
        #      `curl` once, look at the dashboard, see an empty table — forever.
        #   2. Worse, Puma reuses and retires threads. Counts buffered on a thread
        #      that dies are unreachable to flush_all_threads! (it walks
        #      Thread.list), so they were lost outright, not merely delayed.
        #      Measured: 5 of 5 events lost when the serving threads exited.
        #
        # ActiveSupport::Executor#to_complete is the right boundary because Rails
        # already guarantees it runs once per request and once per job. Crucially,
        # ActionDispatch::Executor returns a Rack::BodyProxy and defers the hook
        # until the SERVER CLOSES THE RESPONSE BODY — so this runs after the client
        # has its bytes and cannot delay the response (safety rule 2).
        #
        # The flush is gated on flush_due?, so a flood does not turn into one
        # UPDATE per request — the exact regression #143's buffer exists to
        # prevent. Measured 0.068 ms/req gated vs 0.508 ms/req ungated.
        def flush_if_due!
          return unless enabled?
          return unless flush_due?

          # sync: the response is already sent, so there is nothing left to block,
          # and enqueueing a job per interval would be more overhead than the
          # single upsert it replaces.
          flush!(sync: true)
          nil
        rescue => e
          RailsErrorDashboard::Logger.debug(
            "RackAttackTracker.flush_if_due! failed: #{e.class} - #{e.message}"
          )
          nil
        end

        # Clear thread-local state without persisting. Used by specs and by
        # thread teardown paths.
        def reset!
          Thread.current[COUNTS_THREAD_KEY] = nil
          Thread.current[DEADLINE_THREAD_KEY] = nil
          Thread.current[FLUSH_THREAD_KEY] = nil
          nil
        rescue => e
          nil
        end

        # Current buffered counts (inspection / specs). Non-destructive.
        def buffered_counts
          (Thread.current[COUNTS_THREAD_KEY] || {}).dup
        rescue => e
          {}
        end

        # Decompose a buffer key back into its parts.
        #
        # The limit must match the field count exactly. With a limit of 5 the
        # user agent would be glued onto http_method instead of standing alone.
        # split also drops trailing empty fields without the limit, so a key
        # whose user agent is blank must still yield six elements.
        #
        # @return [Array<String>] [rule, match_type, discriminator, path, http_method, user_agent]
        def parse_key(key)
          parts = key.to_s.split(KEY_SEPARATOR, 6)
          parts.fill("", parts.length, 6 - parts.length)
        end

        # Cheap deadline check — a float subtraction, no I/O.
        #
        # Returns true when the buffer has been waiting at least flush_interval.
        # Uses a monotonic clock: Time.now can jump backwards (NTP correction,
        # leap second) and would then defer the flush indefinitely.
        def flush_due?
          deadline = Thread.current[DEADLINE_THREAD_KEY]
          return false if deadline.nil?

          (monotonic_now - deadline) >= flush_interval
        rescue => e
          false
        end

        def monotonic_now
          Process.clock_gettime(Process::CLOCK_MONOTONIC)
        end

        private

        def enabled?
          RailsErrorDashboard.configuration.enable_rack_attack_tracking
        rescue => e
          false
        end

        def build_key(*parts)
          parts.map(&:to_s).join(KEY_SEPARATOR)
        end

        # Evict the oldest entry, rolling its count into the overflow bucket so
        # the total stays truthful. Ruby hashes preserve insertion order, so the
        # first key is the oldest.
        #
        # The overflow key is skipped when choosing a victim: it is written once
        # and would otherwise be the oldest key forever, so evicting it would
        # discard exactly the accounting this method exists to keep.
        # @return [Boolean] true if an entry was evicted, false if the overflow
        #   bucket is all that remains (which is what terminates the caller's loop)
        def evict_oldest!(hash)
          oldest_key = hash.each_key.find { |k| k != overflow_key }
          return false unless oldest_key

          dropped = hash.delete(oldest_key).to_i
          hash[overflow_key] = (hash[overflow_key] || 0) + dropped if dropped.positive?
          true
        end

        def overflow_key
          @overflow_key ||= build_key(
            OVERFLOW_RULE, OVERFLOW_MATCH_TYPE, "", "", "", ""
          )
        end

        # Cheap periodic flush check on the record path — no I/O.
        def maybe_flush!
          flush! if flush_due?
        end

        # Dispatch asynchronously so the request path never waits on the DB.
        # Falls back to a synchronous write if enqueueing fails (e.g. no queue
        # backend configured) — losing the events would be worse, and this only
        # happens on the flush interval, not per event.
        def dispatch_flush(snapshot, sync: false, application_id: :lookup)
          return if snapshot.empty?

          if sync
            # The write is RED's own, not the host's activity.
            BreadcrumbCollector.without_trail do
              Commands::FlushRackAttackEvents.call(counts: snapshot, application_id: application_id)
            end
          else
            RackAttackFlushJob.perform_later(snapshot)
          end
        rescue => e
          RailsErrorDashboard::Logger.debug(
            "RackAttackTracker.dispatch_flush enqueue failed, " \
            "falling back to sync: #{e.class} - #{e.message}"
          )
          begin
            # On the host's request (hardening-1-0-rc2/REQ-130).
            ErrorLogsRecord.with_write_wait(CaptureWriteGuard.connection_timeout) do
              BreadcrumbCollector.without_trail { Commands::FlushRackAttackEvents.call(counts: snapshot) }
            end
          rescue => inner
            RailsErrorDashboard::Logger.debug(
              "RackAttackTracker sync fallback failed: #{inner.class} - #{inner.message}"
            )
          end
        end

        def max_cache_size
          RailsErrorDashboard.configuration.rack_attack_max_cache_size || 1000
        rescue => e
          1000
        end

        def flush_interval
          RailsErrorDashboard.configuration.rack_attack_flush_interval || DEFAULT_FLUSH_INTERVAL
        rescue => e
          DEFAULT_FLUSH_INTERVAL
        end

        # Truncate to the column limit and strip the key separator. A rule name
        # or path containing KEY_SEPARATOR would otherwise shift every field on
        # parse — silently writing the discriminator into the path column.
        def truncate(str, max)
          s = str.to_s
          s = s.delete(KEY_SEPARATOR) if s.include?(KEY_SEPARATOR)
          s.length > max ? s[0, max] : s
        end
      end
    end
  end
end
