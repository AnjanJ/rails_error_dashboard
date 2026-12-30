# frozen_string_literal: true

require 'rails_helper'

RSpec.describe RailsErrorDashboard::Services::CascadeDetector do
  describe ".call" do
    let(:parent_error) { create(:error_log, error_type: "DatabaseError") }
    let(:child_error) { create(:error_log, error_type: "NoMethodError") }
    let(:unrelated_error) { create(:error_log, error_type: "UnrelatedError") }

    before do
      # Create a cascade pattern: parent_error → child_error
      # Parent error occurs, then child error 30 seconds later (within 60s window)
      base_time = 2.hours.ago

      # Create 5 cascades (parent → child within 60s)
      5.times do |i|
        parent_time = base_time + (i * 10.minutes)
        child_time = parent_time + 30.seconds

        create(:error_occurrence, error_log: parent_error, occurred_at: parent_time)
        create(:error_occurrence, error_log: child_error, occurred_at: child_time)
      end

      # Create some unrelated occurrences (outside 60s window)
      create(:error_occurrence, error_log: unrelated_error, occurred_at: base_time + 2.minutes)
    end

    it "detects cascade patterns" do
      result = described_class.call(lookback_hours: 24)

      expect(result[:detected]).to be > 0
    end

    it "returns detected and updated counts" do
      result = described_class.call(lookback_hours: 24)

      expect(result).to have_key(:detected)
      expect(result).to have_key(:updated)
      expect(result[:detected]).to be_a(Integer)
      expect(result[:updated]).to be_a(Integer)
    end

    it "creates cascade pattern for frequent cascades" do
      expect {
        described_class.call(lookback_hours: 24)
      }.to change { RailsErrorDashboard::CascadePattern.count }

      pattern = RailsErrorDashboard::CascadePattern.find_by(
        parent_error: parent_error,
        child_error: child_error
      )

      expect(pattern).to be_present
      expect(pattern.frequency).to be >= 3
    end

    it "calculates average delay" do
      described_class.call(lookback_hours: 24)

      pattern = RailsErrorDashboard::CascadePattern.find_by(
        parent_error: parent_error,
        child_error: child_error
      )

      expect(pattern.avg_delay_seconds).to be_within(5).of(30.0)
    end

    it "does not create patterns for infrequent cascades" do
      # Create only 2 occurrences (below MIN_CASCADE_FREQUENCY of 3)
      infrequent_parent = create(:error_log, error_type: "InfrequentParent")
      infrequent_child = create(:error_log, error_type: "InfrequentChild")

      2.times do |i|
        parent_time = 1.hour.ago + (i * 10.minutes)
        child_time = parent_time + 15.seconds

        create(:error_occurrence, error_log: infrequent_parent, occurred_at: parent_time)
        create(:error_occurrence, error_log: infrequent_child, occurred_at: child_time)
      end

      described_class.call(lookback_hours: 24)

      pattern = RailsErrorDashboard::CascadePattern.find_by(
        parent_error: infrequent_parent,
        child_error: infrequent_child
      )

      expect(pattern).to be_nil
    end

    it "does not create patterns for errors outside detection window" do
      # Create occurrences 2 minutes apart (outside 60s window)
      distant_parent = create(:error_log, error_type: "DistantParent")
      distant_child = create(:error_log, error_type: "DistantChild")

      5.times do |i|
        parent_time = 1.hour.ago + (i * 10.minutes)
        child_time = parent_time + 2.minutes

        create(:error_occurrence, error_log: distant_parent, occurred_at: parent_time)
        create(:error_occurrence, error_log: distant_child, occurred_at: child_time)
      end

      described_class.call(lookback_hours: 24)

      pattern = RailsErrorDashboard::CascadePattern.find_by(
        parent_error: distant_parent,
        child_error: distant_child
      )

      expect(pattern).to be_nil
    end

    it "updates existing patterns on subsequent runs" do
      # First run - creates pattern
      described_class.call(lookback_hours: 24)

      pattern = RailsErrorDashboard::CascadePattern.find_by(
        parent_error: parent_error,
        child_error: child_error
      )
      initial_frequency = pattern.frequency

      # Create more cascades, an hour later
      travel 1.hour
      3.times do |i|
        parent_time = 30.minutes.ago + (i * 5.minutes)
        child_time = parent_time + 25.seconds

        create(:error_occurrence, error_log: parent_error, occurred_at: parent_time)
        create(:error_occurrence, error_log: child_error, occurred_at: child_time)
      end

      # Second run - updates pattern
      result = described_class.call(lookback_hours: 24)

      expect(result[:updated]).to be > 0

      pattern.reload
      expect([ initial_frequency, pattern.frequency, pattern.parent_occurrences ]).to eq([ 5, 8, 8 ])
    end

    it "calculates probability for detected patterns" do
      described_class.call(lookback_hours: 24)

      pattern = RailsErrorDashboard::CascadePattern.find_by(
        parent_error: parent_error,
        child_error: child_error
      )

      expect(pattern.cascade_probability).to be_present
      expect(pattern.cascade_probability).to be_between(0.0, 1.0)
    end

    it "sets last_detected_at timestamp" do
      described_class.call(lookback_hours: 24)

      pattern = RailsErrorDashboard::CascadePattern.find_by(
        parent_error: parent_error,
        child_error: child_error
      )

      expect(pattern.last_detected_at).to be_within(1.minute).of(Time.current)
    end

    it "respects lookback_hours parameter" do
      # Create old cascades (outside lookback window)
      old_parent = create(:error_log, error_type: "OldParent")
      old_child = create(:error_log, error_type: "OldChild")

      5.times do |i|
        parent_time = 48.hours.ago + (i * 10.minutes)
        child_time = parent_time + 30.seconds

        create(:error_occurrence, error_log: old_parent, occurred_at: parent_time)
        create(:error_occurrence, error_log: old_child, occurred_at: child_time)
      end

      # Only look back 24 hours
      described_class.call(lookback_hours: 24)

      pattern = RailsErrorDashboard::CascadePattern.find_by(
        parent_error: old_parent,
        child_error: old_child
      )

      # Should not detect old cascades
      expect(pattern).to be_nil
    end

    it "handles case with no error occurrences gracefully" do
      # Delete all occurrences
      RailsErrorDashboard::ErrorOccurrence.delete_all

      expect {
        result = described_class.call(lookback_hours: 24)
        expect(result[:detected]).to eq(0)
        expect(result[:updated]).to eq(0)
      }.not_to raise_error
    end

    it "returns zeros if CascadePattern table doesn't exist" do
      allow(RailsErrorDashboard::CascadePattern).to receive(:table_exists?).and_return(false)

      result = described_class.call(lookback_hours: 24)

      expect(result[:detected]).to eq(0)
      expect(result[:updated]).to eq(0)
    end

    it "returns zeros if ErrorOccurrence table doesn't exist" do
      allow(RailsErrorDashboard::ErrorOccurrence).to receive(:table_exists?).and_return(false)

      result = described_class.call(lookback_hours: 24)

      expect(result[:detected]).to eq(0)
      expect(result[:updated]).to eq(0)
    end

    it "reads the occurrences once an hour of the lookback, however many there are" do
      # Regression: the original implementation ran one inner SQL query per
      # parent occurrence to find children in the time window. With N
      # occurrences in the lookback window we issued N+1 queries, scaling
      # linearly with traffic. The window is read an hour at a time, and the
      # parents' occurrences are counted in the same pass.
      occurrence_reads = lambda do
        count = 0
        recorder = lambda do |*, payload|
          count += 1 if payload[:name] != "SCHEMA" && payload[:sql].match?(/\A\s*SELECT.*FROM ["`]rails_error_dashboard_error_occurrences["`]/m)
        end
        ActiveSupport::Notifications.subscribed(recorder, "sql.active_record") { described_class.call(lookback_hours: 24) }
        count
      end

      before = occurrence_reads.call
      30.times { |index| create(:error_occurrence, error_log: parent_error, occurred_at: 90.minutes.ago + index.seconds) }

      expect(before).to eq(24)
      expect(occurrence_reads.call).to eq(before)
    end

    it "treats simultaneous (same-timestamp) occurrences as not cascading" do
      # Regression for parity with the original SQL-based algorithm which
      # used `occurred_at > ?` (strictly greater). Two occurrences at the
      # exact same instant on different error_log_ids should not register
      # as a cascade pair — neither is "after" the other.
      same_time = 30.minutes.ago
      simultaneous_a = create(:error_log, error_type: "SimErrorA")
      simultaneous_b = create(:error_log, error_type: "SimErrorB")

      3.times do
        create(:error_occurrence, error_log: simultaneous_a, occurred_at: same_time)
        create(:error_occurrence, error_log: simultaneous_b, occurred_at: same_time)
      end

      RailsErrorDashboard::CascadePattern.delete_all
      described_class.call(lookback_hours: 1)

      simultaneous_pair = RailsErrorDashboard::CascadePattern.where(
        parent_error_id: simultaneous_a.id,
        child_error_id: simultaneous_b.id
      )
      expect(simultaneous_pair).to be_empty
    end
  end

  # hardening-1-0-rc2/REQ-98. Every detected pair was looked up, validated
  # against its two errors, counted and saved twice, one pair at a time. What
  # is stored must be what that stored.
  describe "the figures it stores, worked out for every pair from one read a table" do
    let(:patterns) { RailsErrorDashboard::CascadePattern }

    around { |example| travel_to(Time.utc(2026, 11, 5, 17, 30, 0)) { example.run } }

    # The child follows the parent by each delay in turn, twenty minutes apart.
    def cascade(parent, child, delays, from: 6.hours.ago)
      delays.each_with_index do |delay, index|
        at = from + (index * 20).minutes
        create(:error_occurrence, error_log: parent, occurred_at: at)
        create(:error_occurrence, error_log: child, occurred_at: at + delay.seconds)
      end
    end

    it "gives a new pair the times it was seen, the average delay and its share of the parent's occurrences" do
      parent = create(:error_log, error_type: "DatabaseError")
      child = create(:error_log, error_type: "NoMethodError")
      cascade(parent, child, [ 10, 20, 30, 40 ])
      # The parent also occurred four times with nothing after it, and twice before the lookback.
      4.times { |index| create(:error_occurrence, error_log: parent, occurred_at: 20.hours.ago + index.hours) }
      2.times { |index| create(:error_occurrence, error_log: parent, occurred_at: 30.hours.ago + index.hours) }

      expect(described_class.call(lookback_hours: 24)).to eq(detected: 1, updated: 0)

      pattern = patterns.sole
      expect(pattern).to have_attributes(parent_error_id: parent.id, child_error_id: child.id, frequency: 4,
                                         parent_occurrences: 8, avg_delay_seconds: 25.0, cascade_probability: 0.5,
                                         last_detected_at: Time.current, counted_until: 5.minutes.ago)
    end

    it "adds what it counted to a known pair, its delays to the average, and works out the share of both (hardening-1-0-rc2/REQ-124)" do
      parent = create(:error_log, error_type: "DatabaseError")
      child = create(:error_log, error_type: "NoMethodError")
      cascade(parent, child, [ 10, 20, 30 ])
      stored = create(:cascade_pattern, parent_error: parent, child_error: child, frequency: 5, avg_delay_seconds: 8.0,
                                        parent_occurrences: 9, cascade_probability: 0.556,
                                        last_detected_at: 3.days.ago, counted_until: 1.day.ago)
      # The parent alone, twice.
      2.times { |index| create(:error_occurrence, error_log: parent, occurred_at: 20.hours.ago + index.hours) }

      expect(described_class.call(lookback_hours: 24)).to eq(detected: 0, updated: 1)

      # Five times 8 seconds, and 10, 20 and 30; nine occurrences of the parent, and five.
      expect(stored.reload).to have_attributes(frequency: 8, parent_occurrences: 14, avg_delay_seconds: 12.5,
                                               last_detected_at: Time.current, counted_until: 5.minutes.ago)
      expect(stored.cascade_probability).to be_within(0.000001).of(8 / 14.0)
      expect(patterns.count).to eq(1)
    end

    it "stores for a batch of pairs what each pair stored on its own" do
      errors = Array.new(4) { |index| create(:error_log, error_type: "ChainError#{index}") }
      cascade(errors[0], errors[1], [ 5, 5, 5 ])
      cascade(errors[2], errors[3], [ 30, 40, 50, 20 ], from: 10.hours.ago)
      known = create(:cascade_pattern, parent_error: errors[2], child_error: errors[3], frequency: 2, avg_delay_seconds: 12.0,
                                       parent_occurrences: 5, counted_until: 1.day.ago)
      detections = {
        [ errors[0].id, errors[1].id ] => { frequency: 3, parent_occurrences: 3, total_delay_seconds: 15.0, counted_from: nil },
        [ errors[2].id, errors[3].id ] => { frequency: 4, parent_occurrences: 4, total_delay_seconds: 140.0,
                                            counted_from: known.reload.counted_until }
      }
      figures = %w[parent_error_id child_error_id frequency parent_occurrences avg_delay_seconds cascade_probability counted_until]

      # One pair at a time, as before, and rolled back.
      one_at_a_time = nil
      patterns.transaction do
        detections.each do |(parent_id, child_id), detected|
          RailsErrorDashboard::Commands::UpsertCascadePattern.call(
            [ { parent_error_id: parent_id, child_error_id: child_id, **detected } ], counted_until: 5.minutes.ago
          )
        end
        one_at_a_time = patterns.order(:parent_error_id).map { |pattern| pattern.attributes.slice(*figures) }
        raise ActiveRecord::Rollback
      end

      described_class.call(lookback_hours: 24)

      expect(patterns.order(:parent_error_id).map { |pattern| pattern.attributes.slice(*figures) }).to eq(one_at_a_time)
      expect(one_at_a_time.map { |row| row.values_at("frequency", "parent_occurrences") }).to eq([ [ 3, 3 ], [ 6, 9 ] ])
    end
  end

  # hardening-1-0-rc2/REQ-110. A chunk's groups are locked while it is stored.
  describe "storing the pairs a chunk at a time" do
    let(:patterns) { RailsErrorDashboard::CascadePattern }
    let(:errors) { Array.new(6) { |index| create(:error_log, error_type: "ChunkError#{index}") } }

    around { |example| travel_to(Time.utc(2026, 11, 5, 17, 30, 0)) { example.run } }

    # One parent and five children: five pairs, one of them known.
    before do
      3.times do |index|
        at = (10 + index * 10).minutes.ago
        create(:error_occurrence, error_log: errors.first, occurred_at: at)
        errors.drop(1).each { |child| create(:error_occurrence, error_log: child, occurred_at: at + 5.seconds) }
      end
      create(:cascade_pattern, parent_error: errors.first, child_error: errors.last, frequency: 8, parent_occurrences: 13,
                               counted_until: 2.hours.ago)
    end

    # What a run stores, and the groups it locks at a time.
    def run
      locked = []
      recorder = ->(*, payload) { locked << payload[:sql] if payload[:sql].match?(/\ASELECT \S+ FROM .?rails_error_dashboard_error_logs.? WHERE .* ORDER BY/) }
      result = figures = nil
      patterns.transaction(requires_new: true) do
        result = ActiveSupport::Notifications.subscribed(recorder, "sql.active_record") { described_class.call(lookback_hours: 1) }
        figures = patterns.order(:child_error_id).pluck(:parent_error_id, :child_error_id, :frequency, :parent_occurrences)
        raise ActiveRecord::Rollback
      end
      [ result, figures, locked.size ]
    end

    it "stores what one chunk stores, and locks one chunk's groups at a time (hardening-1-0-rc2/REQ-110)" do
      whole = run
      stub_const("RailsErrorDashboard::Commands::UpsertCascadePattern::CHUNK_SIZE", 2)
      chunked = run

      expect(whole).to eq([ { detected: 4, updated: 1 },
                            errors.drop(1).map { |child| [ errors.first.id, child.id, *(child == errors.last ? [ 11, 16 ] : [ 3, 3 ]) ] }, 1 ])
      expect(chunked).to eq(whole.first(2) + [ 3 ])
    end

    it "stores the other pairs when a group has been deleted since they were read (hardening-1-0-rc2/REQ-110)" do
      gone = errors.second
      allow(RailsErrorDashboard::Commands::UpsertCascadePattern).to receive(:call).and_wrap_original do |original, *args, **options|
        RailsErrorDashboard::RetentionCleanupJob.delete_with_dependents(RailsErrorDashboard::ErrorLog.where(id: gone.id))
        original.call(*args, **options)
      end

      expect(described_class.call(lookback_hours: 1)).to eq(detected: 3, updated: 1)
      expect(patterns.pluck(:child_error_id)).to match_array(errors.drop(2).map(&:id))
    end
  end

  # hardening-1-0-rc2/REQ-114. Retention isn't scheduled by the gem, so the job
  # that stores patterns deletes the hidden ones too.
  describe "the hidden patterns it deletes when it has finished" do
    let(:patterns) { RailsErrorDashboard::CascadePattern }
    let!(:hidden) { create(:cascade_pattern, cascade_probability: 0.1, last_detected_at: 31.days.ago) }

    def detected_pair
      parent = create(:error_log, error_type: "CleanupParent")
      child = create(:error_log, error_type: "CleanupChild")
      3.times do |index|
        at = (10 + index * 10).minutes.ago
        create(:error_occurrence, error_log: parent, occurred_at: at)
        create(:error_occurrence, error_log: child, occurred_at: at + 5.seconds)
      end
      [ parent, child ]
    end

    it "deletes them when it found a pair, and when it found none (hardening-1-0-rc2/REQ-114)" do
      expect(described_class.call(lookback_hours: 1)).to eq(detected: 0, updated: 0)
      expect(patterns.exists?(hidden.id)).to be(false)

      another = create(:cascade_pattern, cascade_probability: nil, last_detected_at: 31.days.ago)
      detected_pair
      expect(described_class.call(lookback_hours: 1)).to eq(detected: 1, updated: 0)
      expect(patterns.exists?(another.id)).to be(false)
    end

    it "keeps a hidden pattern this run detected again (hardening-1-0-rc2/REQ-114)" do
      parent, child = detected_pair
      # Hidden before and after.
      again = create(:cascade_pattern, parent_error: parent, child_error: child, frequency: 3, parent_occurrences: 97,
                                       cascade_probability: 0.03, counted_until: 1.day.ago, last_detected_at: 31.days.ago)

      expect(described_class.call(lookback_hours: 1)).to eq(detected: 0, updated: 1)

      expect(again.reload).to have_attributes(frequency: 6, parent_occurrences: 100)
    end

    it "returns what it detected when the delete fails, and logs it (hardening-1-0-rc2/REQ-114)" do
      detected_pair
      failed = false
      allow(patterns).to receive(:where).and_wrap_original do |original, *args|
        if args.first.to_s.include?("cascade_probability")
          failed = true
          raise ActiveRecord::StatementInvalid, "delete refused"
        end
        original.call(*args)
      end
      allow(RailsErrorDashboard::Logger).to receive(:error)

      expect(described_class.call(lookback_hours: 1)).to eq(detected: 1, updated: 0)

      expect(failed).to be(true)
      expect(RailsErrorDashboard::Logger).to have_received(:error).with(/hidden cascade patterns.*delete refused/i)
    end
  end

  # hardening-1-0-rc2/REQ-115. The window was read whole, and every delay of
  # every pair kept to be averaged at the end.
  describe "reading the window a slice at a time" do
    let(:patterns) { RailsErrorDashboard::CascadePattern }
    let(:occurrences) { RailsErrorDashboard::ErrorOccurrence }
    let(:now) { Time.utc(2026, 11, 5, 17, 30, 0) }
    # With ten-minute slices and an hour's lookback, a slice starts at each of
    # these: the window ends five minutes ago.
    let(:window_start) { now - 65.minutes }
    let(:boundaries) { Array.new(5) { |index| window_start + ((index + 1) * 10).minutes } }

    around { |example| travel_to(now) { example.run } }

    before { stub_const("#{described_class}::READ_SLICE", 10.minutes) }

    def error(name)
      create(:error_log, error_type: name)
    end

    def occur(group, *times)
      occurrences.insert_all(times.map { |at| { error_log_id: group.id, occurred_at: at, created_at: at, updated_at: at } })
    end

    def stored
      patterns.all.to_h { |row| [ [ row.parent_error_id, row.child_error_id ], [ row.frequency, row.avg_delay_seconds.round(4) ] ] }
    end

    # Counts for any pair, however often its child happens: only a new pair has
    # to be more frequent than chance (hardening-1-0-rc2/REQ-131). One sighting
    # so far, of one occurrence.
    def known_pair(parent, child, delay: 1.0)
      create(:cascade_pattern, parent_error: parent, child_error: child, frequency: 1, parent_occurrences: 1,
                               avg_delay_seconds: delay, cascade_probability: 1.0, counted_until: window_start - 1.hour)
    end

    # Every pair worked out from the definition, with no slices and no sweep:
    # [ the parent's occurrences the child followed, all of them, the average
    # delay to the first child ].
    def pairs_by_definition(ids)
      rows = occurrences.pluck(:error_log_id, :occurred_at)
      ids.permutation(2).to_h do |parent, child|
        judged = rows.select { |id, at| id == parent && at >= window_start && at < now - 5.minutes }.map(&:last)
        delays = judged.filter_map do |at|
          rows.filter_map { |id, other| other - at if id == child && other > at && other - at <= 60 }.min
        end
        [ [ parent, child ], [ delays.size, judged.size, delays.sum / delays.size ] ]
      end
    end

    it "counts a pair once when a slice starts between its parent and its child (hardening-1-0-rc2/REQ-115)" do
      parent = error("StraddleParent")
      child = error("StraddleChild")
      occur(parent, *boundaries.first(4).map { |at| at - 30.seconds })
      occur(child, *boundaries.first(4).map { |at| at + 20.seconds })

      expect(described_class.call(lookback_hours: 1)).to eq(detected: 1, updated: 0)
      expect(stored).to eq([ parent.id, child.id ] => [ 4, 50.0 ])
    end

    it "counts a pair once when both are in the overlap two slices read (hardening-1-0-rc2/REQ-115)" do
      parent = error("OverlapParent")
      child = error("OverlapChild")
      # The first parent is on the boundary itself.
      occur(parent, *boundaries.first(3).each_with_index.map { |at, index| at + (index * 10).seconds })
      occur(child, *boundaries.first(3).each_with_index.map { |at, index| at + (index * 10 + 15).seconds })

      expect(described_class.call(lookback_hours: 1)).to eq(detected: 1, updated: 0)
      expect(stored).to eq([ parent.id, child.id ] => [ 3, 15.0 ])
    end

    # The database keeps microseconds and the clock has nanoseconds: a slice's
    # end has to mean the same to the query and to the sweep.
    it "counts a parent on a slice's first microsecond once when the clock is between two (hardening-1-0-rc2/REQ-115)" do
      parent = error("MicrosecondParent")
      child = error("MicrosecondChild")
      occur(parent, *boundaries.first(3))
      occur(child, *boundaries.first(3).map { |at| at + 15.seconds })

      allow(Time).to receive(:now).and_return(now + Rational(500, 1_000_000_000))
      described_class.call(lookback_hours: 1)

      expect(stored).to eq([ parent.id, child.id ] => [ 3, 15.0 ])
    end

    it "does not pair errors at the same instant, on a slice's start or inside one (hardening-1-0-rc2/REQ-115)" do
      first = error("SameInstantA")
      second = error("SameInstantB")
      times = boundaries.first(3) + boundaries.first(3).map { |at| at + 5.minutes }
      occur(first, *times)
      occur(second, *times)

      expect(described_class.call(lookback_hours: 1)).to eq(detected: 0, updated: 0)
      expect(stored).to eq({})
    end

    it "counts a parent once, to its first child, when a slice starts among its children (hardening-1-0-rc2/REQ-124)" do
      parent = error("BusyParent")
      child = error("BusyChild")
      known_pair(parent, child, delay: 10.0)
      starts = boundaries.first(3).map { |at| at - 30.seconds }
      occur(parent, *starts)
      occur(child, *starts.flat_map { |at| (10..61).map { |second| at + second } })

      described_class.call(lookback_hours: 1)

      expect(stored).to eq([ parent.id, child.id ] => [ 4, 10.0 ])
    end

    it "counts a child at the end of the detection window, and none after it (hardening-1-0-rc2/REQ-115)" do
      parent = error("EdgeParent")
      inside = error("InsideChild")
      outside = error("OutsideChild")
      # The first pair's child is in the slice after its parent's.
      times = [ boundaries.first - Rational(1, 1_000_000), *boundaries.drop(1).first(2) ]
      occur(parent, *times)
      occur(inside, *times.map { |at| at + 60 })
      occur(outside, *times.map { |at| at + 60 + Rational(1, 1_000_000) })

      described_class.call(lookback_hours: 1)

      # The parent's: the outside child is a microsecond after the inside one too.
      expect(stored.select { |pair, _| pair.first == parent.id }).to eq([ parent.id, inside.id ] => [ 3, 60.0 ])
    end

    it "counts an occurrence dated after now once its time has come (hardening-1-0-rc2/REQ-124)" do
      parent = error("AheadParent")
      child = error("AheadChild")
      ahead = [ now + 5.minutes, now + 25.minutes, now + 45.minutes ]
      occur(parent, *ahead)
      occur(child, *ahead.map { |at| at + 10.seconds })

      expect(described_class.call(lookback_hours: 1)).to eq(detected: 0, updated: 0)
      expect(stored).to eq({})

      allow(Time).to receive(:now).and_return(now + 1.hour)
      expect(described_class.call(lookback_hours: 1)).to eq(detected: 1, updated: 0)
      expect(stored).to eq([ parent.id, child.id ] => [ 3, 10.0 ])
    end

    it "stores what one read of the window stores, and what the definition gives (hardening-1-0-rc2/REQ-115)" do
      random = Random.new(115)
      errors = Array.new(5) { |index| error("MixedError#{index}") }
      errors.each { |group| occur(group, *Array.new(80) { now - random.rand(4_200.0).round(6) }) }
      errors.permutation(2) { |parent, child| known_pair(parent, child, delay: 12.0) }

      runs = [ 10.minutes, 7.minutes, 2.hours ].map do |slice|
        stub_const("#{described_class}::READ_SLICE", slice)
        result = nil
        patterns.transaction(requires_new: true) do
          result = [ described_class.call(lookback_hours: 1),
                     patterns.all.to_h { |row| [ [ row.parent_error_id, row.child_error_id ], [ row.frequency, row.parent_occurrences, row.avg_delay_seconds ] ] } ]
          raise ActiveRecord::Rollback
        end
        result
      end

      expect(runs.map(&:first)).to eq([ { detected: 0, updated: 20 } ] * 3)
      expected = pairs_by_definition(errors.map(&:id))
      expect(expected.size).to eq(20)
      runs.map(&:last).each do |figures|
        # Each had one sighting of one occurrence, twelve seconds apart.
        counts = expected.transform_values { |followed, judged, _| [ followed + 1, judged + 1 ] }
        expect(figures.transform_values { |row| row.first(2) }).to eq(counts)
        figures.each do |pair, (frequency, _, delay)|
          followed, _, average = expected[pair]
          expect(delay).to be_within(0.001).of((followed * average + 12.0) / frequency)
        end
      end
    end

    it "holds one slice of occurrences at a time, and no list that grows with a pair's repetitions (hardening-1-0-rc2/REQ-115)", :aggregate_failures do
      # Ids no other example's rows have: the count below scans every array in
      # the process, and arrays left by earlier examples, whose errors get the
      # same low ids on SQLite, were counted as this example's rows (155
      # against 120 in the full suite on Rails 7.2, seed 42944).
      parent = create(:error_log, id: 9_000_000_001, error_type: "RepeatedParent")
      child = create(:error_log, id: 9_000_000_002, error_type: "RepeatedChild")
      # Thirty slices. One pair of errors every minute, 7.25 seconds apart: 120 rows.
      stub_const("#{described_class}::READ_SLICE", 2.minutes)
      starts = Array.new(60) { |index| window_start + index.minutes }
      occur(parent, *starts)
      occur(child, *starts.map { |at| at + 7.25 })
      ids = [ parent.id, child.id ]

      reads = []
      rows_held = []
      recorder = lambda do |*, payload|
        next unless payload[:sql].match?(/\A\s*SELECT.*occurred_at.*FROM ["`]rails_error_dashboard_error_occurrences["`]/m)

        reads << [ payload[:sql], payload[:binds] ]
        GC.start
        # Integer first: the process holds other specs' arrays too, and comparing an
        # id with one of their objects can raise.
        rows_held << ObjectSpace.each_object(Array).count { |row| row.size == 2 && row[0].is_a?(Integer) && ids.include?(row[0]) && (row[1].is_a?(String) || row[1].acts_like?(:time)) }
      end
      # Every pair's figures are held when the first chunk is stored.
      longest_list = nil
      allow(RailsErrorDashboard::Commands::UpsertCascadePattern).to receive(:call).and_wrap_original do |original, *args, **options|
        delay = ->(item) { item.is_a?(Numeric) && [ 7.25, 7_250_000 ].include?(item) }
        longest_list = ObjectSpace.each_object(Array).select { |list| list.size > 1 && list.all?(&delay) }.map(&:size).max.to_i
        original.call(*args, **options)
      end

      # As a job runs it: Rails turns the query cache on around every job, and
      # a cached read stays in memory until the job ends.
      ActiveSupport::Notifications.subscribed(recorder, "sql.active_record") do
        occurrences.cache { described_class.call(lookback_hours: 1) }
      end

      expect(stored).to eq([ parent.id, child.id ] => [ 60, 7.25 ], [ child.id, parent.id ] => [ 59, 52.75 ])
      sizes = reads.map { |sql, binds| occurrences.connection.select_all(sql, "Replay", binds).length }
      # Four rows a slice, and the two in the overlap of all but the last.
      expect(sizes).to eq([ 6 ] * 29 + [ 4 ])
      # Read so far and still in memory, as the driver returned them and as
      # plucked: a few slices, as the garbage collector leaves them, never the
      # window. A detector that kept what it read held 188 or more.
      expect(rows_held.max).to be < 120
      expect(longest_list).to be < 3
    end
  end
end
