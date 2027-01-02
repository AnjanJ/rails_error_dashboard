# frozen_string_literal: true

module RailsErrorDashboard
  module Services
    module StormProtection
      # Facade for the storm-protection hot path. One call per capture attempt:
      #
      #   Gate.admit!(exception, context) # => :full | :lite | :count_only
      #
      #   :full       — capture everything (the normal path)
      #   :lite       — capture the error + occurrence row, shed context
      #                 (breadcrumbs / system health / locals / ivars)
      #   :count_only — nothing stored now; counted in memory, reconciled
      #                 onto ErrorLog.occurrence_count by the flush job
      #
      # Safety contract (mirrors SwallowedExceptionTracker):
      # - FAILS OPEN: any internal error → :full. Protection must never be
      #   the thing that loses an error.
      # - Zero I/O on the hot path. The only DB-adjacent work is enqueueing
      #   the flush job at most once per flush interval, and one notification
      #   per episode. Neither is enqueued inside a host transaction: a queue
      #   in the host's database could abort it, or be rolled back with it
      #   (hardening-1-0-rc2/REQ-179).
      # - Budget: digest + atomic increment + comparisons (~µs). Benchmarked.
      # - Per-process state; Puma workers each run their own breaker. No
      #   thread-locals — shared atomics, so no Thread.current cleanup needed.
      #
      # IMPORTANT ordering: callers must run ExceptionFilter (ignore list +
      # static sampling) BEFORE this gate — ignored exceptions must never
      # count toward storm state or be reconciled into ErrorLogs.
      class Gate
        class << self
          def admit!(exception, context = {})
            return :full unless enabled?

            state = breaker.record!
            maybe_storm_notification(state)

            decision = decide(state, exception, context)
            maybe_flush!
            decision
          rescue => e
            RailsErrorDashboard::Services::CaptureFailureLog.report("Services::StormProtection::Gate.admit!", e, exception) do
              "StormProtection failed open: #{e.class} - #{e.message}"
            end
            :full
          end

          # While the breaker is not closed, per-error notifications are
          # suppressed (a single storm notification replaces them).
          def notifications_suppressed?
            enabled? && breaker.state != :closed
          rescue
            false
          end

          # Always-on cap for auto-created issues (a storm of NEW critical
          # fingerprints must not open 500 GitHub/Linear issues). Token
          # bucket: N per rolling window, per process. Each call consumes a
          # token — call only when actually about to create an issue.
          def issue_creation_allowed?
            return true unless enabled?

            now = monotonic_now
            window = RailsErrorDashboard.configuration.auto_issue_rate_limit_window_minutes.to_i * 60
            limit = RailsErrorDashboard.configuration.auto_issue_rate_limit_count.to_i

            @issue_window_start ||= now
            @issue_window_count ||= Concurrent::AtomicFixnum.new(0)

            if now - @issue_window_start >= window
              @issue_window_start = now
              @issue_window_count = Concurrent::AtomicFixnum.new(0)
            end

            @issue_window_count.increment <= limit
          rescue
            true
          end

          def state
            enabled? ? breaker.state : :closed
          rescue
            :closed
          end

          # Exposed for the flush job (episode metadata for storm_events).
          def breaker
            @breaker ||= CircuitBreaker.new
          end

          def count_buffer
            @count_buffer ||= CountBuffer.new
          end

          def fingerprint_buckets
            @fingerprint_buckets ||= FingerprintBuckets.new
          end

          # Drain the count buffer if the flush interval has elapsed.
          #
          # Wired to Rails.application.executor.to_complete, so it runs at the
          # end of every request and every job. Without it the buffer is only
          # ever drained by a LATER admit! on this process (see maybe_flush!),
          # and the tail of a burst sits in memory indefinitely: when the
          # errors stop, so does the only thing that would write them out.
          #
          # Interval-gated, so a flood does not turn into one enqueue per
          # request -- the cost per call is a monotonic clock read and a
          # comparison.
          def flush_if_due!
            return unless enabled?

            # Advance the breaker by the clock before flushing. When errors
            # stop, this (end of every request and job) is the only thing left
            # that can move it out of :open, and doing it first means an
            # episode that has just ended is persisted by this very flush.
            breaker.tick!
            maybe_flush!
            nil
          rescue => e
            RailsErrorDashboard::Logger.debug(
              "Gate.flush_if_due! failed: #{e.class} - #{e.message}"
            )
            nil
          end

          # Drain everything still buffered, NOW, whatever the interval says.
          #
          # Wired to at_exit. Everything counted since the last flush lives in
          # this process's memory, so without this every deploy (SIGTERM) drops
          # the tail of whatever was in flight.
          #
          # Writes SYNCHRONOUSLY rather than enqueueing: at process exit a job
          # handed to the queue may never be picked up, and on an in-process
          # adapter it certainly will not. This is the same choice
          # RackAttackTracker#flush_all_threads! makes for the same reason.
          #
          # at_exit, not Signal.trap -- trapping would clobber Puma's USR1/USR2
          # handlers (safety rule 9).
          def drain!
            return unless enabled?
            return unless count_buffer.any? || breaker.episode_snapshot

            snapshot = count_buffer.snapshot!
            episode = breaker.episode_snapshot

            result = Commands::FlushStormCounts.call(
              entries: snapshot[:entries],
              overflow: snapshot[:overflow],
              episode: serialize_episode(episode),
              batch_id: snapshot[:batch_id]
            )
            log_lost_counts(result, snapshot)
            breaker.clear_closed_episode!
            nil
          rescue => e
            # A drain at shutdown must never raise into whatever is exiting.
            RailsErrorDashboard::Logger.error(
              "Gate.drain! failed: #{e.class} - #{e.message}"
            )
            nil
          end

          # Test hook + fork hygiene: fresh state, no leftover episodes.
          def reset!
            @breaker = nil
            @count_buffer = nil
            @fingerprint_buckets = nil
            @probe_counter = nil
            @probe_epoch = nil
            @issue_window_start = nil
            @issue_window_count = nil
            @last_flush = nil
            @storm_notified_episode = nil
          end

          private

          # The command reports a failure in its result and does not raise, and
          # nothing retries a drain: the buffer is empty and the process is
          # exiting, so what was not stored is lost. Say how much
          # (hardening-1-0-rc2/REQ-110).
          #
          # Overflowed events have no group, so only a flush that failed as a
          # whole adds them. The command has already logged the failure's
          # class. Its message stays out of this line: a store's message can
          # quote the row (see CaptureFailureLog).
          def log_lost_counts(result, snapshot)
            return unless result[:success] == false || result[:failed].to_i.positive?

            buffered = snapshot[:entries].sum { |entry| entry["count"].to_i }
            buffered += snapshot[:overflow].to_i if result[:success] == false
            lost = buffered - result[:reconciled].to_i
            return unless lost.positive?

            RailsErrorDashboard::Logger.error(
              "Gate.drain! could not store #{lost} of #{buffered} counted events " \
              "(#{snapshot[:entries].size} groups buffered); the process is exiting, so they are lost"
            )
          end

          def enabled?
            RailsErrorDashboard.configuration.enable_storm_protection
          end

          # All identity computation happens here, once, in locals — no
          # shared mutable caches (thread safety by construction).
          #
          # Only the gate key is built per event. The exemplar (the redacted,
          # scrubbed copy the count buffer keeps for a fingerprint) is built
          # only when the buffer stores a new entry: for every other event it
          # would be thrown away, and redacting and scrubbing it was most of
          # the storm check's cost.
          def decide(state, exception, context)
            case state
            when :open
              count!(exception, context, gate_identity(exception, context))
              :count_only
            when :half_open
              # Probe: a trickle of :lite captures tells us whether the storm
              # has actually subsided; everything else stays counted. The FIRST
              # event of each half-open period is the probe (then every tenth):
              # a recovering app with a slow trickle must not wait nine errors
              # before we look at one.
              if next_probe_index % 10 == 1
                :lite
              else
                count!(exception, context, gate_identity(exception, context))
                :count_only
              end
            when :shedding
              # Never :full while shedding — context capture is request-thread
              # CPU we can't afford. Buckets still apply their per-fingerprint
              # row sampling underneath.
              identity = gate_identity(exception, context)
              if fingerprint_buckets.decide(gate_key_for(identity)) == :count_only
                count!(exception, context, identity)
                :count_only
              else
                :lite
              end
            else # :closed
              identity = gate_identity(exception, context)
              decision = fingerprint_buckets.decide(gate_key_for(identity))
              count!(exception, context, identity) if decision == :count_only
              decision
            end
          end

          def count!(exception, context, identity)
            count_buffer.record(gate_key_for(identity)) { exemplar(identity, exception, context) }
          end

          # Who this error is, computed once per event in locals: what the
          # gate key needs, plus what the exemplar reuses if the buffer stores
          # a new entry. The identity digest is hashed from the RAW message,
          # and must match what the sync and async paths hash. The custom
          # fingerprint lambda is the user's code, so it runs once, here.
          #
          # Neither v2 nor v1 is computed per event. The key is
          # ErrorHashGenerator.gate_source, which costs what rc.1's identity
          # did and never puts two v2 groups in one entry; v2 and v1 wait for
          # the exemplar, built once per new buffer entry (design.md, the gate
          # amendment of 2026-11-21).
          def gate_identity(exception, context)
            raw_message = exception.message.to_s[0, ErrorHashGenerator::HASH_MESSAGE_LIMIT]
            normalized = ErrorHashGenerator.normalize_message(raw_message)
            {
              raw_message: raw_message,
              normalized_message: normalized,
              gate_source: ErrorHashGenerator.gate_source(
                exception,
                normalized_message: normalized,
                controller_name: context[:controller_name],
                action_name: context[:action_name]
              ),
              custom_hash: custom_hash_for(exception, context),
              # Only an EXPLICIT environment from the caller. nil means "the
              # worker's own environment", resolved at flush time exactly as
              # LogError resolves it for a full capture.
              environment: context[:environment].to_s.strip.presence&.[](0, 64)
            }
          end

          # The exemplar for one error, identity included: what the count buffer
          # stores for it. The hot path never calls this; it is the whole thing
          # in one call, for callers that want the parts up front.
          def gate_parts(exception, context)
            exemplar(gate_identity(exception, context), exception, context)
          end

          # Cheap in-process bucketing key. Deliberately NOT the canonical
          # error_hash (that needs application_id = DB); the flush job
          # recomputes the canonical hash from the stored parts.
          # Environment is a MATCH dimension (one row per environment), so it
          # is part of the in-process key too: a staging event and a
          # production event of the same error must not share one entry, or
          # the flush job would reconcile both into whichever environment
          # the worker runs in. Scrubbed, as the exemplar's copy is.
          def gate_key_for(identity)
            identity[:gate_key] ||= Digest::SHA256.hexdigest(
              "#{identity[:custom_hash] || identity[:gate_source]}|#{EncodingSanitizer.scrub_deep(identity[:environment])}"
            )[0..15]
          end

          # What the count buffer keeps for a fingerprint it hasn't seen:
          # everything below is buffered, JSON-encoded for StormFlushJob and
          # later INSERTed, so no String may keep an invalid byte.
          #
          # The message is redacted before it goes in the buffer, because the
          # buffer is shipped to StormFlushJob -- a durable queue on Sidekiq or
          # Solid Queue. It survives as an exemplar for the minimal ErrorLog row
          # a first-seen fingerprint gets, which FlushStormCounts would redact
          # at INSERT anyway; doing it here means the secret never reaches the
          # queue's backing store at all.
          #
          # Both identities are computed here, once per new entry.
          # opaque_identity is v2, and opaque_identity_v1 lets the flush find
          # a group created before v2 (REQ-5). An entry buffered by rc.1 has
          # only opaque_identity, which is v1, so it still flushes under v1
          # (REQ-6). A custom fingerprint gets no v1 (REQ-7).
          def exemplar(identity, exception, context)
            frame = ErrorHashGenerator.extract_app_frame_from_locations(exception) ||
                    ErrorHashGenerator.extract_app_frame(exception.backtrace)
            opaque_v1 = unless identity[:custom_hash]
              ErrorHashGenerator.opaque_identity(
                error_class: exception.class.name,
                normalized_message: identity[:normalized_message],
                frames: frame,
                controller_name: context[:controller_name]&.to_s,
                action_name: context[:action_name]&.to_s
              )
            end
            EncodingSanitizer.scrub_deep(
              error_class: exception.class.name,
              opaque_identity: ErrorHashGenerator.v2_identity(
                exception,
                normalized_message: identity[:normalized_message],
                controller_name: context[:controller_name],
                action_name: context[:action_name]
              ),
              opaque_identity_v1: opaque_v1,
              # Scrubbed before redaction: the filter's regexes raise on invalid bytes.
              message: redact(EncodingSanitizer.scrub(identity[:raw_message])),
              # As a stored backtrace has it, and here, where the root is the
              # one it was raised under: the flush may run on the next release
              # (hardening-1-0-rc2/REQ-147).
              first_app_frame: frame && BacktraceProcessor.shorten_gem_path(EncodingSanitizer.scrub(frame)),
              controller_name: context[:controller_name]&.to_s,
              action_name: context[:action_name]&.to_s,
              custom_hash: identity[:custom_hash],
              environment: identity[:environment],
              # Whose backtrace first_app_frame came from, for the row the flush
              # may build from it. Not part of the identity or the gate key: a
              # client report and a server capture of one error share an entry,
              # which keeps the first event's frame, and so its source.
              capture_source: context[:_capture_source] == "client" ? "client" : "server"
            )
          end

          # When a custom fingerprint lambda is configured the canonical hash
          # doesn't include application_id, so the gate can compute it exactly
          # — the flush job then reconciles by hash directly.
          def custom_hash_for(exception, context)
            return nil unless RailsErrorDashboard.configuration.custom_fingerprint

            result = BreadcrumbCollector.with_trail do # host code
              RailsErrorDashboard.configuration.custom_fingerprint.call(exception, context)
            end
            return nil unless result.is_a?(String) && !result.empty?

            Digest::SHA256.hexdigest(result)[0..15]
          rescue
            nil
          end

          # Memoized ActiveSupport::ParameterFilter, no I/O -- safe on the hot
          # path. Fails closed: if filtering breaks, the exemplar is
          # [FILTERED], never the raw message, so the raw text can't reach the
          # flush job's queued arguments.
          def redact(message)
            return message if message.blank?
            return message unless RailsErrorDashboard.configuration.filter_sensitive_data

            SensitiveDataFilter.filter_attributes({ message: message })[:message] || message
          rescue StandardError
            SensitiveDataFilter::FILTERED_REPLACEMENT
          end

          def probe_counter
            @probe_counter ||= Concurrent::AtomicFixnum.new(0)
          end

          # 1-based index of this event within the current half-open period.
          # The reset is deliberately lock-free: two threads racing on a fresh
          # epoch can at worst both start from a new counter, which admits one
          # extra :lite probe. Nothing is lost and nothing can raise.
          def next_probe_index
            epoch = breaker.half_open_epoch
            if @probe_epoch != epoch
              @probe_epoch = epoch
              @probe_counter = Concurrent::AtomicFixnum.new(0)
            end
            probe_counter.increment
          end

          # Piggyback flush (SwallowedExceptionTracker pattern): cheap
          # timestamp check per admit; enqueue at most once per interval.
          #
          # Inside a host transaction the flush waits for it to end. The counts
          # stay in the buffer until then, so a flush that never runs (a host
          # callback raised first) loses none: the next interval flushes them.
          def maybe_flush!
            now = monotonic_now
            interval = RailsErrorDashboard.configuration.storm_flush_interval_seconds.to_i
            return if now - (@last_flush ||= now) < interval
            return unless count_buffer.any? || breaker.episode_snapshot

            @last_flush = now
            CaptureWriteGuard.defer { enqueue_flush }
          rescue => e
            RailsErrorDashboard::Services::CaptureFailureLog.report("Services::StormProtection::Gate.maybe_flush!", e) do
              "Storm flush failed: #{e.class} - #{e.message}"
            end
          end

          # Takes the buffer's counts and hands them to the flush job.
          def enqueue_flush
            # A drain! may have run while this waited for the host's transaction.
            return unless count_buffer.any? || breaker.episode_snapshot

            snapshot = count_buffer.snapshot!
            episode = breaker.episode_snapshot

            begin
              job = StormFlushJob.perform_later(
                entries: snapshot[:entries],
                overflow: snapshot[:overflow],
                episode: serialize_episode(episode),
                batch_id: snapshot[:batch_id]
              )
              # Active Job swallows ActiveJob::EnqueueError and returns false
              # (and a job that was not enqueued says so) — a failed handoff
              # that never raises.
              unless ApplicationJob.enqueued?(job)
                raise "StormFlushJob was not enqueued: #{ApplicationJob.enqueue_failure_reason(job)}"
              end
            rescue => e
              # The queue is often the very thing that is down during a storm
              # (a SolidQueue enqueue is a DB write). The batch is not gone:
              # put it back so the next interval retries, and leave the
              # closed episode in place so it is persisted by that retry.
              count_buffer.restore(snapshot[:entries], snapshot[:overflow])
              RailsErrorDashboard::Services::CaptureFailureLog.report("Services::StormProtection::Gate.maybe_flush! (enqueue)", e) do
                "Storm flush enqueue failed (batch retained for retry): #{e.class} - #{e.message}"
              end
              return
            end

            breaker.clear_closed_episode!
          end

          def serialize_episode(episode)
            return nil unless episode

            {
              "started_at" => episode[:started_at]&.iso8601,
              "ended_at" => episode[:ended_at]&.iso8601,
              "peak_rate_per_minute" => episode[:peak_rate_per_minute],
              "reached_open" => episode[:reached_open]
            }
          end

          # One notification per storm episode, on the first transition out
          # of :closed. Inside a host transaction it waits for it to end.
          def maybe_storm_notification(state)
            return if state == :closed
            return unless RailsErrorDashboard.configuration.storm_notification
            # A storm on staging should not page whoever is on call for production.
            return unless RailsErrorDashboard::Services::NotificationThrottler.environment_allowed?

            episode = breaker.episode_snapshot
            return unless episode
            return if @storm_notified_episode == episode[:started_at]

            @storm_notified_episode = episode[:started_at]
            arguments = {
              started_at: episode[:started_at].iso8601,
              state: state.to_s,
              locale: ApplicationJob.enqueue_locale
            }
            CaptureWriteGuard.defer { StormNotificationJob.perform_later(**arguments) }
          rescue => e
            RailsErrorDashboard::Services::CaptureFailureLog.report("Services::StormProtection::Gate.maybe_storm_notification", e) do
              "Storm notification enqueue failed: #{e.class} - #{e.message}"
            end
          end

          def monotonic_now
            Process.clock_gettime(Process::CLOCK_MONOTONIC)
          end
        end
      end
    end
  end
end
