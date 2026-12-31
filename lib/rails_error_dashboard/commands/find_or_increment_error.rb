# frozen_string_literal: true

module RailsErrorDashboard
  module Commands
    # Command: Find an existing error by hash or create a new one
    # Uses pessimistic locking to prevent race conditions in multi-app scenarios.
    # The whole find-and-write runs inside ONE transaction: a row lock taken
    # by SELECT ... FOR UPDATE lives only as long as the transaction that took
    # it, so a lock on a standalone SELECT was released before the UPDATE ran
    # and two concurrent captures could both read count N and both write N+1.
    #
    # Search order:
    # 0. wont_fix errors with same hash (any age) → increment, status untouched
    # 1. Unresolved errors with same hash last seen within 24 hours → increment occurrence count
    # 2. Resolved errors with same hash (any age) → reopen and increment
    # 3. No match → create new error record
    #
    # Each lookup matches the capture's v2 hash or, failing that, its v1 hash
    # (1.0.0-rc.1's recipe, kept until 2.0). A row found by v1 is moved to v2.
    #
    # Environment is a MATCH dimension, not part of the hash: the same error in
    # staging and production is two rows with independent status. A row with a
    # NULL environment predates the column; it matches as a wildcard and is
    # stamped by the first occurrence that claims it, so history migrates
    # itself without a backfill. An exact match always wins over a NULL one.
    class FindOrIncrementError
      # Context that describes THIS occurrence rather than the error as a
      # group. It is refreshed on every recurrence so the row always shows the
      # latest moment of failure, not the group's first one. Keys
      # absent from @attributes (feature disabled, column not migrated, or a
      # storm :lite capture that shed context) leave the stored payload alone —
      # a shed capture must never blank out a good snapshot.
      REFRESHED_CONTEXT = %i[
        breadcrumbs system_health local_variables instance_variables
        http_method hostname content_type request_duration_ms
      ].freeze

      # How long an open group may go unseen before a capture starts a new one.
      GROUP_WINDOW = 24.hours

      # The longest pause before a refused write is tried again, in seconds.
      RETRY_PAUSE = 0.01

      # The time in which a capture may begin to write again what the database
      # refused: as long as it may wait for a connection, counted from the first
      # refusal. One per capture. LogError hands the same one to the group's
      # write and to the occurrence's (hardening-1-0-rc2/REQ-172). It bounds the
      # tries after each write's second: a first refusal always gets that one.
      class RetryLimit
        # Seconds left, none or less once it is over. The first call starts it.
        def left
          now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
          @ends_at ||= now + Services::CaptureWriteGuard.connection_timeout
          @ends_at - now
        end
      end

      def self.call(error_hash, attributes = {})
        new(error_hash, attributes).call
      end

      # Open groups a capture may still count on: last seen less than
      # GROUP_WINDOW ago, however long ago they were first seen. A row from
      # before last_seen_at was written falls back to occurred_at. The one
      # definition for every lookup that matches an open group, here and in
      # FlushStormCounts (hardening-1-0-rc2, REQ-9 to REQ-11).
      def self.within_group_window(scope)
        scope.where(
          "last_seen_at > :cutoff OR (last_seen_at IS NULL AND occurred_at > :cutoff)",
          cutoff: GROUP_WINDOW.ago
        )
      end

      # attributes[:_error_hash_v1] is the same capture's rc.1 hash, if any.
      # The lookups fall back to it, and a group found by it moves to
      # error_hash (REQ-5). attributes[:_retry_limit] is the capture's
      # RetryLimit; a caller with no other write to share it with leaves it out.
      def initialize(error_hash, attributes = {})
        @error_hash = error_hash
        @attributes = attributes
        @retry_limit = attributes[:_retry_limit] || RetryLimit.new
        v1 = attributes[:_error_hash_v1]
        @error_hash_v1 = v1.present? && v1 != error_hash ? v1 : nil
      end

      # A capture can come to hold two groups, in an order it can't choose: it
      # reopens one and counts on another that holds the same identity, or waits
      # for one that is resolved meanwhile and reopens another. A writer that
      # takes both by id then deadlocks with it, and when the database ends the
      # capture, the error would be lost. So it is written again: what it wrote
      # was rolled back, and nothing else has happened yet. The occurrence row,
      # the notifications and the callbacks come after this returns
      # (hardening-1-0-rc2/REQ-110).
      #
      # The same, once, when the unique index refused it because of a group that
      # was gone by the time the capture looked for it: a delete had it
      # (hardening-1-0-rc2/REQ-134). Nothing is in the way of the second try.
      #
      # SQLite before Rails 8 can refuse it many times over; write_transaction
      # runs it again for that (hardening-1-0-rc2/REQ-130).
      #
      # Not when the write was done and something after it raised (a commit
      # callback): writing it again would count it twice. Nor inside a caller's
      # transaction, which the deadlock ended too.
      def call
        begin
          written = false
          ErrorLog.write_transaction do
            move_to_current_hash(find_or_create).tap { written = true }
          end
        rescue ActiveRecord::Deadlocked, ActiveRecord::RecordNotUnique => error
          raise if written || ErrorLog.current_transaction.open? || !again?(error)

          retry
        end
      end

      private

      # Whether a refused write is tried again. One that deadlocks again is, for
      # as long as a capture may wait for a connection, counted from the first
      # refusal: beside deletes that never pause, MySQL ended 1 in 1,000
      # captures twice in a row (hardening-1-0-rc2/REQ-155). No try begins after
      # that time. The first refusal starts it, and always has its second try: a
      # capture PostgreSQL ended, a second after it began to wait, has one too.
      #
      # It pauses before it says yes, for a random time. Two captures that look
      # for their groups both lock the gap the other's INSERT needs, and the one
      # that is ended takes it again if it comes straight back: they ended each
      # other up to eleven times, until the time was nearly over. With a pause of
      # up to 10 ms, four at most; with 2 ms, six.
      def again?(error)
        left = @retry_limit.left
        return false unless left.positive?
        unless error.is_a?(ActiveRecord::Deadlocked)
          return false if @refused

          @refused = true
        end
        first = !@paused
        @paused = true
        sleep(rand * [ RETRY_PAUSE, left ].min)
        # A pause can take longer than it was asked to.
        first || @retry_limit.left.positive?
      end

      def find_or_create
        # Priority 0: a wont_fix row absorbs its recurrences, at any age
        sticky = find_wont_fix
        return increment_existing(sticky) if sticky

        # Priority 1: Find unresolved match (existing behavior)
        existing = find_unresolved
        return increment_existing(existing) if existing

        # Priority 2: Find resolved match → reopen
        resolved = find_resolved
        return reopen_existing(resolved) if resolved

        # Priority 3: Create new record
        create_new_or_retry
      end

      # Rows with this capture's hash or, failing that, its v1 hash. The v1
      # fallback exists until 2.0, so groups created before the v2 recipe keep
      # their occurrences.
      def with_hash(scope)
        return scope.where(error_hash: @error_hash) unless @error_hash_v1

        scope.where(error_hash: [ @error_hash, @error_hash_v1 ])
             .order(Arel.sql(ErrorLog.sanitize_sql_array([ "CASE WHEN error_hash = ? THEN 0 ELSE 1 END", @error_hash ])))
      end

      # A group found by its v1 hash takes the v2 hash, in a savepoint: if
      # another row already holds that identity, the unique index raises and
      # the group keeps v1. The occurrence is counted either way.
      def move_to_current_hash(error)
        return error unless @error_hash_v1 && error&.error_hash == @error_hash_v1

        ErrorLog.write_transaction(requires_new: true) { error.update_columns(error_hash: @error_hash) }
        error
      rescue ActiveRecord::RecordNotUnique
        error.error_hash = @error_hash_v1
        error.clear_attribute_changes([ :error_hash ])
        error
      end

      # The three lookups are DISJOINT by status, so which row a recurrence
      # lands on never depends on the order they happen to run in.

      # "Won't fix" is a decision that the error recurs and will not be acted
      # on, so it has no time window: the row counts its recurrences for as
      # long as it keeps the status. It used to be matched by find_unresolved
      # for 24 hours and then REOPENED by find_resolved -- sticky for a day,
      # after which the triage decision was silently thrown away.
      def find_wont_fix
        with_environment(
          with_hash(ErrorLog)
            .where(application_id: @attributes[:application_id])
            .where(status: "wont_fix")
        ).lock.order(last_seen_at: :desc).first
      end

      def find_unresolved
        with_environment(
          self.class.within_group_window(
            with_hash(not_wont_fix(ErrorLog.unresolved))
              .where(application_id: @attributes[:application_id])
          )
        ).lock.order(last_seen_at: :desc).first
      end

      def find_resolved
        with_environment(
          with_hash(ErrorLog)
            .where(application_id: @attributes[:application_id])
            .where(status: "resolved")
        ).lock.order(last_seen_at: :desc).first
      end

      # Spelled out rather than where.not(status: "wont_fix"): in SQL that also
      # drops every row whose status is NULL.
      def not_wont_fix(scope)
        scope.where("status IS NULL OR status <> ?", "wont_fix")
      end

      # Restrict to this occurrence's environment or a legacy NULL row, exact
      # first. Literal SQL, no interpolation. A blank environment (column not
      # migrated yet, or an attribute-less caller) leaves the scope unchanged.
      def with_environment(scope)
        env = @attributes[:environment]
        return scope if env.blank? || !ErrorLog.column_names.include?("environment")

        scope.where(environment: [ env, nil ])
             .order(Arel.sql("CASE WHEN environment IS NULL THEN 1 ELSE 0 END"))
      end

      # The subset of REFRESHED_CONTEXT this occurrence actually captured.
      def latest_context
        REFRESHED_CONTEXT.each_with_object({}) do |key, refreshed|
          refreshed[key] = @attributes[key] unless @attributes[key].nil?
        end
      end

      # The request-identity fields the detail page shows beside the context
      # payloads. They are refreshed by the `||` chain in increment_existing,
      # so a capture can move the displayed URL without touching any
      # REFRESHED_CONTEXT key -- and the provenance has to follow the whole
      # displayed snapshot, not just part of it.
      REFRESHED_REQUEST_IDENTITY = %i[
        user_id request_url request_params user_agent ip_address
      ].freeze

      # Provenance for the snapshot the row will DISPLAY.
      #
      # Stamped whenever this occurrence refreshed ANY displayed field. An
      # occurrence that carried nothing (storm :lite, feature switched off)
      # leaves both the snapshot and its provenance alone -- otherwise the row
      # would claim a fresh capture time for evidence from an older event,
      # which is precisely the confusion this exists to remove.
      def context_provenance(refreshed, error = nil)
        return {} unless refreshed.any? || refreshed_request_identity?
        return {} unless ErrorLog.column_names.include?("context_captured_at")

        provenance = { context_captured_at: @attributes[:occurred_at] || Time.current }
        if ErrorLog.column_names.include?("context_fidelity")
          provenance[:context_fidelity] =
            @attributes[:_context_fidelity].presence || snapshot_fidelity(error)
        end
        provenance
      end

      # "full" means every displayed field came from THIS occurrence. When the
      # `||` chain keeps an older value beside a newly refreshed one, the row
      # is showing a mixture of two events, and calling that a fresh full
      # capture is what made the snapshot unreadable: a new request URL sat
      # beside a previous occurrence's user and locals under one timestamp.
      #
      # Keeping the older value is still the right behaviour -- a useful
      # exemplar beats a blank one -- so only the LABEL changes.
      def snapshot_fidelity(error)
        return "full" if error.nil?

        retains_older_value?(error) ? "partial" : "full"
      end

      # Every field whose stored value this capture could RETAIN from an
      # earlier occurrence. Defined once, so a field cannot join the displayed
      # snapshot without joining the provenance policy -- which is exactly how
      # local variables came to be shown beside a "full" label and a newer
      # timestamp while belonging to a different event.
      #
      # Request identity plus the context payloads: both are subject to the
      # same `||` chain, and a reader cannot tell them apart on the page.
      PROVENANCE_TRACKED = (REFRESHED_REQUEST_IDENTITY + REFRESHED_CONTEXT).uniq.freeze

      # True when the row already holds a displayed value that this occurrence
      # did NOT supply, so the `||` chain is about to keep it and the stored
      # snapshot will describe two different events.
      def retains_older_value?(error)
        PROVENANCE_TRACKED.any? do |key|
          next false unless ErrorLog.column_names.include?(key.to_s)

          @attributes[key].nil? && previous_value(error, key).present?
        end
      end

      # read_attribute, never public_send: :instance_variables would otherwise
      # resolve to Ruby's own Object#instance_variables if the generated
      # attribute method were ever absent (ignored_columns, load order), and
      # silently compare an Array of symbols against captured context.
      def previous_value(error, key)
        error.read_attribute(key)
      rescue StandardError
        nil
      end

      def refreshed_request_identity?
        REFRESHED_REQUEST_IDENTITY.any? { |key| !@attributes[key].nil? }
      end

      # The occurred_at a new group of this capture's gets. Taken once: the
      # INSERT's bucket and the one the retry looks in must be the same day's.
      def group_time
        @group_time ||= clamped_group_time(@attributes[:occurred_at])
      end

      # Less than GROUP_WINDOW old, so the group this creates can still be
      # found by its own recurrences if it is read by occurred_at (a NULL
      # last_seen_at), and its group_window bucket stays near today's.
      def clamped_group_time(time)
        return Time.current if time.blank?

        floor = 24.hours.ago + 1.minute
        time < floor ? floor : time
      rescue StandardError
        Time.current
      end

      # A group first seen during a storm has a MINIMAL exemplar: the flush job
      # could only record the first app frame, because a counted-only event
      # captures no backtrace. The comment there promises the next occurrence
      # fills in detail -- it never did, because nothing replaced backtrace on
      # an existing row, so the group kept a single bare path with no line
      # number or caller frame for its whole life.
      #
      # A capture that HAS a real backtrace now upgrades it. Only a full one:
      # a :lite capture sheds context by design and must not overwrite good
      # evidence with less.
      def backtrace_upgrade(error)
        return {} unless @attributes[:backtrace].present?
        return {} if storm_lite?

        stored = error.backtrace.to_s
        return {} if stored.include?("\n") # already a real stack

        incoming = @attributes[:backtrace].to_s
        return {} unless incoming.include?("\n") || incoming.length > stored.length

        upgrade = { backtrace: @attributes[:backtrace] }
        # The source goes with the backtrace it describes: a client's backtrace
        # replacing a server one must make the row client, and the reverse. A
        # caller that names none is RED's own server-side code.
        if ErrorLog.column_names.include?("backtrace_source")
          upgrade[:backtrace_source] = @attributes[:backtrace_source].presence || "server"
        end
        # The row is no longer a reconstructed exemplar: it now carries a real
        # stack from a real capture, so it must stop describing itself as
        # "minimal".
        if ErrorLog.column_names.include?("context_fidelity") && error.context_fidelity.to_s == "minimal"
          upgrade[:context_fidelity] = @attributes[:_context_fidelity].presence || "full"
        end
        upgrade
      end

      def storm_lite?
        @attributes[:_context_fidelity].to_s == "lite"
      end

      # {} unless this is a legacy NULL-environment row being claimed.
      def environment_adoption(error)
        return {} unless ErrorLog.column_names.include?("environment")
        return {} if error.environment.present? || @attributes[:environment].blank?

        { environment: @attributes[:environment] }
      end

      # Writes attrs to an open group and returns the group that counted the
      # occurrence. Giving a group the capture's environment changes its group
      # identity, and an open group may hold that identity already: pre-0.12
      # history, reopened, keeps group_window NULL. The unique index refuses,
      # and the occurrence is counted on that group instead (REQ-80). Only that
      # write takes a savepoint, as in reopen_existing, because on PostgreSQL a
      # unique violation poisons the enclosing transaction; every other
      # increment writes as before.
      def update_or_claim(error, attrs)
        unless attrs.key?(:environment)
          error.update!(attrs)
          return error
        end

        begin
          ErrorLog.write_transaction(requires_new: true) { error.update!(attrs) }
          error
        rescue ActiveRecord::RecordNotUnique
          group_window = error.respond_to?(:group_window) ? error.group_window : nil
          claim_conflicting_row(environment: attrs[:environment], group_window: group_window, error_hash: error.error_hash) || raise
        end
      end

      def increment_existing(error)
        refreshed = latest_context
        update_or_claim(error,
          occurrence_count: error.occurrence_count + 1,
          last_seen_at: Time.current,
          user_id: @attributes[:user_id] || error.user_id,
          request_url: @attributes[:request_url] || error.request_url,
          request_params: @attributes[:request_params] || error.request_params,
          user_agent: @attributes[:user_agent] || error.user_agent,
          ip_address: @attributes[:ip_address] || error.ip_address,
          **refreshed,
          **context_provenance(refreshed, error),
          **backtrace_upgrade(error),
          **environment_adoption(error)
        )
      end

      def reopen_existing(error)
        attrs = {
          resolved: false,
          status: "new",
          resolved_at: nil,
          occurrence_count: error.occurrence_count + 1,
          last_seen_at: Time.current,
          user_id: @attributes[:user_id] || error.user_id,
          request_url: @attributes[:request_url] || error.request_url,
          request_params: @attributes[:request_params] || error.request_params,
          user_agent: @attributes[:user_agent] || error.user_agent,
          ip_address: @attributes[:ip_address] || error.ip_address,
          **(refreshed = latest_context),
          **context_provenance(refreshed, error),
          **backtrace_upgrade(error),
          **environment_adoption(error)
        }
        attrs[:reopened_at] = Time.current if ErrorLog.column_names.include?("reopened_at")
        # The group identity this row takes once it is unresolved again.
        environment = attrs.key?(:environment) ? attrs[:environment] : error.environment
        group_window = error.respond_to?(:group_window) ? error.group_window : nil

        # Savepoint, as in create_new_or_retry: on PostgreSQL a unique
        # violation poisons the enclosing transaction.
        ErrorLog.write_transaction(requires_new: true) { error.update!(attrs) }
        error.just_reopened = true
        error
      rescue ActiveRecord::RecordNotUnique
        # An unresolved row already holds the identity this one would take.
        # Resolved rows from before group_window existed keep it NULL, which
        # the index folds into one '' bucket: reopen one, and a recurrence
        # after it has gone quiet for GROUP_WINDOW reopens the next, and
        # collides. Count the occurrence on the row the
        # index objected to rather than drop the capture.
        claim_conflicting_row(environment: environment, group_window: group_window, error_hash: error.error_hash) || raise
      end

      # Attributes for a brand-new group.
      #
      # The first occurrence IS the snapshot, so its provenance is stamped here
      # rather than inferred later. Internal signalling keys (leading
      # underscore) are carriers between commands, not columns -- passing them
      # to create! raises UnknownAttributeError.
      def new_record_attributes
        attrs = @attributes.reject { |key, _| key.to_s.start_with?("_") }
        attrs = attrs.reverse_merge(resolved: false)
        # The hash the group was looked up by, whatever the caller's attributes
        # hold: under another, the next capture wouldn't find it
        # (hardening-1-0-rc2/REQ-174).
        attrs[:error_hash] = @error_hash if @error_hash.present?

        # The GROUP's occurred_at is clamped into the matching window, even
        # when the EVENT is older. A new row's last_seen_at is now, so the
        # lookups find it by that; the clamp still keeps occurred_at (their
        # fallback when last_seen_at is NULL) and the group_window bucket
        # derived from it within a day of now for a backdated report (a
        # mobile client flushing a queue it collected offline). The event's
        # true time is preserved on its occurrence row, which is what the
        # time-window queries read.
        attrs[:occurred_at] = group_time

        if ErrorLog.column_names.include?("context_captured_at")
          attrs[:context_captured_at] ||= @attributes[:occurred_at] || Time.current
        end
        if ErrorLog.column_names.include?("context_fidelity")
          attrs[:context_fidelity] ||= @attributes[:_context_fidelity].presence || "full"
        end

        attrs
      end

      # The application a caller holds and passed along as _application. Taken
      # only when it is a stored row and the one the new group names, so a
      # caller can't attach a group to another application by mistake.
      def carried_application
        application = @attributes[:_application]
        return unless application.is_a?(Application) && application.persisted?

        application if application.id == @attributes[:application_id]
      end

      def create_new_or_retry
        # Savepoint: on PostgreSQL a unique-violation poisons the enclosing
        # transaction, and the retry lookups below would fail with "current
        # transaction is aborted" instead of finding the winner's row.
        created = ErrorLog.write_transaction(requires_new: true) do
          # The block runs before the row is validated. It hands the row the
          # application the capture holds, where it carried one: `belongs_to`
          # otherwise reads that row again, one SELECT for every new group
          # (hardening-1-0-rc2/REQ-99).
          ErrorLog.create!(new_record_attributes) do |record|
            record.application = carried_application if carried_application
          end
        end
        created.error_hash_v1 = @error_hash_v1
        created
      rescue ActiveRecord::RecordNotUnique
        # Race condition: another process created the same error. Same three
        # lookups, same order, as the first pass.
        retry_sticky = find_wont_fix
        return increment_existing(retry_sticky) if retry_sticky

        retry_existing = find_unresolved

        if retry_existing
          update_or_claim(retry_existing,
            occurrence_count: retry_existing.occurrence_count + 1,
            last_seen_at: Time.current,
            **latest_context,
            **environment_adoption(retry_existing)
          )
        else
          # Also check resolved in race condition path
          retry_resolved = with_environment(
            with_hash(ErrorLog)
              .where(application_id: @attributes[:application_id])
              .where(status: "resolved")
          ).lock.first

          if retry_resolved
            reopen_existing(retry_resolved)
          else
            # A RecordNotUnique means a row with this exact group identity
            # exists right now, so the only way to get here is for the two
            # lookups above to disagree with the index: the colliding row was
            # last seen GROUP_WINDOW ago or more (a backdated capture landing
            # in its UTC day, or the clock skewed) yet still holds this
            # identity. Raising here would abort a
            # capture whose group demonstrably exists -- LogError's blanket
            # rescue turns that into a silently dropped error. Match the row
            # the index actually objected to and increment it instead.
            claim_conflicting_row || raise
          end
        end
      end

      # The unresolved row that owns this group identity, matched exactly as
      # the unique index defines it (application, hash, environment and the
      # immutable group_window bucket) with no time window of its own. A new
      # row's identity comes from this capture; a reopened row brings its own.
      def claim_conflicting_row(environment: @attributes[:environment], group_window: window_for_attributes, error_hash: @error_hash)
        return nil unless ErrorLog.column_names.include?("group_window")

        scope = ErrorLog.unresolved
          .where(error_hash: error_hash)
          .where(application_id: @attributes[:application_id])
        scope = scope.where(environment: environment) if ErrorLog.column_names.include?("environment")
        scope = scope.where(group_window: group_window)

        conflicting = scope.lock.first
        return nil unless conflicting

        conflicting.update!(
          occurrence_count: conflicting.occurrence_count + 1,
          last_seen_at: Time.current,
          **latest_context,
          **environment_adoption(conflicting)
        )
        conflicting
      end

      # The bucket this capture's new group is stamped with: the value
      # ErrorLog#set_group_window computes, from the same clamped time. The
      # event's own day is another one when it is older than the window
      # (hardening-1-0-rc2/REQ-156).
      def window_for_attributes
        group_time.utc.strftime("%Y-%m-%d")
      rescue StandardError
        nil
      end
    end
  end
end
