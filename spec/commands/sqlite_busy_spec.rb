# frozen_string_literal: true

require "rails_helper"
require "support/lock_race"
require "sqlite3"

# hardening-1-0-rc2/REQ-130, T126. Before Rails 8, a transaction on SQLite
# begins without the write lock. One that reads and then writes is refused at
# once, whatever the timeout, when another connection wrote in between or is
# writing: it can't wait, because what it read is out of date. One that begins
# with a write waits inside SQLite, and no other Ruby thread runs meanwhile, the
# one it waits for included. In separate processes on Rails 7.2 that lost 1,667
# of 2,400 captures. Rails 8 begins with the lock and waits in Ruby, so there
# the same examples show the two writers waiting for each other.
RSpec.describe "RED's writers on SQLite, beside another writer" do
  # Other databases lock rows.
  sqlite = ActiveRecord::Base.connection_db_config.adapter.match?(/sqlite/)
  refused_by_sqlite = sqlite && ActiveRecord.version < Gem::Version.new("8.0")

  let(:logs) { RailsErrorDashboard::ErrorLog }
  let(:occurrences) { RailsErrorDashboard::ErrorOccurrence }
  let(:patterns) { RailsErrorDashboard::CascadePattern }
  let(:grouping) { RailsErrorDashboard::Commands::FindOrIncrementError }

  before do
    RailsErrorDashboard.reset_configuration!
    RailsErrorDashboard.configuration.async_logging = false
    RailsErrorDashboard.configuration.enable_storm_protection = false
    allow(RailsErrorDashboard::Services::ErrorBroadcaster).to receive(:available?).and_return(false)
  end

  after { RailsErrorDashboard.reset_configuration! }

  def capture(name = "order", worker: false)
    error = ArgumentError.new("busy").tap { |e| e.set_backtrace([ "#{Rails.root}/app/models/#{name}.rb:3:in 'load'" ]) }
    RailsErrorDashboard::Commands::LogError.new(error, {}, worker: worker).call
  end

  def store(parent, child)
    known = patterns.where(parent_error_id: parent.id, child_error_id: child.id).pick(:counted_until)
    RailsErrorDashboard::Commands::UpsertCascadePattern.call(
      [ { parent_error_id: parent.id, child_error_id: child.id, parent_occurrences: 4, frequency: 3,
          total_delay_seconds: 3.0, counted_from: known } ], counted_until: Time.current
    )
  end

  # SQLite's refusal, as Active Record hands it over.
  def refuse
    raise SQLite3::BusyException, "database is locked"
  rescue SQLite3::BusyException
    raise ActiveRecord::StatementInvalid, "SQLite3::BusyException: database is locked"
  end

  describe "on two connections", :non_transactional, if: sqlite do
    self.use_transactional_tests = false

    let!(:parent) { capture("parent") }
    let!(:child) { capture("child") }

    # Runs `work` on its own connection and, once it has read the groups, runs
    # `other` on another. On Rails 8 `other` waits for `work`, so that one goes
    # on after a moment either way.
    def with_a_write_after_the_read(work, other)
      read = Queue.new
      go = Queue.new
      worker = nil
      subscription = ActiveSupport::Notifications.subscribe("sql.active_record") do |*, payload|
        next if Thread.current != worker || worker[:paused]
        next unless payload[:sql].match?(/\ASELECT.*FROM "#{logs.table_name}"/m)

        worker[:paused] = true
        read << true
        go.pop(timeout: LockRace::WAIT)
      end
      worker = LockRace.connected { Thread.pass until worker; work.call }
      read.pop(timeout: LockRace::WAIT) || raise("the first writer never read the groups")
      beside = LockRace.connected(&other)
      beside.join(0.3)
      go << true
      [ worker, beside ].map { |thread| LockRace.finish(thread) }
    ensure
      ActiveSupport::Notifications.unsubscribe(subscription) if subscription
      [ worker, beside ].compact.each(&:kill).each(&:join)
    end

    it "stores the chunk when a capture was counted after it read its groups (hardening-1-0-rc2/REQ-130)" do
      stored, captured = with_a_write_after_the_read(-> { store(parent, child) }, -> { capture("parent") })

      expect(stored).to include(created: 1)
      expect(captured).to be_a(logs)
      expect(patterns.pluck(:parent_error_id, :child_error_id, :frequency)).to eq([ [ parent.id, child.id, 3 ] ])
      expect(logs.order(:id).pluck(:occurrence_count)).to eq([ 2, 1 ])
      expect(occurrences.count).to eq(3)
    end

    it "counts the capture when a chunk was stored after it read its group (hardening-1-0-rc2/REQ-130)" do
      captured, stored = with_a_write_after_the_read(-> { capture("parent") }, -> { store(parent, child) })

      expect(captured).to be_a(logs)
      expect(stored).to include(created: 1)
      expect(logs.order(:id).pluck(:occurrence_count)).to eq([ 2, 1 ])
      expect(occurrences.count).to eq(3)
    end

    it "counts both of two captures of one error (hardening-1-0-rc2/REQ-130)" do
      captured = with_a_write_after_the_read(-> { capture("parent") }, -> { capture("parent") })

      expect(captured).to all(be_a(logs))
      expect(logs.order(:id).pluck(:occurrence_count)).to eq([ 3, 1 ])
      expect(occurrences.count).to eq(4)
    end

    # Every writer of RED's, by what it does while something else is writing. The
    # other writer needs Ruby to finish, so a wait that kept other threads from
    # running would last the whole timeout, 5 s, and end in a refusal.
    commands = RailsErrorDashboard::Commands
    job = RailsErrorDashboard::RetentionCleanupJob
    {
      "a capture" => -> { capture("parent") },
      "a new error's capture" => -> { capture("another") },
      "a cascade chunk" => -> { store(parent, child)[:created] == 1 },
      "a retention delete" => -> { job.delete_with_dependents(logs.where(id: parent.id)) == 1 },
      "occurrence retention" => -> { job.delete_old_occurrences(1.minute.from_now) == 2 },
      "a job's plain deletes" => -> { job.delete_batch(occurrences.where(error_log_id: parent.id)) == 1 },
      "a delete of cascade patterns" => -> { commands::DeleteCascadePatterns.call(patterns.all) == 1 },
      "a storm flush" => -> { flush["reconciled"] == 2 },
      "the resolved_at backfill" => -> { commands::BackfillResolvedAt.call == { updated: 1 } },
      "the environment backfill" => -> { commands::BackfillEnvironments.call[:updated] == 1 },
      "the encoding repair" => -> { commands::ScrubInvalidEncoding.call[:repaired] == 1 },
      "a new application" => -> { commands::FindOrCreateApplication.call("another") },
      "a baseline" => -> { baseline },
      "a rack attack flush" => -> { commands::FlushRackAttackEvents.call(counts: { %w[r throttle d /p GET ua].join(RailsErrorDashboard::Services::RackAttackTracker::KEY_SEPARATOR) => 2 }) && RailsErrorDashboard::RackAttackEvent.sum(:event_count) == 2 },
      "a swallowed exception flush" => -> { commands::FlushSwallowedExceptions.call(raise_counts: { "E|a.rb:1" => 2 }, rescue_counts: {}) && RailsErrorDashboard::SwallowedException.sum(:raise_count) == 2 },
      "a missing translation flush" => -> { commands::FlushMissingTranslations.call(counts: { "en\x1Fa.b" => [ 2, nil ] }) && RailsErrorDashboard::MissingTranslation.sum(:miss_count) == 2 },
      "a notification's claim" => -> { RailsErrorDashboard::Services::NotificationThrottler.claim!(parent) },
      "a mute" => -> { commands::MuteError.call(parent.id, reason: "noisy").comments.count == 1 },
      "an unmute" => -> { commands::UnmuteError.call(parent.id) },
      "a resolve" => -> { commands::ResolveError.call(parent.id) },
      "an assignment" => -> { commands::AssignError.call(parent.id, assigned_to: "ann")[:success] },
      "an unassignment" => -> { commands::UnassignError.call(parent.id) },
      "a status change" => -> { commands::UpdateErrorStatus.call(parent.id, status: "in_progress", comment: "on it")[:success] },
      "a priority change" => -> { commands::UpdateErrorPriority.call(parent.id, priority_level: 2)[:success] },
      "a snooze" => -> { commands::SnoozeError.call(parent.id, hours: 1, reason: "later")[:success] },
      "an unsnooze" => -> { commands::UnsnoozeError.call(parent.id) },
      "a comment" => -> { commands::AddErrorComment.call(parent.id, author_name: "ann", body: "seen").comments.count == 1 },
      "an issue's link" => -> { commands::LinkExistingIssue.call(parent.id, issue_url: "https://github.com/a/b/issues/1")[:success] },
      "a batch mute" => -> { commands::BatchMuteErrors.call([ parent.id, child.id ], reason: "noisy")[:success] },
      "a batch unmute" => -> { commands::BatchUnmuteErrors.call([ parent.id, child.id ])[:success] },
      "a batch resolve" => -> { commands::BatchResolveErrors.call([ parent.id, child.id ])[:success] },
      "a batch delete" => -> { commands::BatchDeleteErrors.call([ parent.id, child.id ])[:success] }
    }.each do |name, work|
      it "has #{name} wait for a write that is still open, and lets Ruby run (hardening-1-0-rc2/REQ-130)" do
        prepare(name)
        holding = Queue.new
        writer = LockRace.connected do
          applications = RailsErrorDashboard::Application
          applications.transaction do
            applications.where(id: parent.application_id).update_all(description: "being")
            holding << true
            sleep 0.03
            applications.where(id: parent.application_id).update_all(description: "written")
          end
        end
        holding.pop(timeout: LockRace::WAIT)

        started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        result = LockRace.finish(LockRace.connected { instance_exec(&work) })
        took = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started
        LockRace.finish(writer)

        expect(result).to be_truthy
        expect(took).to be < 2
        expect(parent.application.reload.description).to eq("written")
      ensure
        # Ended before the rows are cleaned up, if the work above failed.
        writer&.join(LockRace::WAIT)
      end
    end

    # What a writer above finds to do.
    def prepare(name)
      case name
      when "a notification's claim" then parent.update_columns(last_notified_at: nil)
      when "a delete of cascade patterns" then store(parent, child)
      when "the resolved_at backfill" then child.update_columns(resolved: true, status: "resolved", resolved_at: nil)
      when "the environment backfill" then child.update_columns(environment: nil, environment_info: { rails_env: "qa" }.to_json)
      when "the encoding repair" then child.update_columns(message: "bad \xFF".dup.force_encoding("UTF-8"))
      end
    end

    def flush
      now = Time.current.iso8601
      RailsErrorDashboard::Commands::FlushStormCounts.call(batch_id: "b1", episode: { "started_at" => now }, entries: [
        { "error_class" => "StormError", "message" => "m", "first_app_frame" => "app/x.rb:1:in 'y'", "count" => 2,
          "first_seen_at" => now, "last_seen_at" => now }
      ]).with_indifferent_access
    end

    def baseline
      RailsErrorDashboard::Commands::UpsertBaseline.call(
        error_type: "E", platform: "Web", baseline_type: "hourly", period_start: 1.hour.ago, period_end: Time.current,
        stats: { mean: 1, std_dev: 1, percentile_95: 1, percentile_99: 1 }, count: 1, sample_size: 1
      )
    end
  end

  # Rails 8 has waited for the host's own timeout before it refuses, so there
  # RED tries nothing again (spec/models/rails_error_dashboard/write_transaction_spec.rb).
  if refused_by_sqlite
    # Refused after the group is written and before its transaction commits.
    # Returns how often the write was tried.
    def refuse_captures(times)
      tries = []
      allow_any_instance_of(grouping).to receive(:move_to_current_hash).and_wrap_original do |original, error|
        original.call(error).tap do
          tries << true
          refuse if tries.size <= times
        end
      end
      tries
    end

    it "counts a capture once, however often it was refused (hardening-1-0-rc2/REQ-130)" do
      tries = refuse_captures(3)

      expect(capture).to be_a(logs)
      expect(tries.size).to eq(4)
      expect([ logs.pluck(:occurrence_count), occurrences.count ]).to eq([ [ 1 ], 1 ])
    end

    it "gives a capture up after a tenth of a second, without raising into the host (hardening-1-0-rc2/REQ-130)" do
      refuse_captures(Float::INFINITY)
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)

      expect(capture).to be_nil
      expect(Process.clock_gettime(Process::CLOCK_MONOTONIC) - started).to be_between(0.1, 1)
      expect([ logs.count, occurrences.count ]).to eq([ 0, 0 ])
    end

    it "leaves a capture job that ran out of time to the job's own retry (hardening-1-0-rc2/REQ-130)" do
      stub_const("RailsErrorDashboard::ErrorLogsRecord::WRITE_WAIT", 0.3)
      refuse_captures(Float::INFINITY)
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)

      expect { capture(worker: true) }.to raise_error(ActiveRecord::StatementInvalid, /locked/)
      expect(Process.clock_gettime(Process::CLOCK_MONOTONIC) - started).to be_between(0.3, 1)
    end

    # One limit for all a capture writes, not one for each write.
    it "waits a tenth of a second for all of a capture's writes together (hardening-1-0-rc2/REQ-130)" do
      capture
      refuse_captures(20)
      allow_any_instance_of(occurrences).to receive(:save).and_wrap_original { refuse }
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)

      capture
      expect(Process.clock_gettime(Process::CLOCK_MONOTONIC) - started).to be_between(0.1, 0.18)
    end

    it "waits as long as capture_connection_timeout says, with isolate_capture_writes off too (hardening-1-0-rc2/REQ-130)" do
      RailsErrorDashboard.configuration.isolate_capture_writes = false
      RailsErrorDashboard.configuration.capture_connection_timeout = 0.3
      refuse_captures(Float::INFINITY)
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)

      expect(capture).to be_nil
      expect(Process.clock_gettime(Process::CLOCK_MONOTONIC) - started).to be_between(0.3, 1)
    end

    # A counter flush on the host's own thread waits no longer than a capture.
    it "gives a missing translation flush at a request's end a tenth of a second (hardening-1-0-rc2/REQ-130)" do
      tracker = RailsErrorDashboard::Services::MissingTranslationTracker
      Thread.current.thread_variable_set(tracker::COUNTS_THREAD_KEY, { "en\x1Fa.b" => [ 1, nil ], "en\x1Fa.c" => [ 1, nil ] })
      allow(RailsErrorDashboard::MissingTranslation).to receive(:create!) { refuse }
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)

      tracker.flush!
      expect(Process.clock_gettime(Process::CLOCK_MONOTONIC) - started).to be_between(0.1, 0.18)
    end

    # Its counts start again with it, and only a chunk given up is reported.
    it "counts a storm flush once, however often it was refused, and reports nothing (hardening-1-0-rc2/REQ-130)" do
      tries = 0
      allow_any_instance_of(RailsErrorDashboard::Commands::FlushStormCounts).to receive(:write_event_buckets).and_wrap_original do |original|
        original.call.tap { refuse if (tries += 1) < 4 }
      end
      allow(RailsErrorDashboard::Services::CaptureFailureLog).to receive(:report)

      result = RailsErrorDashboard::Commands::FlushStormCounts.call(entries: [
        { "error_class" => "StormError", "message" => "m", "count" => 2 }
      ])

      expect(tries).to eq(4)
      expect(result).to include(success: true, reconciled: 2)
      expect(logs.pluck(:occurrence_count)).to eq([ 2 ])
      expect(RailsErrorDashboard::EventCount.sum(:count)).to eq(2)
      expect(RailsErrorDashboard::Services::CaptureFailureLog).not_to have_received(:report)
    end

    # What the host's transaction read is out of date, and only the host can
    # begin it again.
    it "doesn't try a capture again inside a host's open transaction (hardening-1-0-rc2/REQ-130)" do
      RailsErrorDashboard.configuration.isolate_capture_writes = false
      tries = refuse_captures(1)

      expect(logs.transaction { capture }).to be_nil
      expect(tries.size).to eq(1)
    end

    it "doesn't count a capture again when a callback after the write is refused (hardening-1-0-rc2/REQ-130)" do
      capture
      refusals = 0
      allow(RailsErrorDashboard::Services::ErrorBroadcaster).to receive(:broadcast_update) do
        refusals += 1
        refuse
      end

      expect(capture).to be_nil
      expect(refusals).to eq(1)
      expect(logs.pluck(:occurrence_count)).to eq([ 2 ])
    end

    describe "a chunk" do
      let(:parent) { capture("parent") }
      let(:child) { capture("child") }

      # Refused once its pattern is written.
      def refuse_chunks(times)
        tries = []
        allow(patterns).to receive(:upsert_all).and_wrap_original do |original, *args, **options|
          original.call(*args, **options).tap do
            tries << true
            refuse if tries.size <= times
          end
        end
        tries
      end

      it "is stored once, however often it was refused (hardening-1-0-rc2/REQ-130)" do
        store(parent, child)
        tries = refuse_chunks(3)

        expect(store(parent, child)).to include(created: 0, updated: 1)
        expect(tries.size).to eq(4)
        expect(patterns.pluck(:frequency)).to eq([ 6 ])
      end

      it "isn't tried again inside a caller's open transaction (hardening-1-0-rc2/REQ-130)" do
        parent && child
        tries = refuse_chunks(1)

        expect { patterns.transaction { store(parent, child) } }.to raise_error(ActiveRecord::StatementInvalid, /locked/)
        expect(tries.size).to eq(1)
      end

      it "raises once its time is up (hardening-1-0-rc2/REQ-130)" do
        stub_const("RailsErrorDashboard::ErrorLogsRecord::WRITE_WAIT", 0.05)
        parent && child
        tries = refuse_chunks(Float::INFINITY)

        expect { store(parent, child) }.to raise_error(ActiveRecord::StatementInvalid, /locked/)
        expect(tries.size).to be > 1
        expect(patterns.count).to eq(0)
      end
    end
  end
end
