# frozen_string_literal: true

require "rails_helper"
require "rake"

# Opt-in occurrence retention: the retention job deletes a live group's old
# occurrences and their contexts, in batches, and keeps the group's counts and
# the dashboard's window counts as they were.
RSpec.describe "Occurrence retention" do
  let(:config) { RailsErrorDashboard.configuration }
  let(:job) { RailsErrorDashboard::RetentionCleanupJob }
  let(:occurrences) { RailsErrorDashboard::ErrorOccurrence }
  let(:contexts) { RailsErrorDashboard::ErrorOccurrenceContext }
  let(:volume) { RailsErrorDashboard::Queries::EventVolume }

  before do
    config.async_logging = false
    config.retention_days = 90
  end

  after { RailsErrorDashboard.reset_configuration! }

  # A group last seen ages.min days ago, with one occurrence and one stored
  # context at each age in days.
  def live_group(ages:, first_seen: nil)
    first = first_seen || ages.max.days.ago
    error = create(:error_log, occurred_at: first, first_seen_at: first, last_seen_at: ages.min.days.ago,
                               occurrence_count: ages.size)
    ages.each do |age|
      occurrence = occurrences.create!(error_log: error, occurred_at: age.days.ago)
      contexts.create!(error_occurrence: occurrence, error_log: error, system_health: "{}", created_at: age.days.ago)
    end
    error
  end

  def ages_of(error)
    occurrences.where(error_log_id: error.id).pluck(:occurred_at).map { |at| ((Time.current - at) / 1.day).round }.sort
  end

  def deletes_from(table)
    statements = []
    callback = lambda do |*, payload|
      statements << payload[:sql] if payload[:sql].match?(/\ADELETE FROM [`"]?#{table}[`"]? /i)
    end
    ActiveSupport::Notifications.subscribed(callback, "sql.active_record") { yield }
    statements
  end

  describe "with occurrence_retention_days set" do
    before { config.occurrence_retention_days = 30 }

    it "deletes a live group's occurrences older than that, with their contexts, and keeps the rest (hardening-1-0-rc2/REQ-23)" do
      error = live_group(ages: [ 31, 29, 1 ])
      old = occurrences.find_by!(error_log_id: error.id, occurred_at: ..30.days.ago)

      job.new.perform

      expect(ages_of(error)).to eq([ 1, 29 ])
      expect(contexts.where(error_occurrence_id: old.id)).to be_empty
      expect(contexts.where(error_log_id: error.id).count).to eq(2)
      expect(RailsErrorDashboard::ErrorLog.exists?(error.id)).to be true
    end

    it "deletes them 1,000 at a time (hardening-1-0-rc2/REQ-23)" do
      error = live_group(ages: [ 1 ])
      now = Time.current
      occurrences.insert_all(Array.new(1_001) { { error_log_id: error.id, occurred_at: 40.days.ago, created_at: now, updated_at: now } })

      statements = deletes_from(occurrences.table_name) { job.new.perform }

      expect(statements.size).to eq(2)
      expect(ages_of(error)).to eq([ 1 ])
    end

    it "deletes them when retention_days is nil too (hardening-1-0-rc2/REQ-23)" do
      config.retention_days = nil
      error = live_group(ages: [ 400, 31, 1 ])

      job.new.perform

      expect(ages_of(error)).to eq([ 1 ])
    end

    it "leaves the group's occurrence_count, first_seen_at and last_seen_at as they were (hardening-1-0-rc2/REQ-25)" do
      error = live_group(ages: [ 60, 45, 31, 2 ])
      before = error.reload.attributes.slice("occurrence_count", "first_seen_at", "last_seen_at")

      job.new.perform

      expect(ages_of(error)).to eq([ 2 ])
      expect(error.reload.attributes.slice("occurrence_count", "first_seen_at", "last_seen_at")).to eq(before)
    end

    it "keeps every day count and window count the dashboard shows (hardening-1-0-rc2/REQ-64)" do
      config.occurrence_retention_days = 7
      # The two shapes the deletion broke: first seen before the 30-day window,
      # and first seen inside it.
      born_before = live_group(ages: [ 45, 20, 10, 2 ], first_seen: 60.days.ago)
      born_inside = live_group(ages: [ 20, 10, 2 ])
      groups = [ born_before, born_inside ].map { |error| RailsErrorDashboard::ErrorLog.where(id: error.id) }
      # The Overview's month, from a 15-minute edge, and Analytics' widest.
      month = RailsErrorDashboard::EventCount.bucket_for(30.days.ago)
      counts = lambda do
        groups.map do |scope|
          [ volume.in_window(scope, month), volume.by_day(scope, month), volume.in_window(scope, 365.days.ago),
            volume.by_day(scope, 365.days.ago) ]
        end
      end
      before = counts.call

      job.new.perform

      expect(ages_of(born_before)).to eq([ 2 ])
      expect(ages_of(born_inside)).to eq([ 2 ])
      expect(counts.call).to eq(before)
    end

    # The batch's buckets are written, then the write is reported as one that
    # can't be. Answers with the number of bucket rows it left for the
    # rollback to undo, one entry for each batch.
    def fail_after_writing_buckets
      left_to_undo = []
      allow(RailsErrorDashboard::EventCount).to receive(:accumulate_all).and_wrap_original do |original, *args|
        expect(original.call(*args)).to eq(:written)
        left_to_undo << RailsErrorDashboard::EventCount.count
        :unavailable
      end
      allow(RailsErrorDashboard::Logger).to receive(:error)
      left_to_undo
    end

    it "deletes nothing of a batch whose event buckets can't be written (hardening-1-0-rc2/REQ-64)" do
      first = live_group(ages: [ 40, 1 ])
      second = live_group(ages: [ 50, 1 ])
      left_to_undo = fail_after_writing_buckets

      expect { job.new.perform }.not_to raise_error

      expect(left_to_undo).to eq([ 2 ])
      expect(ages_of(first)).to eq([ 1, 40 ])
      expect(ages_of(second)).to eq([ 1, 50 ])
      expect(contexts.where(error_log_id: [ first.id, second.id ]).count).to eq(4)
      # The buckets were written in the batch's transaction, and rolled back with it.
      expect(RailsErrorDashboard::EventCount.where(error_log_id: [ first.id, second.id ])).to be_empty
      expect(RailsErrorDashboard::Logger).to have_received(:error).with(/Occurrence retention/)
    end

    # perform_now from inside the host's own transaction: a plain inner
    # transaction would join it, and the batch's rollback would undo nothing.
    it "rolls a batch's bucket back inside a caller's transaction too (hardening-1-0-rc2/REQ-64)" do
      first = live_group(ages: [ 40, 1 ])
      second = live_group(ages: [ 50, 1 ])
      left_to_undo = fail_after_writing_buckets

      RailsErrorDashboard::ErrorLogsRecord.transaction { job.new.perform }

      expect(left_to_undo).to eq([ 2 ])
      expect(ages_of(first)).to eq([ 1, 40 ])
      expect(ages_of(second)).to eq([ 1, 50 ])
      expect(RailsErrorDashboard::EventCount.where(error_log_id: [ first.id, second.id ])).to be_empty
    end

    # The database itself refuses the batch's bucket statement, inside the
    # caller's transaction. On PostgreSQL a failed statement aborts the
    # transaction it ran in, so the reads below also show the batch had a
    # savepoint of its own.
    it "raises when the store fails a batch's bucket write, and undoes that batch only (hardening-1-0-rc2/REQ-119)" do
      error = live_group(ages: [ 50, 40, 1 ])
      kept = RailsErrorDashboard::EventCount.create!(error_log_id: error.id, count: 7,
                                                     bucket_at: RailsErrorDashboard::EventCount.bucket_for(40.days.ago))
      refused = 0
      # The statement every adapter sends, with a count its NOT NULL refuses.
      allow(RailsErrorDashboard::EventCount).to receive(:write_rows).and_wrap_original do |original, rows|
        original.call(rows.map { |row| row.merge(count: nil) })
      rescue ActiveRecord::StatementInvalid
        refused += 1
        raise
      end

      RailsErrorDashboard::ErrorLogsRecord.transaction do
        expect { job.delete_old_occurrences(30.days.ago) }.to raise_error(ActiveRecord::StatementInvalid)

        expect(ages_of(error)).to eq([ 1, 40, 50 ])
        expect(contexts.where(error_log_id: error.id).count).to eq(3)
        expect(RailsErrorDashboard::EventCount.where(error_log_id: error.id).pluck(:id, :count)).to eq([ [ kept.id, 7 ] ])
      end
      expect(refused).to eq(1)
    end

    # MySQL 8.0.20 and later answer VALUES() in an upsert with a deprecation
    # warning, and a host can have Rails raise on those: retention stopped at
    # its first batch there, on every run.
    it "deletes a batch and writes its buckets in a host that raises on database warnings (hardening-1-0-rc2/REQ-119)" do
      error = live_group(ages: [ 50, 40, 1 ])
      RailsErrorDashboard::EventCount.create!(error_log_id: error.id, count: 7,
                                              bucket_at: RailsErrorDashboard::EventCount.bucket_for(40.days.ago))
      previous = ActiveRecord.db_warnings_action

      begin
        ActiveRecord.db_warnings_action = :raise
        expect(job.delete_old_occurrences(30.days.ago)).to eq(2)
      ensure
        # The writer refuses the nil a host that set nothing reads back.
        ActiveRecord.db_warnings_action = previous || :ignore
      end

      expect(ages_of(error)).to eq([ 1 ])
      expect(RailsErrorDashboard::EventCount.where(error_log_id: error.id).order(:bucket_at).pluck(:count)).to eq([ 1, 8 ])
    end

    it "adds a batch's events to buckets that already hold a storm's counts, and keeps every window's total (hardening-1-0-rc2/REQ-119, REQ-64)" do
      buckets = RailsErrorDashboard::EventCount
      edge = buckets.bucket_for(40.days.ago)
      stormy = live_group(ages: [ 60, 1 ])
      quiet = live_group(ages: [ 60, 1 ])
      # Three events in one bucket, one in the next, for each group; the storm
      # flushes had already counted 5 in the first group's first bucket.
      [ stormy, quiet ].each do |error|
        [ 0, 1, 899, 900 ].each { |seconds| occurrences.create!(error_log: error, occurred_at: edge + seconds) }
        error.update!(occurrence_count: 6)
      end
      stormy.update!(occurrence_count: 11)
      buckets.accumulate(error_log_id: stormy.id, bucket_at: edge, count: 5)
      stored = buckets.find_by!(error_log_id: stormy.id)
      stored.update_columns(created_at: 40.days.ago, updated_at: 40.days.ago)
      groups = [ stormy, quiet ].map { |error| RailsErrorDashboard::ErrorLog.where(id: error.id) }
      counts = lambda do
        groups.map do |scope|
          [ edge, edge + 900, 365.days.ago ].map { |from| [ volume.in_window(scope, from), volume.by_day(scope, from) ] }
        end
      end
      before = counts.call

      expect(job.delete_old_occurrences(30.days.ago)).to eq(10)

      expect(buckets.where(error_log_id: stormy.id, bucket_at: edge..).order(:bucket_at).pluck(:bucket_at, :count))
        .to eq([ [ edge, 8 ], [ edge + 900, 1 ] ])
      expect(buckets.where(error_log_id: quiet.id, bucket_at: edge..).order(:bucket_at).pluck(:bucket_at, :count))
        .to eq([ [ edge, 3 ], [ edge + 900, 1 ] ])
      expect(counts.call).to eq(before)
      # The row is the one the flush made, touched now.
      expect(stored.reload.created_at).to be_within(1.minute).of(40.days.ago)
      expect(stored.updated_at).to be_within(1.minute).of(Time.current)
      expect(buckets.where(error_log_id: quiet.id).pluck(:created_at, :updated_at).flatten)
        .to all(be_within(1.minute).of(Time.current))
    end

    it "still expires old groups when the occurrence pass fails (hardening-1-0-rc2/REQ-23)" do
      expired = create(:error_log, occurred_at: 100.days.ago, last_seen_at: 100.days.ago)
      allow(job).to receive(:delete_old_occurrences).and_raise(ActiveRecord::StatementInvalid, "boom")
      allow(RailsErrorDashboard::Logger).to receive(:error)

      expect(job.new.perform).to eq(1)

      expect(RailsErrorDashboard::ErrorLog.exists?(expired.id)).to be false
      expect(RailsErrorDashboard::Logger).to have_received(:error).with(/Occurrence retention failed: ActiveRecord::StatementInvalid/)
    end

    # Occurrences are deleted 1,000 at a time, so those before a failure are gone.
    describe "when it fails part way" do
      let(:cache) { RailsErrorDashboard::Services::AnalyticsCacheManager }
      let(:error) { create(:error_log, occurred_at: 60.days.ago, last_seen_at: 1.day.ago) }

      before do
        occurrences.insert_all(Array.new(1_500) { { error_log_id: error.id, occurred_at: 40.days.ago, created_at: 40.days.ago } })
        allow(cache).to receive(:clear)
        allow(RailsErrorDashboard::Logger).to receive(:error)
      end

      # The buckets of the nth 1,000 occurrences can't be written.
      def fail_at(nth)
        writes = 0
        allow(RailsErrorDashboard::EventCount).to receive(:accumulate_all).and_wrap_original do |original, events|
          raise ActiveRecord::ConnectionFailed, "gone away" if (writes += 1) == nth

          original.call(events)
        end
      end

      it "reports the occurrences that went, and clears the cache (hardening-1-0-rc2/REQ-158)" do
        fail_at(2)
        run = job.new

        expect(run.perform).to eq(0)

        expect(run.occurrences_deleted).to eq(1_000)
        expect(occurrences.where(error_log_id: error.id).count).to eq(500)
        expect(cache).to have_received(:clear).once
        expect(RailsErrorDashboard::Logger).to have_received(:error).with(/\AOccurrence retention failed: .*gone away/)
      end

      it "reports 0 and leaves the cache when none went (hardening-1-0-rc2/REQ-158)" do
        fail_at(1)
        run = job.new
        run.perform

        expect(run.occurrences_deleted).to eq(0)
        expect(occurrences.where(error_log_id: error.id).count).to eq(1_500)
        expect(cache).not_to have_received(:clear)
      end
    end

    it "still deletes old occurrences when group expiry fails (hardening-1-0-rc2/REQ-23)" do
      error = live_group(ages: [ 31, 1 ])
      allow(job).to receive(:expired_scope).and_raise(ActiveRecord::StatementInvalid, "boom")
      allow(RailsErrorDashboard::Logger).to receive(:error)

      expect(job.new.perform).to eq(0)

      expect(ages_of(error)).to eq([ 1 ])
    end
  end

  describe "with occurrence_retention_days nil, the default" do
    it "deletes no occurrence or context of a live group (hardening-1-0-rc2/REQ-24)" do
      expect(config.occurrence_retention_days).to be_nil
      error = live_group(ages: [ 400, 89, 31, 1 ])

      job.new.perform

      expect(ages_of(error)).to eq([ 1, 31, 89, 400 ])
      expect(contexts.where(error_log_id: error.id).count).to eq(4)
    end
  end

  describe "rails_error_dashboard:retention_cleanup" do
    before(:all) do
      Rails.application.load_tasks unless Rake::Task.task_defined?("rails_error_dashboard:retention_cleanup")
    end

    def run_task(answer)
      task = Rake::Task["rails_error_dashboard:retention_cleanup"]
      task.reenable
      allow($stdin).to receive(:gets).and_return(answer)
      original = $stdout
      $stdout = StringIO.new
      task.invoke
      $stdout.string
    ensure
      $stdout = original
    end

    it "previews the occurrences it will delete, not counting an expiring error's (hardening-1-0-rc2/REQ-23)" do
      config.occurrence_retention_days = 30
      error = live_group(ages: [ 45, 31, 1 ])
      expired = live_group(ages: [ 120, 100 ])

      output = run_task("n\n")

      expect(output).to include("Errors to delete: 1", "Occurrences to delete: 2", "Cleanup cancelled")
      expect(ages_of(error)).to eq([ 1, 31, 45 ])
      expect(RailsErrorDashboard::ErrorLog.exists?(expired.id)).to be true
    end

    it "runs with only occurrence_retention_days set (hardening-1-0-rc2/REQ-23)" do
      config.retention_days = nil
      config.occurrence_retention_days = 30
      error = live_group(ages: [ 45, 31, 1 ])

      output = run_task("y\n")

      expect(output).to include("Occurrences to delete: 2", "Deleted: 2 occurrences")
      expect(output).not_to include("retention_days is not configured")
      expect(ages_of(error)).to eq([ 1 ])
    end
  end
end
