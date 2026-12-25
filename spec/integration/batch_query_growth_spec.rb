# frozen_string_literal: true

require "rails_helper"

# hardening-1-0-rc2/REQ-98: while a job, a flush command or a batch action
# works through N entries, what it ASKS the database (its SELECTs and catalog
# queries) does not grow with N. A write per entry stays where the code says
# why it needs one.
#
# Each operation runs once on few entries and once on more, and the lookups of
# the two runs are compared (QueryGrowth.lookup_difference). The second run
# works on entries of its own, since most of these operations consume theirs.
RSpec.describe "Batch query growth" do
  let(:config) { RailsErrorDashboard.configuration }
  let(:event_counts) { RailsErrorDashboard::EventCount }
  let(:occurrences) { RailsErrorDashboard::ErrorOccurrence }

  before { config.async_logging = false }

  after { RailsErrorDashboard.reset_configuration! }

  # The catalog queries of a run that ask about one table.
  def catalog_queries_about(run, model)
    run.catalog.grep(/#{model.table_name}/)
  end

  describe "occurrence retention" do
    let(:job) { RailsErrorDashboard::RetentionCleanupJob }
    let(:cutoff) { 30.days.ago }

    # `count` live groups, each with two occurrences in one 15-minute bucket 40
    # days ago and one from yesterday: `count` (group, bucket) pairs to write.
    def groups_with_old_occurrences(count)
      Array.new(count) do
        group = create(:error_log, occurred_at: 60.days.ago, last_seen_at: 1.day.ago, occurrence_count: 3)
        old = 40.days.ago.beginning_of_hour
        [ old, old + 2.minutes, 1.day.ago ].each { |at| occurrences.create!(error_log: group, occurred_at: at) }
        group
      end
    end

    it "asks the same of the database for 3 and for 9 (group, bucket) pairs" do
      few = groups_with_old_occurrences(3)
      small = QueryGrowth.measure { expect(job.delete_old_occurrences(cutoff)).to eq(6) }
      many = groups_with_old_occurrences(9)
      large = QueryGrowth.measure { expect(job.delete_old_occurrences(cutoff)).to eq(18) }

      expect(QueryGrowth.lookup_difference(small, large)).to eq([])
      expect(catalog_queries_about(large, event_counts).size).to eq(1)
      # Every pair's two events are in its bucket, and each group keeps its recent occurrence.
      expect(event_counts.where(error_log_id: (few + many).map(&:id)).pluck(:count)).to eq([ 2 ] * 12)
      expect(occurrences.where(error_log_id: (few + many).map(&:id)).count).to eq(12)
    end

    it "deletes nothing, and writes no bucket, when the bucket table is not there" do
      groups = groups_with_old_occurrences(2)
      allow(event_counts).to receive(:table_exists?).and_return(false)
      allow(RailsErrorDashboard::Logger).to receive(:error)

      expect(job.delete_old_occurrences(cutoff)).to eq(0)

      expect(occurrences.where(error_log_id: groups.map(&:id)).count).to eq(6)
      expect(RailsErrorDashboard::Logger).to have_received(:error).with(/Occurrence retention/)
    end

    it "raises when the bucket table can't be asked about, as each write did" do
      groups_with_old_occurrences(1)
      allow(event_counts).to receive(:table_exists?).and_raise(ActiveRecord::ConnectionNotEstablished, "gone")

      expect { job.delete_old_occurrences(cutoff) }.to raise_error(ActiveRecord::ConnectionNotEstablished)
      expect(occurrences.count).to eq(3)
    end
  end

  describe "the baseline calculation" do
    let(:calculator) { RailsErrorDashboard::Services::BaselineCalculator }
    let(:baselines) { RailsErrorDashboard::ErrorBaseline }

    around { |example| travel_to(Time.utc(2026, 11, 5, 17, 30, 0)) { example.run } }

    # `count` more (error type, platform) pairs, each with events in every lookback.
    def pairs_with_events(count, tag)
      count.times do |index|
        group = create(:error_log, error_type: "Baseline#{tag}Error#{index}", platform: "P#{tag}#{index}", occurred_at: 30.days.ago)
        [ 3.hours.ago, 2.days.ago, 10.days.ago ].each { |at| occurrences.create!(error_log: group, occurred_at: at) }
        event_counts.create!(error_log_id: group.id, bucket_at: event_counts.bucket_for(4.days.ago), count: 2)
      end
    end

    it "asks the same of the database for 3 and for 9 (error type, platform) pairs" do
      pairs_with_events(3, "A")
      small = QueryGrowth.measure { expect(calculator.calculate_all_baselines).to eq(calculated: 9) }
      pairs_with_events(6, "B")
      large = QueryGrowth.measure { expect(calculator.calculate_all_baselines).to eq(calculated: 27) }

      expect(QueryGrowth.lookup_difference(small, large)).to eq([])
      expect(QueryGrowth.n_plus_one_report(large)).to eq([])
      expect(catalog_queries_about(large, event_counts).size).to eq(1)
      expect(baselines.count).to eq(27)
    end
  end

  describe "cascade detection" do
    let(:detector) { RailsErrorDashboard::Services::CascadeDetector }
    let(:patterns) { RailsErrorDashboard::CascadePattern }

    around { |example| travel_to(Time.utc(2026, 11, 5, 17, 30, 0)) { example.run } }

    # `count` more (parent, child) pairs. Each child follows its parent by five
    # seconds, three times, in a slot two minutes from any other pair's: every
    # pair is seen three times and no error follows another pair's.
    def cascading_pairs(count, first_slot)
      Array.new(count) do |index|
        parent = create(:error_log, error_type: "Parent#{first_slot + index}")
        child = create(:error_log, error_type: "Child#{first_slot + index}")
        3.times do |round|
          at = 5.hours.ago + ((round * 40) + first_slot + index) * 2.minutes
          occurrences.create!(error_log: parent, occurred_at: at)
          occurrences.create!(error_log: child, occurred_at: at + 5.seconds)
        end
        [ parent.id, child.id ]
      end
    end

    it "asks the same of the database for 3 pairs and for 12, and writes each pair once" do
      first = cascading_pairs(3, 0)
      small = QueryGrowth.measure { expect(detector.call(lookback_hours: 24)).to eq(detected: 3, updated: 0) }
      second = cascading_pairs(9, 3)
      # The first three are seen again by this run, so it works through twelve.
      large = QueryGrowth.measure { expect(detector.call(lookback_hours: 24)).to eq(detected: 9, updated: 3) }

      expect(QueryGrowth.lookup_difference(small, large)).to eq([])
      expect(QueryGrowth.n_plus_one_report(large)).to eq([])
      expect(small.count - small.lookups.size).to eq(3)
      expect(large.count - large.lookups.size).to eq(12)
      expect(patterns.where(parent_error_id: first.map(&:first)).pluck(:frequency)).to eq([ 4, 4, 4 ])
      expect(patterns.where(parent_error_id: second.map(&:first)).pluck(:frequency, :cascade_probability)).to eq([ [ 3, 1.0 ] ] * 9)
    end
  end

  describe "the tracker flushes" do
    let(:commands) { RailsErrorDashboard::Commands }
    let(:services) { RailsErrorDashboard::Services }
    let!(:application) { create(:application, name: RailsErrorDashboard.resolved_application_name) }

    def translation_counts(count, tag)
      Array.new(count) do |index|
        [ services::MissingTranslationTracker.send(:build_key, "en", "#{tag}.key#{index}"), [ 2, "app/views/#{tag}#{index}.erb" ] ]
      end.to_h
    end

    def rack_attack_counts(count, tag)
      Array.new(count) do |index|
        [ services::RackAttackTracker.send(:build_key, "rule#{tag}#{index}", "throttle", "1.2.3.#{index}", "/#{tag}#{index}", "GET", "UA"), 4 ]
      end.to_h
    end

    def swallowed_counts(count, tag)
      raises = Array.new(count) { |index| [ "Swallowed#{tag}#{index}Error|app/models/a#{index}.rb:1", 2 ] }.to_h
      rescues = Array.new(count) { |index| [ "Swallowed#{tag}#{index}Error|app/models/a#{index}.rb:1->app/models/b#{index}.rb:9", 1 ] }.to_h
      { raise_counts: raises, rescue_counts: rescues }
    end

    it "asks the same of the database for 3 and for 9 missing-translation keys" do
      config.enable_missing_translation_tracking = true
      small = QueryGrowth.measure { commands::FlushMissingTranslations.call(counts: translation_counts(3, "a")) }
      large = QueryGrowth.measure { commands::FlushMissingTranslations.call(counts: translation_counts(9, "b")) }
      again = QueryGrowth.measure { commands::FlushMissingTranslations.call(counts: translation_counts(9, "b")) }

      expect(QueryGrowth.lookup_difference(small, large)).to eq([])
      expect(QueryGrowth.lookup_difference(large, again)).to eq([])
      expect(RailsErrorDashboard::MissingTranslation.where(application_id: application.id).pluck(:miss_count).tally).to eq(2 => 3, 4 => 9)
    end

    it "asks the same of the database for 3 and for 9 Rack::Attack events" do
      small = QueryGrowth.measure { commands::FlushRackAttackEvents.call(counts: rack_attack_counts(3, "a")) }
      large = QueryGrowth.measure { commands::FlushRackAttackEvents.call(counts: rack_attack_counts(9, "b")) }
      again = QueryGrowth.measure { commands::FlushRackAttackEvents.call(counts: rack_attack_counts(9, "b")) }

      expect(QueryGrowth.lookup_difference(small, large)).to eq([])
      expect(QueryGrowth.lookup_difference(large, again)).to eq([])
      expect(RailsErrorDashboard::RackAttackEvent.where(application_id: application.id).pluck(:event_count).tally).to eq(4 => 3, 8 => 9)
    end

    it "asks the same of the database for 3 and for 9 swallowed exceptions" do
      small = QueryGrowth.measure { commands::FlushSwallowedExceptions.call(**swallowed_counts(3, "A")) }
      large = QueryGrowth.measure { commands::FlushSwallowedExceptions.call(**swallowed_counts(9, "B")) }
      again = QueryGrowth.measure { commands::FlushSwallowedExceptions.call(**swallowed_counts(9, "B")) }

      expect(QueryGrowth.lookup_difference(small, large)).to eq([])
      expect(QueryGrowth.lookup_difference(large, again)).to eq([])
      rows = RailsErrorDashboard::SwallowedException.where(application_id: application.id)
      expect(rows.where(rescue_location: nil).pluck(:raise_count).tally).to eq(2 => 3, 4 => 9)
      expect(rows.where.not(rescue_location: nil).pluck(:rescue_count).tally).to eq(1 => 3, 2 => 9)
    end

    # At exit every live thread's buffer is flushed in turn, from one thread.
    it "looks the application up once when four threads' Rack::Attack buffers are flushed" do
      tracker = services::RackAttackTracker
      threads = Array.new(4) do |index|
        Thread.new do
          Thread.current[tracker::COUNTS_THREAD_KEY] = rack_attack_counts(2, "t#{index}")
          sleep
        end
      end
      sleep 0.01 until threads.all? { |thread| thread[tracker::COUNTS_THREAD_KEY] }

      run = QueryGrowth.measure { tracker.flush_all_threads! }

      expect(run.lookups.grep(/#{RailsErrorDashboard::Application.table_name}/).size).to eq(1)
      expect(RailsErrorDashboard::RackAttackEvent.where(application_id: application.id).count).to eq(8)
    ensure
      threads&.each(&:kill)
    end
  end

  describe "the storm flush" do
    let(:flush) { RailsErrorDashboard::Commands::FlushStormCounts }

    # `count` buffered fingerprints RED has no group for yet, five events each
    # in two 15-minute buckets.
    def storm_entries(count, tag)
      now = Time.current
      Array.new(count) do |index|
        {
          "error_class" => "Storm#{tag}Error#{index}", "message" => "storm #{tag} #{index}",
          "first_app_frame" => "app/models/s#{tag}#{index}.rb", "controller_name" => "c", "action_name" => "a",
          "count" => 5, "first_seen_at" => (now - 20.minutes).iso8601, "last_seen_at" => now.iso8601,
          "buckets" => { (now - 20.minutes).to_i.to_s => 2, now.to_i.to_s => 3 }
        }
      end
    end

    # The application is found by name once and by its cached id after that;
    # looked up here first, so both measured flushes find it the same way.
    def application_known
      RailsErrorDashboard::Application.find_or_create_by_name(RailsErrorDashboard.resolved_application_name)
    end

    it "asks the same of the database for 3 new fingerprints and for 9" do
      application_known

      small = QueryGrowth.measure { expect(flush.call(entries: storm_entries(3, "A"))).to include(success: true, reconciled: 15) }
      large = QueryGrowth.measure { expect(flush.call(entries: storm_entries(9, "B"))).to include(success: true, reconciled: 45) }

      expect(QueryGrowth.lookup_difference(small, large)).to eq([])
      expect(RailsErrorDashboard::ErrorLog.count).to eq(12)
      # A group the flush creates is validated against the application the
      # flush already holds, so the application is read once: to find it.
      expect(large.lookups.grep(/FROM \W?#{RailsErrorDashboard::Application.table_name}/).size).to eq(1)
    end

    it "asks the same of the database for 3 known fingerprints and for 9" do
      application_known
      flush.call(entries: storm_entries(3, "A"))
      flush.call(entries: storm_entries(9, "B"))

      # A batch id of its own each, or the ledger takes the flush for a replay.
      small = QueryGrowth.measure do
        expect(flush.call(entries: storm_entries(3, "A"), batch_id: "again-a")).to include(success: true, reconciled: 15)
      end
      large = QueryGrowth.measure do
        expect(flush.call(entries: storm_entries(9, "B"), batch_id: "again-b")).to include(success: true, reconciled: 45)
      end

      expect(QueryGrowth.lookup_difference(small, large)).to eq([])
      expect(RailsErrorDashboard::ErrorLog.pluck(:occurrence_count)).to eq([ 10 ] * 12)
    end

    # REQ-98's exception. A resolved group that comes back is reopened, and
    # that takes its row under a lock at that moment and reads it again after
    # the count is added: FlushStormCounts says why beside each. Nothing else
    # may grow, and a fingerprint with no resolved group pays for neither.
    it "reads a resolved group twice to reopen it, and nothing else grows for 3 resolved fingerprints and for 9" do
      application_known
      flush.call(entries: storm_entries(3, "A"))
      flush.call(entries: storm_entries(9, "B"))
      RailsErrorDashboard::ErrorLog.update_all(status: "resolved", resolved: true, resolved_at: Time.current)

      small = QueryGrowth.measure do
        expect(flush.call(entries: storm_entries(3, "A"), batch_id: "back-a")).to include(success: true, reconciled: 15)
      end
      large = QueryGrowth.measure do
        expect(flush.call(entries: storm_entries(9, "B"), batch_id: "back-b")).to include(success: true, reconciled: 45)
      end

      changes = QueryGrowth.lookup_changes(small, large)
      expect(changes.values).to eq([ [ 3, 9 ], [ 3, 9 ] ]), QueryGrowth.lookup_difference(small, large).join("\n")
      expect(changes.keys).to all(match(/\ASELECT \W?#{RailsErrorDashboard::ErrorLog.table_name}\W?\.\* FROM/))
      expect(RailsErrorDashboard::ErrorLog.pluck(:status, :occurrence_count).uniq).to eq([ [ "new", 10 ] ])
    end

    it "asks the catalog about the bucket table once a flush, for 3 fingerprints and for 9" do
      create(:application, name: Rails.application.class.module_parent_name)

      small = QueryGrowth.measure { expect(flush.call(entries: storm_entries(3, "A"))[:success]).to be(true) }
      large = QueryGrowth.measure { expect(flush.call(entries: storm_entries(9, "B"))[:success]).to be(true) }

      expect(catalog_queries_about(small, event_counts).size).to eq(1)
      expect(catalog_queries_about(large, event_counts).size).to eq(1)
      expect(event_counts.sum(:count)).to eq(60)
    end
  end
end
