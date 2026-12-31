# frozen_string_literal: true

module RailsErrorDashboard
  class ErrorLog < ErrorLogsRecord
    self.table_name = "rails_error_dashboard_error_logs"

    # Transient flag: set to true when a resolved/wont_fix error is reopened by FindOrIncrementError.
    # Not persisted — used by LogError to decide notification behavior.
    attr_accessor :just_reopened

    # Transient: the rc.1 (v1) hash of the capture that created this row, set
    # by FindOrIncrementError. Not persisted. IssueTrackerSubscriber uses it to
    # link a new group to the issue its v1 group already has (REQ-62).
    attr_accessor :error_hash_v1

    # Was this error previously resolved and then reopened due to recurrence?
    # Uses the persisted `reopened_at` column (set by FindOrIncrementError).
    def reopened?
      respond_to?(:reopened_at) && reopened_at.present?
    end

    # Priority level constants
    # Using industry standard: P0 = Critical (highest), P3 = Low (lowest)
    PRIORITY_LEVELS = {
      3 => { label: "Critical", short_label: "P0", color: "danger", emoji: "🔴" },
      2 => { label: "High", short_label: "P1", color: "warning", emoji: "🟠" },
      1 => { label: "Medium", short_label: "P2", color: "info", emoji: "🟡" },
      0 => { label: "Low", short_label: "P3", color: "secondary", emoji: "⚪" }
    }.freeze

    # Application association
    belongs_to :application, optional: false

    # User association - works with both single and separate database
    # When using separate database, joins are not possible, but Rails
    # will automatically fetch users in a separate query when using includes()
    # The host's user model, or a `user` that answers nil where it has none
    # (ErrorLogsRecord.belongs_to_host_user).
    belongs_to_host_user

    # Association for tracking individual error occurrences
    has_many :error_occurrences, class_name: "RailsErrorDashboard::ErrorOccurrence", dependent: :destroy
    # Deleted before the occurrences, without loading their payloads
    has_many :occurrence_contexts, class_name: "RailsErrorDashboard::ErrorOccurrenceContext", dependent: :delete_all

    # Hour buckets for storm-shed events. delete_all, not destroy: these rows
    # are pure counters with no callbacks, and a group can own one per hour.
    #
    # The association has to live HERE. `dependent:` on EventCount's own
    # belongs_to is rejected by Rails (":dependent option must be one of
    # [:destroy, :delete, :destroy_async]"), so the cleanup can only be
    # declared from the parent side. Retention deletes them separately as well,
    # because it uses delete_all, which does not fire callbacks.
    has_many :event_counts, class_name: "RailsErrorDashboard::EventCount", dependent: :delete_all

    # Comments used as internal audit trail for workflow actions (snooze, mute, status changes).
    # Manual comment form removed in v0.6 — discussion now lives on issue tracker.
    #
    # inverse_of is spelled out: naming foreign_key turns off Rails' automatic
    # inverse, and without one a comment built through `error.comments` loaded
    # its error again to validate it (hardening-1-0-rc2/REQ-100).
    has_many :comments, class_name: "RailsErrorDashboard::ErrorComment", foreign_key: :error_log_id,
                        inverse_of: :error_log, dependent: :destroy

    # Cascade pattern associations
    # parent_cascade_patterns: patterns where this error is the CHILD (errors this one follows)
    has_many :parent_cascade_patterns, class_name: "RailsErrorDashboard::CascadePattern",
             foreign_key: :child_error_id, dependent: :destroy
    # child_cascade_patterns: patterns where this error is the PARENT (errors that follow this one)
    has_many :child_cascade_patterns, class_name: "RailsErrorDashboard::CascadePattern",
             foreign_key: :parent_error_id, dependent: :destroy
    has_many :cascade_parents, through: :parent_cascade_patterns, source: :parent_error
    has_many :cascade_children, through: :child_cascade_patterns, source: :child_error

    validates :error_type, presence: true
    validates :message, presence: true
    validates :occurred_at, presence: true

    scope :unresolved, -> { where(resolved: false) }
    scope :resolved, -> { where(resolved: true) }
    scope :recent, -> { order(occurred_at: :desc) }
    scope :by_error_type, ->(type) { where(error_type: type) }
    scope :by_type, ->(type) { where(error_type: type) }
    scope :by_platform, ->(platform) { where(platform: platform) }
    # Where the error ran, so not the two crash sources stored in that column. NOT
    # IN alone would drop rows with no platform: NULL is never true for it.
    scope :platform_listed, -> {
      where("#{quoted_table_name}.platform IS NULL OR #{quoted_table_name}.platform NOT IN (?)", Services::CrashCapture::PLATFORMS)
    }
    scope :by_environment, ->(environment) { where(environment: environment) }
    scope :last_24_hours, -> { where("occurred_at >= ?", 24.hours.ago) }
    scope :last_week, -> { where("occurred_at >= ?", 1.week.ago) }

    # The errors with a breadcrumb of one of these categories, and the errors
    # whose system-health snapshot holds a value under this key, not null
    # (hardening-1-0-rc2/REQ-118). For the pages that read one kind of crumb or
    # one part of the snapshot out of every error in their window. LogError is
    # the one writer of both columns, with to_json: no spaces, a crumb's
    # category under "c", the snapshot's keys at the top. A quote inside a
    # crumb's text is stored escaped, so it can't look like a category. "!"
    # escapes the "_" of a name, as in Queries::ErrorsList#filter_by_search.
    scope :with_breadcrumb, ->(*categories) {
      where(([ "breadcrumbs LIKE ? ESCAPE '!'" ] * categories.size).join(" OR "),
            *categories.map { |category| "%#{sanitize_sql_like(%("c":"#{category}"), "!")}%" })
    }
    scope :with_health_section, ->(key) {
      where("system_health LIKE ? ESCAPE '!'", "%#{sanitize_sql_like(%("#{key}":{), "!")}%")
    }

    # Phase 3: Workflow Integration scopes
    scope :active, -> { where("snoozed_until IS NULL OR snoozed_until < ?", Time.current) }
    scope :snoozed, -> { where("snoozed_until IS NOT NULL AND snoozed_until >= ?", Time.current) }
    scope :by_status, ->(status) { where(status: status) }
    scope :assigned, -> { where.not(assigned_to: nil) }
    scope :unassigned, -> { where(assigned_to: nil) }
    scope :by_assignee, ->(name) { where(assigned_to: name) }
    scope :by_priority, ->(level) { where(priority_level: level) }
    scope :muted, -> { where(muted: true) }
    scope :unmuted, -> { where(muted: false) }

    # Set defaults and tracking
    before_validation :set_defaults, on: :create
    before_create :set_tracking_fields
    before_save :sync_group_window
    before_create :set_priority_score

    # Turbo Stream broadcasting
    after_create_commit -> { Services::ErrorBroadcaster.broadcast_new(self) }
    after_update_commit -> { Services::ErrorBroadcaster.broadcast_update(self) }

    # No cache invalidation here, on purpose. A save is what a CAPTURE does, in
    # the host app's request thread; the stats caches expire by TTL instead, and
    # the commands behind user actions call AnalyticsCacheManager.clear themselves.

    def set_defaults
      self.platform ||= "API"
    end

    def set_tracking_fields
      self.error_hash ||= generate_error_hash
      self.first_seen_at ||= Time.current
      self.last_seen_at ||= Time.current
      self.occurrence_count ||= 1
      set_group_window
    end

    # The immutable bucket that completes an unresolved group's database
    # identity (see 20260915000001). Stamped once, at creation, and never
    # rewritten -- not on increment, not on reopen: the row keeps the identity
    # it was created with for its whole life, which is exactly what makes it
    # usable as an index key.
    #
    # Two captures racing to create the same group are milliseconds apart and
    # therefore share a bucket, so one of them loses on the unique index and
    # takes the existing RecordNotUnique retry path. A capture that arrives
    # after the previous group's 24 h window has rolled over lands in a
    # different bucket and is allowed to open a new group, which is intended
    # behaviour.
    def set_group_window
      return unless respond_to?(:group_window=)
      return if group_window.present?

      self.group_window = computed_group_window
    rescue StandardError
      # A bad occurred_at must never block a capture; a NULL bucket simply
      # falls back to the pre-migration behaviour for this one row.
      nil
    end

    # The bucket is DERIVED from occurred_at, so it must follow it. In
    # production occurred_at is written once, at creation, and never rewritten
    # -- so this is a no-op there and the bucket is immutable in practice.
    # But anything that does move occurred_at (a fixture ageing a row, a
    # backfill, a data repair) would otherwise leave the bucket pointing at the
    # old window, and the row would sit in an index slot that no longer matches
    # its own timestamp: a later capture computing the correct bucket would
    # collide with a row the 24 h lookup had already excluded.
    def sync_group_window
      return unless respond_to?(:group_window=)
      return unless has_attribute?(:occurred_at) && will_save_change_to_attribute?(:occurred_at)

      self.group_window = computed_group_window
    rescue StandardError
      nil
    end

    def computed_group_window
      basis = occurred_at || first_seen_at || Time.current
      basis.utc.strftime("%Y-%m-%d")
    end

    def set_priority_score
      return unless respond_to?(:priority_score=)
      self.priority_score = Services::PriorityScoreCalculator.compute(self)
    end

    # Generate unique hash for error grouping — delegates to ErrorHashGenerator Service
    def generate_error_hash
      Services::ErrorHashGenerator.from_attributes(
        error_type: error_type,
        message: message,
        backtrace: backtrace,
        controller_name: controller_name,
        action_name: action_name,
        application_id: application_id
      )
    end

    # Check if this is a critical error — delegates to SeverityClassifier
    def critical?
      Services::SeverityClassifier.critical?(error_type)
    end

    # Whether the backtrace this row shows was sent by a client through
    # ManualErrorReporter. Its frames describe code that ran on the client, so
    # View Source, git blame and the Markdown formatter read no file for them.
    # nil (a row from before the column, or an app not yet migrated) is server.
    def client_backtrace?
      has_attribute?(:backtrace_source) && backtrace_source == "client"
    end

    # Check if error is recent (< 1 hour)
    def recent?
      occurred_at >= 1.hour.ago
    end

    # Check if error is old unresolved (> 7 days)
    def stale?
      !resolved? && occurred_at < 7.days.ago
    end

    # Get severity level — delegates to SeverityClassifier
    def severity
      Services::SeverityClassifier.classify(error_type)
    end

    # A scope's groups, locked until the transaction ends, in the one order
    # every writer of several groups takes them: by id, which is the one thing
    # about a group that never changes. Two writers that share groups wait in
    # turn; in any other order each can hold what the other waits for, and the
    # database kills one (hardening-1-0-rc2/REQ-110). A caller that will delete
    # them passes true, for the lock a DELETE takes.
    def self.lock_by_id(lock = row_lock)
      reorder(:id).lock(lock)
    end

    # The lock an UPDATE of a group takes. On PostgreSQL FOR UPDATE is stronger:
    # it also refuses the KEY SHARE lock that storing an occurrence, a comment
    # or a cascade pattern takes on its group.
    def self.row_lock
      connection.adapter_name.downcase == "postgresql" ? "FOR NO KEY UPDATE" : true
    end

    # Find existing error by hash or create new one — delegates to Command.
    # A new group is stored under the hash it was looked up by, whatever the
    # attributes hold: the callback gave one without it a hash of its own, and
    # the next capture didn't find it (hardening-1-0-rc2/REQ-174).
    def self.find_or_increment_by_hash(error_hash, attributes = {})
      Commands::FindOrIncrementError.call(error_hash, attributes.merge(error_hash: error_hash))
    end

    # Log an error with context (delegates to Command)
    def self.log_error(exception, context = {})
      Commands::LogError.call(exception, context)
    end

    # nil rather than a wrong user: an integer column casts "3f2a9c1e-..." to 3.
    # nil too for an id the column can't hold: writing it raises
    # ActiveModel::RangeError, which lost the whole capture (hardening-1-0-rc2,
    # REQ-15). `model` names the table whose user_id column decides, since an
    # upgraded host may have widened one and not the other.
    def self.storable_user_id(user_id, model: self)
      type = model.type_for_attribute("user_id")
      return user_id unless type.type == :integer

      id = Integer(user_id.to_s, 10, exception: false)
      id if id && type.serializable?(id)
    end

    # Mark error as resolved (delegates to Command)
    def resolve!(resolution_data = {})
      Commands::ResolveError.call(id, resolution_data)
    end

    # Phase 3: Workflow Integration methods

    # Assignment query
    def assigned?
      assigned_to.present?
    end

    # Snooze query
    def snoozed?
      snoozed_until.present? && snoozed_until >= Time.current
    end

    # Mute query — checks column existence for backward compatibility
    def muted?
      self.class.column_names.include?("muted") && muted == true
    end

    # Mute/unmute convenience methods — delegate to Commands
    def mute!(mute_data = {})
      Commands::MuteError.call(id, **mute_data)
    end

    def unmute!
      Commands::UnmuteError.call(id)
    end

    # Priority methods
    def priority_label
      priority_data = PRIORITY_LEVELS[priority_level]
      return "Unset" unless priority_data

      "#{priority_data[:label]} (#{priority_data[:short_label]})"
    end

    def priority_color
      priority_data = PRIORITY_LEVELS[priority_level]
      return "light" unless priority_data

      priority_data[:color]
    end

    def priority_emoji
      priority_data = PRIORITY_LEVELS[priority_level]
      return "" unless priority_data

      priority_data[:emoji]
    end

    # Class method to get priority options for select dropdowns
    def self.priority_options(include_emoji: false)
      PRIORITY_LEVELS.sort_by { |level, _| -level }.map do |level, data|
        label = if include_emoji
          "#{data[:emoji]} #{data[:label]} (#{data[:short_label]})"
        else
          "#{data[:label]} (#{data[:short_label]})"
        end
        [ label, level ]
      end
    end

    # Status transition methods
    def status_badge_color
      case status
      when "new" then "primary"
      when "in_progress" then "info"
      when "investigating" then "warning"
      when "resolved" then "success"
      when "wont_fix" then "secondary"
      else "light"
      end
    end

    # The five workflow statuses. One list, so that a command can tell
    # "unknown status" from "known, but not reachable from here".
    STATUSES = %w[new in_progress investigating resolved wont_fix].freeze

    def can_transition_to?(new_status)
      return false unless STATUSES.include?(new_status)

      # Define valid status transitions
      valid_transitions = {
        "new" => [ "in_progress", "investigating", "wont_fix" ],
        "in_progress" => [ "investigating", "resolved", "new" ],
        "investigating" => [ "resolved", "in_progress", "wont_fix" ],
        "resolved" => [ "new" ], # Can reopen if error recurs
        "wont_fix" => [ "new" ]  # Can reopen
      }

      valid_transitions[status]&.include?(new_status) || false
    end

    # Find related errors of the same type
    def related_errors(limit: 5, application_id: nil)
      scope = self.class.where(error_type: error_type)
              .where.not(id: id)
      scope = scope.where(application_id: application_id) if application_id.present?
      scope.order(occurred_at: :desc).limit(limit)
    end

    # Extract backtrace frames for similarity comparison
    def backtrace_frames
      return [] if backtrace.blank?

      # Handle different backtrace formats
      lines = if backtrace.is_a?(Array)
        backtrace
      elsif backtrace.is_a?(String)
        # Check if it's a serialized array (starts with "[")
        if backtrace.strip.start_with?("[")
          # Try to parse as JSON array
          begin
            JSON.parse(backtrace)
          rescue JSON::ParserError
            # Fall back to newline split
            backtrace.split("\n")
          end
        else
          backtrace.split("\n")
        end
      else
        []
      end

      lines.first(20).map { |line| Services::BacktraceProcessor.frame_key(line) }.compact.uniq
    end

    # Calculate backtrace signature — delegates to Service
    def calculate_backtrace_signature
      Services::BacktraceProcessor.calculate_signature(backtrace)
    end

    # Find similar errors using fuzzy matching
    # @param threshold [Float] Minimum similarity score (0.0-1.0), default 0.6
    # @param limit [Integer] Maximum results, default 10
    # @return [Array<Hash>] Array of {error: ErrorLog, similarity: Float}
    def similar_errors(threshold: 0.6, limit: 10)
      return [] unless persisted?
      return [] unless RailsErrorDashboard.configuration.enable_similar_errors
      Queries::SimilarErrors.call(id, threshold: threshold, limit: limit)
    end

    # Find errors that occur together in time
    # @param window_minutes [Integer] Time window in minutes (default: 5)
    # @param min_frequency [Integer] Minimum co-occurrence count (default: 2)
    # @param limit [Integer] Maximum results (default: 10)
    # @return [Array<Hash>] Array of {error: ErrorLog, frequency: Integer, avg_delay_seconds: Float}
    def co_occurring_errors(window_minutes: 5, min_frequency: 2, limit: 10)
      return [] unless persisted?
      return [] unless RailsErrorDashboard.configuration.enable_co_occurring_errors
      return [] unless defined?(Queries::CoOccurringErrors)

      Queries::CoOccurringErrors.call(
        error_log_id: id,
        window_minutes: window_minutes,
        min_frequency: min_frequency,
        limit: limit
      )
    end

    # Find cascade patterns (errors this one often follows, and errors that often follow it)
    # @param min_probability [Float] Minimum cascade probability (0.0-1.0), default 0.5
    # @return [Hash] {parents: Array, children: Array} of cascade patterns
    def error_cascades(min_probability: Queries::ErrorCascades::DEFAULT_MIN_PROBABILITY)
      return { parents: [], children: [] } unless persisted?
      return { parents: [], children: [] } unless RailsErrorDashboard.configuration.enable_error_cascades
      return { parents: [], children: [] } unless defined?(Queries::ErrorCascades)

      Queries::ErrorCascades.call(error_id: id, min_probability: min_probability)
    end

    # Get baseline statistics for this error type
    # @return [Hash] {hourly: ErrorBaseline, daily: ErrorBaseline, weekly: ErrorBaseline}
    def baselines
      return {} unless RailsErrorDashboard.configuration.enable_baseline_alerts
      return {} unless defined?(Queries::BaselineStats)

      Queries::BaselineStats.new(error_type, platform).all_baselines
    end

    # Check if this error is anomalous compared to baseline
    # @param sensitivity [Integer] Standard deviations threshold (default: 2)
    # @return [Hash] Anomaly check result
    def baseline_anomaly(sensitivity: 2)
      return { anomaly: false, message: "Feature disabled" } unless RailsErrorDashboard.configuration.enable_baseline_alerts
      return { anomaly: false, message: "No baseline available" } unless defined?(Queries::BaselineStats)

      # Current hour / day / week counted in the baselines' own units — a
      # day's count against an hourly baseline flagged everything.
      Queries::BaselineStats.new(error_type, platform)
                            .check_current_anomaly(sensitivity: sensitivity, application_id: application_id)
    end

    # Detect cyclical occurrence patterns (daily/weekly rhythms)
    # @param days [Integer] Number of days to analyze (default: 30)
    # @return [Hash] Pattern analysis result
    def occurrence_pattern(days: 30)
      return {} unless RailsErrorDashboard.configuration.enable_occurrence_patterns
      return {} unless defined?(Services::PatternDetector)

      Services::PatternDetector.analyze_cyclical_pattern(
        timestamps: pattern_timestamps(days: days),
        days: days
      )
    end

    # Detect error bursts (many errors in short time)
    # @param days [Integer] Number of days to analyze (default: 7)
    # @return [Array<Hash>] Array of burst metadata
    def error_bursts(days: 7)
      return [] unless RailsErrorDashboard.configuration.enable_occurrence_patterns
      return [] unless defined?(Services::PatternDetector)

      Services::PatternDetector.detect_bursts(timestamps: pattern_timestamps(days: days))
    end

    # The most recent occurrence timestamps a Pattern Insights sample reads.
    # A grouped row holds one occurred_at for hundreds of events, so the
    # pattern used to be computed from one timestamp per error: the per-event
    # rows are what a daily or weekly rhythm is visible in. Capped so an error
    # with a million occurrences does not load a million Time objects to
    # bucket them by hour; the newest PATTERN_SAMPLE_LIMIT are enough for a
    # distribution and for the bursts of the last week.
    PATTERN_SAMPLE_LIMIT = 10_000

    def pattern_timestamps(days:)
      since = days.days.ago
      grouped = self.class.where(error_type: error_type, platform: platform)

      if occurrence_rows_available?
        timestamps = ErrorOccurrence.where(error_log_id: grouped.select(:id))
                                    .where("occurred_at >= ?", since)
                                    .order(occurred_at: :desc)
                                    .limit(PATTERN_SAMPLE_LIMIT)
                                    .pluck(:occurred_at)
                                    .reverse
        return timestamps if timestamps.any?
      end

      # No per-event rows: an install from before the occurrences table, or
      # rows captured while a storm was being shed. The grouped rows are the
      # only timestamps there are.
      grouped.where("occurred_at >= ?", since).order(:occurred_at).pluck(:occurred_at)
    end

    def occurrence_rows_available?
      defined?(ErrorOccurrence) && ErrorOccurrence.table_exists?
    rescue StandardError
      false
    end

    # The e-mail of the host's user for this error, or nil: no user model, no
    # such user, a model without an e-mail. Never raises. The host's model is
    # the host's code, and this is read while an alert is built and while the
    # error page is drawn (hardening-1-0-rc2/REQ-104).
    # @return [String, nil]
    def user_email
      host_user = user
      host_user.email.presence if host_user.respond_to?(:email)
    rescue StandardError
      nil
    end
  end
end
