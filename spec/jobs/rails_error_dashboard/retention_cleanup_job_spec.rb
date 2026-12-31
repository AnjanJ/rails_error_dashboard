# frozen_string_literal: true

require "rails_helper"

RSpec.describe RailsErrorDashboard::RetentionCleanupJob, type: :job do
  before do
    RailsErrorDashboard.configure do |config|
      config.async_logging = false
    end
  end

  after do
    RailsErrorDashboard.reset_configuration!
  end

  describe "#perform" do
    context "when retention_days is nil (disabled)" do
      before do
        RailsErrorDashboard.configuration.retention_days = nil
      end

      it "does not delete any errors" do
        old_error = create(:error_log, occurred_at: 1.year.ago)
        described_class.new.perform
        expect(RailsErrorDashboard::ErrorLog.exists?(old_error.id)).to be true
      end

      it "returns 0" do
        create(:error_log, occurred_at: 1.year.ago)
        expect(described_class.new.perform).to eq(0)
      end
    end

    context "with default retention_days (90)" do
      it "deletes errors older than 90 days" do
        old_error = create(:error_log, occurred_at: 91.days.ago)
        recent_error = create(:error_log, occurred_at: 89.days.ago)

        described_class.new.perform

        expect(RailsErrorDashboard::ErrorLog.exists?(old_error.id)).to be false
        expect(RailsErrorDashboard::ErrorLog.exists?(recent_error.id)).to be true
      end
    end

    context "when retention_days is configured" do
      before do
        RailsErrorDashboard.configuration.retention_days = 30
      end

      it "deletes errors older than retention_days" do
        old_error = create(:error_log, occurred_at: 31.days.ago)
        recent_error = create(:error_log, occurred_at: 29.days.ago)

        described_class.new.perform

        expect(RailsErrorDashboard::ErrorLog.exists?(old_error.id)).to be false
        expect(RailsErrorDashboard::ErrorLog.exists?(recent_error.id)).to be true
      end

      it "deletes errors exactly at the boundary" do
        boundary_error = create(:error_log, occurred_at: 30.days.ago - 1.minute)
        just_inside = create(:error_log, occurred_at: 30.days.ago + 1.minute)

        described_class.new.perform

        expect(RailsErrorDashboard::ErrorLog.exists?(boundary_error.id)).to be false
        expect(RailsErrorDashboard::ErrorLog.exists?(just_inside.id)).to be true
      end

      it "deletes both resolved and unresolved old errors" do
        old_resolved = create(:error_log, :resolved, occurred_at: 60.days.ago)
        old_unresolved = create(:error_log, occurred_at: 60.days.ago)

        described_class.new.perform

        expect(RailsErrorDashboard::ErrorLog.exists?(old_resolved.id)).to be false
        expect(RailsErrorDashboard::ErrorLog.exists?(old_unresolved.id)).to be false
      end

      it "cleans up associated error_occurrences" do
        old_error = create(:error_log, occurred_at: 60.days.ago)
        RailsErrorDashboard::ErrorOccurrence.create!(
          error_log: old_error,
          occurred_at: 60.days.ago
        )

        expect {
          described_class.new.perform
        }.to change(RailsErrorDashboard::ErrorOccurrence, :count).by(-1)
      end

      it "cleans up associated error_comments" do
        old_error = create(:error_log, occurred_at: 60.days.ago)
        RailsErrorDashboard::ErrorComment.create!(
          error_log: old_error,
          author_name: "Test",
          body: "A comment"
        )

        expect {
          described_class.new.perform
        }.to change(RailsErrorDashboard::ErrorComment, :count).by(-1)
      end

      it "cleans up associated cascade patterns (as parent)" do
        old_error = create(:error_log, occurred_at: 60.days.ago)
        other_error = create(:error_log, occurred_at: 1.day.ago)
        RailsErrorDashboard::CascadePattern.create!(
          parent_error: old_error,
          child_error: other_error,
          frequency: 1,
          cascade_probability: 0.5
        )

        expect {
          described_class.new.perform
        }.to change(RailsErrorDashboard::CascadePattern, :count).by(-1)
      end

      it "cleans up associated cascade patterns (as child)" do
        old_error = create(:error_log, occurred_at: 60.days.ago)
        other_error = create(:error_log, occurred_at: 1.day.ago)
        RailsErrorDashboard::CascadePattern.create!(
          parent_error: other_error,
          child_error: old_error,
          frequency: 1,
          cascade_probability: 0.5
        )

        expect {
          described_class.new.perform
        }.to change(RailsErrorDashboard::CascadePattern, :count).by(-1)
      end

      it "handles empty tables gracefully" do
        expect { described_class.new.perform }.not_to raise_error
      end

      it "returns 0 when no expired records exist" do
        create(:error_log, occurred_at: 1.day.ago)
        expect(described_class.new.perform).to eq(0)
      end

      it "returns the count of deleted errors" do
        create(:error_log, occurred_at: 60.days.ago)
        create(:error_log, occurred_at: 60.days.ago)
        create(:error_log, occurred_at: 1.day.ago)

        result = described_class.new.perform
        expect(result).to eq(2)
      end
    end

    context "with different retention_days values" do
      it "respects 7-day retention" do
        RailsErrorDashboard.configuration.retention_days = 7

        old = create(:error_log, occurred_at: 8.days.ago)
        recent = create(:error_log, occurred_at: 6.days.ago)

        described_class.new.perform

        expect(RailsErrorDashboard::ErrorLog.exists?(old.id)).to be false
        expect(RailsErrorDashboard::ErrorLog.exists?(recent.id)).to be true
      end

      it "respects 365-day retention" do
        RailsErrorDashboard.configuration.retention_days = 365

        old = create(:error_log, occurred_at: 366.days.ago)
        recent = create(:error_log, occurred_at: 364.days.ago)

        described_class.new.perform

        expect(RailsErrorDashboard::ErrorLog.exists?(old.id)).to be false
        expect(RailsErrorDashboard::ErrorLog.exists?(recent.id)).to be true
      end
    end

    context "batch deletion safety" do
      before do
        RailsErrorDashboard.configuration.retention_days = 30
      end

      it "deletes large numbers of records without error" do
        5.times { create(:error_log, occurred_at: 60.days.ago) }
        keep = create(:error_log, occurred_at: 1.day.ago)

        described_class.new.perform

        expect(RailsErrorDashboard::ErrorLog.count).to eq(1)
        expect(RailsErrorDashboard::ErrorLog.first).to eq(keep)
      end
    end

    # occurred_at is when a group was FIRST seen and never moves. Expiring by
    # it deleted errors that were still happening today, together with their
    # comments and triage history, the day they turned retention_days old.
    context "an error that is still occurring" do
      before { RailsErrorDashboard.configuration.retention_days = 90 }

      it "is kept, with its occurrences and comments, however old its first occurrence is" do
        live = create(:error_log, occurred_at: 120.days.ago, last_seen_at: Time.current)
        occurrence = create(:error_occurrence, error_log: live, occurred_at: 1.hour.ago)
        comment = RailsErrorDashboard::ErrorComment.create!(error_log: live, author_name: "ann", body: "known issue")

        expect(described_class.new.perform).to eq(0)

        expect(RailsErrorDashboard::ErrorLog.exists?(live.id)).to be true
        expect(RailsErrorDashboard::ErrorOccurrence.exists?(occurrence.id)).to be true
        expect(RailsErrorDashboard::ErrorComment.exists?(comment.id)).to be true
      end

      it "is deleted once it has not been seen for retention_days" do
        stale = create(:error_log, occurred_at: 120.days.ago, last_seen_at: 100.days.ago)

        expect(described_class.new.perform).to eq(1)
        expect(RailsErrorDashboard::ErrorLog.exists?(stale.id)).to be false
      end

      it "falls back to occurred_at for a legacy row with no last_seen_at" do
        legacy_old = create(:error_log, occurred_at: 120.days.ago)
        legacy_old.update_columns(last_seen_at: nil)
        legacy_recent = create(:error_log, occurred_at: 10.days.ago)
        legacy_recent.update_columns(last_seen_at: nil)

        described_class.new.perform

        expect(RailsErrorDashboard::ErrorLog.exists?(legacy_old.id)).to be false
        expect(RailsErrorDashboard::ErrorLog.exists?(legacy_recent.id)).to be true
      end
    end

    # Both tables are written independently of error logs, and nothing else
    # ever deletes from them.
    context "diagnostic dumps and swallowed exceptions" do
      before { RailsErrorDashboard.configuration.retention_days = 90 }

      let(:application) { create(:application) }

      def dump(captured_at)
        RailsErrorDashboard::DiagnosticDump.create!(
          application_id: application.id, dump_data: "{}", captured_at: captured_at
        )
      end

      it "prunes expired rows even when no error log is expired" do
        create(:error_log, occurred_at: 1.day.ago)
        old_dump = dump(120.days.ago)
        new_dump = dump(1.day.ago)
        old_swallowed = create(:swallowed_exception, application: application, period_hour: 120.days.ago.beginning_of_hour)
        new_swallowed = create(:swallowed_exception, application: application, period_hour: 1.day.ago.beginning_of_hour)

        expect(described_class.new.perform).to eq(0)

        expect(RailsErrorDashboard::DiagnosticDump.exists?(old_dump.id)).to be false
        expect(RailsErrorDashboard::DiagnosticDump.exists?(new_dump.id)).to be true
        expect(RailsErrorDashboard::SwallowedException.exists?(old_swallowed.id)).to be false
        expect(RailsErrorDashboard::SwallowedException.exists?(new_swallowed.id)).to be true
      end

      it "prunes them whether or not the feature that wrote them is still enabled" do
        RailsErrorDashboard.configuration.enable_swallowed_exception_tracking = false if
          RailsErrorDashboard.configuration.respond_to?(:enable_swallowed_exception_tracking=)
        old_swallowed = create(:swallowed_exception, application: application, period_hour: 120.days.ago.beginning_of_hour)

        described_class.new.perform

        expect(RailsErrorDashboard::SwallowedException.exists?(old_swallowed.id)).to be false
      end

      it "prunes missing translations not seen since the cutoff, keeping ones still being hit, even with tracking off" do
        RailsErrorDashboard.configuration.enable_missing_translation_tracking = false
        rows = {
          stale: RailsErrorDashboard::MissingTranslation.create!(
            locale: "en", translation_key: "old.key", miss_count: 3, first_seen_at: 200.days.ago, last_seen_at: 120.days.ago
          ),
          live: RailsErrorDashboard::MissingTranslation.create!(
            locale: "en", translation_key: "live.key", miss_count: 3, first_seen_at: 200.days.ago, last_seen_at: 1.day.ago
          )
        }

        expect(described_class.new.perform).to eq(0)

        expect(RailsErrorDashboard::MissingTranslation.exists?(rows[:stale].id)).to be false
        expect(RailsErrorDashboard::MissingTranslation.exists?(rows[:live].id)).to be true
      end

      it "still cleans up error logs when pruning one of these tables fails" do
        allow(RailsErrorDashboard::DiagnosticDump).to receive(:where).and_raise(ActiveRecord::StatementInvalid, "boom")
        expired = create(:error_log, occurred_at: 120.days.ago, last_seen_at: 120.days.ago)

        expect(described_class.new.perform).to eq(1)
        expect(RailsErrorDashboard::ErrorLog.exists?(expired.id)).to be false
      end

      it "does nothing to them when retention is disabled" do
        RailsErrorDashboard.configuration.retention_days = nil
        old_dump = dump(120.days.ago)

        described_class.new.perform

        expect(RailsErrorDashboard::DiagnosticDump.exists?(old_dump.id)).to be true
      end
    end

    # hardening-1-0-rc2/REQ-114. nil keeps errors; the patterns the error page
    # never shows aren't errors, and nothing else bounds them.
    context "cascade patterns the error page doesn't show" do
      let(:patterns) { RailsErrorDashboard::CascadePattern }
      let(:config) { RailsErrorDashboard.configuration }

      def pattern(probability, detected)
        create(:cascade_pattern, cascade_probability: probability, last_detected_at: detected)
      end

      [ nil, 90 ].each do |days|
        it "are deleted once undetected for 30 days with retention_days #{days.inspect}, and the shown ones kept (hardening-1-0-rc2/REQ-114)" do
          config.retention_days = days
          hidden = [ pattern(0.1, 31.days.ago), pattern(nil, 31.days.ago) ]
          kept = [ pattern(0.5, 31.days.ago), pattern(0.1, 29.days.ago), pattern(0.9, 400.days.ago) ]

          expect(described_class.new.perform).to eq(0)

          expect(patterns.where(id: hidden.map(&:id))).to be_empty
          expect(patterns.where(id: kept.map(&:id)).count).to eq(3)
        end
      end

      it "don't stop the other cleanups when deleting them fails (hardening-1-0-rc2/REQ-114)" do
        config.retention_days = 90
        config.occurrence_retention_days = 30
        expired = create(:error_log, occurred_at: 120.days.ago, last_seen_at: 120.days.ago)
        live = create(:error_log, occurred_at: 120.days.ago, last_seen_at: 1.day.ago)
        old = create(:error_occurrence, error_log: live, occurred_at: 40.days.ago)
        failed = false
        allow(patterns).to receive(:where).and_wrap_original do |original, *args|
          if args.first.to_s.include?("cascade_probability")
            failed = true
            raise ActiveRecord::StatementInvalid, "delete refused"
          end
          original.call(*args)
        end
        allow(RailsErrorDashboard::Logger).to receive(:error)

        job = described_class.new
        expect(job.perform).to eq(1)

        expect(failed).to be(true)
        expect(job.occurrences_deleted).to eq(1)
        expect(RailsErrorDashboard::ErrorLog.exists?(expired.id)).to be(false)
        expect(RailsErrorDashboard::ErrorOccurrence.exists?(old.id)).to be(false)
        expect(RailsErrorDashboard::Logger).to have_received(:error).with(/hidden cascade patterns.*delete refused/i)
      end

      it "are deleted when expiring errors fails (hardening-1-0-rc2/REQ-114)" do
        config.retention_days = 90
        allow(described_class).to receive(:expired_scope).and_raise(ActiveRecord::StatementInvalid, "boom")
        hidden = pattern(0.1, 31.days.ago)

        described_class.new.perform

        expect(described_class).to have_received(:expired_scope)
        expect(patterns.exists?(hidden.id)).to be(false)
      end
    end
  end

  # Errors are deleted 1,000 at a time, so those before a failure are gone.
  describe "when deleting errors fails part way" do
    let(:logs) { RailsErrorDashboard::ErrorLog }
    let(:cache) { RailsErrorDashboard::Services::AnalyticsCacheManager }

    before do
      RailsErrorDashboard.configuration.retention_days = 90
      allow(cache).to receive(:clear)
      allow(RailsErrorDashboard::Logger).to receive(:error)
    end

    def store(count, seen: 100.days.ago)
      template = create(:error_log, occurred_at: seen, last_seen_at: seen)
                 .attributes.except("id", *logs.columns.select(&:virtual?).map(&:name))
      logs.insert_all(Array.new(count - 1) { |i| template.merge("error_hash" => "#{template["error_hash"]}#{i}") })
    end

    # The dependents of the nth 1,000 errors can't be deleted.
    def fail_at(nth)
      claims = 0
      allow(described_class).to receive(:claim).and_wrap_original { |original, batch| original.call(batch).tap { claims += 1 } }
      allow(described_class).to receive(:delete_dependents_of).and_wrap_original do |original, ids|
        raise ActiveRecord::ConnectionFailed, "gone away" if claims == nth

        original.call(ids)
      end
    end

    it "returns the expired errors that went, and clears the cache (hardening-1-0-rc2/REQ-158)" do
      store(1_500)
      fail_at(2)

      expect(described_class.new.perform).to eq(1_000)

      expect(logs.count).to eq(500)
      expect(cache).to have_received(:clear).once
      expect(RailsErrorDashboard::Logger).to have_received(:error).with(/\ARetention cleanup failed: .*gone away/)
    end

    it "returns the stopped deletes it finished, and clears the cache (hardening-1-0-rc2/REQ-158)" do
      store(1_500, seen: 1.day.ago)
      logs.in_batches(of: 1_000) { |batch| described_class.send(:claim, batch) }
      fail_at(2)

      expect(described_class.new.perform).to eq(1_000)

      expect(logs.count).to eq(500)
      expect(cache).to have_received(:clear).once
      expect(RailsErrorDashboard::Logger).to have_received(:error).with(/\ARetention cleanup of unfinished deletes failed: .*gone away/)
    end

    it "returns 0 and leaves the cache when none went (hardening-1-0-rc2/REQ-158)" do
      store(3)
      fail_at(1)

      expect(described_class.new.perform).to eq(0)

      expect(logs.count).to eq(3)
      expect(cache).not_to have_received(:clear)
    end
  end

  describe "job configuration" do
    it "is enqueued to the default queue" do
      expect(described_class.new.queue_name).to eq("default")
    end
  end
end
