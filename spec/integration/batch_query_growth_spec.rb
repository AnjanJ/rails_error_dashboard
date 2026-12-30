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

    # hardening-1-0-rc2/REQ-119. Writes too, not only lookups: retention wrote
    # each bucket on its own, up to four statements an occurrence.
    it "runs the same statements for a batch that falls in 1 bucket and one that falls in 200 (hardening-1-0-rc2/REQ-119)" do
      group = create(:error_log, occurred_at: 60.days.ago, last_seen_at: 1.day.ago)
      edge = event_counts.bucket_for(40.days.ago)
      seed = lambda do |spacing|
        now = Time.current
        occurrences.insert_all(Array.new(200) do |index|
          { error_log_id: group.id, occurred_at: edge - (index * spacing), created_at: now, updated_at: now }
        end)
      end

      seed.call(0)
      one = QueryGrowth.measure { expect(job.delete_old_occurrences(cutoff)).to eq(200) }
      expect(event_counts.pluck(:count)).to eq([ 200 ])
      seed.call(event_counts::BUCKET_SECONDS)
      many = QueryGrowth.measure { expect(job.delete_old_occurrences(cutoff)).to eq(200) }

      expect(event_counts.order(:bucket_at).pluck(:count)).to eq([ 1 ] * 199 + [ 201 ])
      expect(many.count).to eq(one.count), QueryGrowth.difference(one, many).join("\n")
      expect(many.statements.grep(/\A(INSERT|UPDATE)/i).size).to eq(1)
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

    # hardening-1-0-rc2/REQ-109: past TYPES_PER_SLICE error types the reads
    # grow by a round a slice, which is what keeps the buckets of one slice in
    # memory. Never by a read a pair.
    it "asks one round more for each slice of error types, and nothing more for more pairs in a slice" do
      stub_const("#{calculator}::TYPES_PER_SLICE", 3)
      pairs_with_events(3, "A")
      one_slice = QueryGrowth.measure { calculator.calculate_all_baselines }

      RailsErrorDashboard::ErrorLog.where("error_type LIKE ?", "BaselineAError%").to_a.each do |group|
        other = create(:error_log, error_type: group.error_type, platform: "Other", occurred_at: 30.days.ago)
        occurrences.create!(error_log: other, occurred_at: 10.days.ago)
      end
      more_pairs = QueryGrowth.measure { expect(calculator.calculate_all_baselines).to eq(calculated: 18) }
      expect(QueryGrowth.lookup_difference(one_slice, more_pairs)).to eq([])

      pairs_with_events(6, "B")
      three_slices = QueryGrowth.measure { expect(calculator.calculate_all_baselines).to eq(calculated: 36) }
      changes = QueryGrowth.lookup_changes(one_slice, three_slices)

      expect(changes).not_to be_empty
      changes.each { |shape, (before, after)| expect(after).to eq(before * 3), shape }
      # A slice: the stored baselines, then occurrences and event counts for each of three periods.
      expect(three_slices.lookups.size - one_slice.lookups.size).to eq(2 * 7)
      expect(catalog_queries_about(three_slices, event_counts).size).to eq(1)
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

    it "asks the same of the database for 3 pairs and for 12, and writes each chunk of them once" do
      stub_const("#{detector}::READ_SLICE", 25.hours) # one slice: the next example is about more
      first = cascading_pairs(3, 0)
      small = QueryGrowth.measure { expect(detector.call(lookback_hours: 24)).to eq(detected: 3, updated: 0) }
      second = cascading_pairs(9, 3)
      # The first three happen again, so this run works through twelve.
      travel_to(Time.current + 6.hours)
      first.each_with_index do |(parent_id, child_id), index|
        at = 1.hour.ago + (index * 2).minutes
        occurrences.create!(error_log_id: parent_id, occurred_at: at)
        occurrences.create!(error_log_id: child_id, occurred_at: at + 5.seconds)
      end
      large = QueryGrowth.measure { expect(detector.call(lookback_hours: 24)).to eq(detected: 9, updated: 3) }

      expect(QueryGrowth.lookup_difference(small, large)).to eq([])
      expect(QueryGrowth.n_plus_one_report(large)).to eq([])
      expect(small.count - small.lookups.size).to eq(1)
      expect(large.count - large.lookups.size).to eq(1)
      expect(patterns.where(parent_error_id: first.map(&:first)).pluck(:frequency, :parent_occurrences)).to eq([ [ 4, 4 ] ] * 3)
      expect(patterns.where(parent_error_id: second.map(&:first)).pluck(:frequency, :cascade_probability)).to eq([ [ 3, 1.0 ] ] * 9)
    end

    # hardening-1-0-rc2/REQ-115: past one slice of the window the occurrences
    # are read once more for each, which is what keeps one slice in memory.
    # Never once more for a pair or an occurrence.
    it "reads the occurrences once more for each slice of the window, and asks nothing more" do
      cascading_pairs(3, 0)
      one_slice = QueryGrowth.measure { detector.call(lookback_hours: 1) }
      day = QueryGrowth.measure { expect(detector.call(lookback_hours: 24)).to eq(detected: 3, updated: 0) }
      cascading_pairs(9, 3)
      more_pairs = QueryGrowth.measure { expect(detector.call(lookback_hours: 24)).to eq(detected: 9, updated: 0) }

      window_reads = ->(run) { run.lookups.count { |sql| sql.match?(/occurred_at\W+FROM\W+rails_error_dashboard_error_occurrences/) } }
      expect(window_reads.call(one_slice)).to eq(1)
      expect(window_reads.call(day)).to eq(24)
      expect(QueryGrowth.lookup_difference(day, more_pairs)).to eq([])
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

  describe "the batch actions" do
    let(:commands) { RailsErrorDashboard::Commands }
    let(:logs) { RailsErrorDashboard::ErrorLog }
    let(:broadcaster) { RailsErrorDashboard::Services::ErrorBroadcaster }
    let(:applications) { [ create(:application, name: "Billing"), create(:application, name: "Storefront") ] }
    # The row every update broadcast sent, as HTML.
    let(:broadcast_rows) { [] }

    # The costliest shape of a batch: live updates on, so every row a batch
    # changes is rendered and broadcast, and two applications, so the row has
    # an Application cell with the application's name in it.
    before do
      config.enable_live_updates = true
      allow(broadcaster).to receive(:available?).and_return(true)
      allow(Turbo::StreamsChannel).to receive(:broadcast_prepend_to)
      allow(Turbo::StreamsChannel).to receive(:broadcast_replace_to) { |_stream, html:, **| broadcast_rows << html }
    end

    def error_ids(count, tag, among: applications)
      Array.new(count) do |index|
        create(:error_log, application: among[index % among.size], error_type: "Batch#{tag}Error#{index}", message: "batch #{tag} #{index}").id
      end
    end

    # Runs the action on 3 errors and on 9, and returns the two measurements.
    def measured_on_3_and_9(tag)
      [ [ 3, "#{tag}A" ], [ 9, "#{tag}B" ] ].map do |count, name|
        ids = error_ids(count, name)
        yield ids, :prepare
        QueryGrowth.measure { expect(yield(ids, :act)).to include(success: true, count: count) }
      end
    end

    it "resolves 3 errors and 9 with the same lookups" do
      small, large = measured_on_3_and_9("Resolve") do |ids, step|
        commands::BatchResolveErrors.call(ids, resolved_by_name: "Ada", resolution_comment: "fixed") if step == :act
      end

      expect(QueryGrowth.lookup_difference(small, large)).to eq([])
      expect(logs.where(status: "resolved").count).to eq(12)
      # Each row went out twice (the global table, its application's own),
      # with the application's name in the global one.
      expect(broadcast_rows.size).to eq(24)
      expect(broadcast_rows.count { |html| html.include?("Billing") || html.include?("Storefront") }).to eq(12)
    end

    it "mutes 3 errors and 9, with a reason, with the same lookups" do
      small, large = measured_on_3_and_9("Mute") do |ids, step|
        commands::BatchMuteErrors.call(ids, muted_by: "Ada", reason: "known noise") if step == :act
      end

      expect(QueryGrowth.lookup_difference(small, large)).to eq([])
      expect(logs.where(muted: true).count).to eq(12)
      expect(RailsErrorDashboard::ErrorComment.where(body: "Muted notifications: known noise").count).to eq(12)
      expect(broadcast_rows.size).to eq(24)
    end

    it "unmutes 3 errors and 9 with the same lookups" do
      small, large = measured_on_3_and_9("Unmute") do |ids, step|
        step == :prepare ? commands::BatchMuteErrors.call(ids, muted_by: "Ada") : commands::BatchUnmuteErrors.call(ids)
      end

      expect(QueryGrowth.lookup_difference(small, large)).to eq([])
      expect(logs.where(muted: true).count).to eq(0)
    end

    it "deletes 3 errors and 9 with the same lookups" do
      small, large = measured_on_3_and_9("Delete") do |ids, step|
        commands::BatchDeleteErrors.call(ids) if step == :act
      end

      expect(QueryGrowth.lookup_difference(small, large)).to eq([])
      expect(logs.count).to eq(0)
    end

    # The other side of loading the applications for the broadcast: a batch
    # that broadcasts no Application cell must not load them.
    it "reads its rows and nothing else when live updates are off" do
      config.enable_live_updates = false
      allow(broadcaster).to receive(:available?).and_call_original
      ids = error_ids(9, "Quiet")

      run = QueryGrowth.measure { commands::BatchResolveErrors.call(ids, resolved_by_name: "Ada") }

      expect(run.lookups.size).to eq(1), run.lookups.join("\n")
      expect(broadcast_rows).to be_empty
    end

    it "loads no application when the table has no Application column: one application" do
      only = [ create(:application, name: "Only") ]
      ids = error_ids(9, "Single", among: only)

      run = QueryGrowth.measure { commands::BatchResolveErrors.call(ids, resolved_by_name: "Ada") }

      expect(run.lookups.grep(/FROM \W?#{RailsErrorDashboard::Application.table_name}\W? WHERE/)).to eq([])
      expect(broadcast_rows.size).to eq(18)
    end

    it "loads no application during a storm, when no row is broadcast" do
      ids = error_ids(9, "Storm")
      allow(broadcaster).to receive(:calm?).and_return(false)

      run = QueryGrowth.measure { commands::BatchResolveErrors.call(ids, resolved_by_name: "Ada") }

      expect(run.lookups.size).to eq(1), run.lookups.join("\n")
      expect(broadcast_rows).to be_empty
    end

    it "still resolves every row when the applications can't be loaded for the broadcast" do
      ids = error_ids(3, "Preload")
      allow(broadcaster).to receive(:column_visibility).and_call_original
      allow(broadcaster).to receive(:column_visibility).with(nil).and_raise(ActiveRecord::StatementInvalid, "cache down")

      result = commands::BatchResolveErrors.call(ids, resolved_by_name: "Ada")

      expect(result).to include(success: true, count: 3)
    end
  end

  describe "the crash import" do
    let(:crash_capture) { RailsErrorDashboard::Services::CrashCapture }
    let(:find_application) { RailsErrorDashboard::Commands::FindOrCreateApplication }
    let(:logs) { RailsErrorDashboard::ErrorLog }

    around do |example|
      Dir.mktmpdir("red_crash_growth") do |dir|
        @dir = dir
        example.run
      end
    end

    before do
      config.enable_crash_capture = true
      config.crash_capture_path = @dir
    end

    def crash_files(count, tag)
      Array.new(count) do |index|
        path = File.join(@dir, "red_crash_#{tag}#{index}.json")
        File.write(path, JSON.generate(
          exception_class: "Crash#{tag}Error#{index}", message: "crash #{tag} #{index}",
          backtrace: [ "app/models/user.rb:#{index + 1}:in 'save!'" ], timestamp: Time.now.utc.iso8601,
          pid: 4000 + index, ruby_version: RUBY_VERSION, cause_chain: []
        ))
        path
      end
    end

    it "resolves the application once for 3 crash files and once for 9" do
      allow(find_application).to receive(:call).and_call_original

      crash_files(3, "A")
      crash_capture.import!
      expect(find_application).to have_received(:call).once

      crash_files(9, "B")
      large = QueryGrowth.measure { crash_capture.import! }
      expect(find_application).to have_received(:call).twice
      # And it is not read again for any file: each new group is validated
      # against the application the import holds (REQ-99).
      expect(large.lookups.grep(/FROM \W?#{RailsErrorDashboard::Application.table_name}\W? WHERE/).size).to eq(1)

      expect(logs.where("error_type LIKE ?", "Crash%").count).to eq(12)
      expect(Dir.children(@dir)).to be_empty
    end

    # A file whose application can't be looked up doesn't take the others with
    # it: the next one asks again. The database may take it at the next boot
    # (hardening-1-0-rc2/REQ-137).
    it "keeps only the file whose application lookup the database refused" do
      calls = 0
      allow(find_application).to receive(:call).and_wrap_original do |original, *args|
        calls += 1
        raise ActiveRecord::StatementInvalid, "refused" if calls == 1

        original.call(*args)
      end
      crash_files(3, "C")

      crash_capture.import!

      expect(Dir.children(@dir)).to contain_exactly(/\Ared_crash_C\d\.json\z/)
      expect(logs.where("error_type LIKE ?", "Crash%").count).to eq(2)
      expect(calls).to eq(2)
    end

    # Each file would wait for a connection again, and the boot with it.
    it "asks for the application once when there is no connection, whatever the number of files (hardening-1-0-rc2/REQ-137)" do
      allow(find_application).to receive(:call).and_raise(ActiveRecord::ConnectionNotEstablished, "store down")
      crash_files(9, "D")

      crash_capture.import!

      expect(find_application).to have_received(:call).once
      expect(Dir.children(@dir).grep(/\.json\z/).size).to eq(9)
    end
  end
end
