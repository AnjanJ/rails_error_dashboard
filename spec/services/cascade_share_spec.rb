# frozen_string_literal: true

require "rails_helper"

# hardening-1-0-rc2/REQ-124 and REQ-131. A pattern's probability is F of N: of
# the N times the earlier error happened, the later one followed F times. It was
# the pairs of a run over the occurrences still stored, plus one for every later
# run: a cascade that happened every time went from 100% to 52% to 36% in three
# hourly runs, and one parent with twenty children gave 200%.
#
# Each case is worked out by hand and run as a host runs it: the occurrences a
# run could see are stored, the clock moves on, and detection runs.
RSpec.describe "The share a cascade pattern stores" do
  let(:detector) { RailsErrorDashboard::Services::CascadeDetector }
  let(:patterns) { RailsErrorDashboard::CascadePattern }
  let(:occurrences) { RailsErrorDashboard::ErrorOccurrence }
  let(:start) { Time.utc(2026, 12, 1) }
  let(:parent) { create(:error_log, error_type: "ShareParent", occurred_at: start) }
  let(:child) { create(:error_log, error_type: "ShareChild", occurred_at: start) }
  let(:arriving) { [] }

  # Occurrences to come: each is stored by the first run after it happened, or
  # after it was stored, when that was `late` seconds later.
  def occur(group, times, late: 0)
    times.each { |at| arriving << [ group.id, at, at + late ] }
  end

  def run(at, lookback_hours: 1)
    due, waiting = arriving.partition { |_id, _at, stored_at| stored_at <= at }
    arriving.replace(waiting)
    rows = due.map { |id, occurred_at, _| { error_log_id: id, occurred_at: occurred_at, created_at: at, updated_at: at } }
    occurrences.insert_all(rows) if rows.any?
    detect(at, lookback_hours)
  end

  # travel_to's block can't be nested, and some runs here end inside another.
  def detect(at, lookback_hours = 24)
    outer = @clock
    travel_to(@clock = at)
    detector.call(lookback_hours: lookback_hours)
  ensure
    (@clock = outer) ? travel_to(outer) : travel_back
  end

  def hourly(runs, lookback_hours: 1)
    runs.times { |index| run(start + (index + 1).hours + 5.minutes, lookback_hours: lookback_hours) }
  end

  # [ F, N, probability ], or nil when the pair isn't stored.
  def share(from = parent, to = child)
    patterns.find_by(parent_error_id: from.id, child_error_id: to.id)
            &.then { |row| [ row.frequency, row.parent_occurrences, row.cascade_probability.round(4) ] }
  end

  def every(seconds, count, from: start) = Array.new(count) { |index| from + index * seconds }

  it "is 1440 of 1440 for a parent followed every time, over 24 hourly runs (hardening-1-0-rc2/REQ-124)" do
    # The latest a child can follow, so each hour's last one falls in the next.
    occur(parent, every(60, 1440))
    occur(child, every(60, 1440).map { |at| at + 59 })

    hourly(24)

    expect(share).to eq([ 1440, 1440, 1.0 ])
  end

  it "is the same in one run and split over two (hardening-1-0-rc2/REQ-124)" do
    times = every(340, 20, from: start + 60)
    followed = times.each_with_index.select { |_, index| index % 5 < 3 }.map(&:first)
    occur(parent, times)
    occur(child, followed.map { |at| at + 10 })

    run(start + 2.hours + 5.minutes, lookback_hours: 2)
    whole = share
    patterns.delete_all
    hourly(2)

    expect(whole).to eq([ 12, 20, 0.6 ])
    expect(share).to eq(whole)
  end

  it "counts a parent occurrence once however many times the child follows it (hardening-1-0-rc2/REQ-124)" do
    times = every(300, 10, from: start + 60)
    occur(parent, times)
    # Twenty after the first parent, two after the next three.
    occur(child, (1..20).map { |second| times.first + second })
    hourly(1, lookback_hours: 24)
    expect(share).to be_nil

    occurrences.delete_all
    occur(parent, times)
    occur(child, times.first(3).flat_map { |at| [ at + 4, at + 9 ] })
    hourly(1, lookback_hours: 24)

    expect(share).to eq([ 3, 10, 0.3 ])
    # To the first of the two.
    expect(patterns.find_by(parent_error_id: parent.id, child_error_id: child.id).avg_delay_seconds).to eq(4.0)
  end

  it "is 3 of 10 after eight hourly runs that each look back 24 hours (hardening-1-0-rc2/REQ-124)" do
    times = every(300, 10, from: start + 60)
    occur(parent, times)
    occur(child, times.first(3).map { |at| at + 10 })

    hourly(8, lookback_hours: 24)

    expect(share).to eq([ 3, 10, 0.3 ])
  end

  it "finds a pair seen twice an hour, when hourly runs look back 24 hours (hardening-1-0-rc2/REQ-124)" do
    times = every(1800, 48, from: start + 300)
    occur(parent, times)
    occur(child, times.map { |at| at + 10 })

    hourly(24, lookback_hours: 24)

    expect(share).to eq([ 48, 48, 1.0 ])
  end

  it "counts the hours the parent happened alone (hardening-1-0-rc2/REQ-124)" do
    times = every(180, 200, from: start + 60)
    occur(parent, times)
    occur(child, times.last(20).map { |at| at + 10 })

    hourly(10, lookback_hours: 24)
    expect(share).to eq([ 20, 200, 0.1 ])

    # A known pattern's parent alone: N grows, F and when it was last seen don't.
    seen = patterns.sole.last_detected_at
    occur(parent, every(180, 20, from: start + 10.hours + 60))
    run(start + 11.hours + 5.minutes, lookback_hours: 24)

    expect(share).to eq([ 20, 220, 0.0909 ])
    expect(patterns.sole.last_detected_at).to eq(seen)
  end

  it "judges a parent only once five minutes have passed, so a child stored late counts (hardening-1-0-rc2/REQ-124)" do
    times = every(60, 240, from: start + 5)
    occur(parent, times)
    occur(child, times.map { |at| at + 30 }, late: 120)

    # Mid-hour runs: the newest parents' children aren't stored yet.
    4.times { |index| run(start + (index + 1).hours, lookback_hours: 24) }

    # The parents of the last five minutes wait for the next run.
    expect(share).to eq([ 235, 235, 1.0 ])
    run(start + 5.hours, lookback_hours: 24)
    expect(share).to eq([ 240, 240, 1.0 ])
  end

  it "stays the same when occurrence retention deletes what was counted (hardening-1-0-rc2/REQ-124)" do
    times = every(60, 120)
    occur(parent, times)
    occur(child, times.each_slice(2).map { |at, _| at + 10 })

    hourly(1, lookback_hours: 24)
    expect(share).to eq([ 30, 60, 0.5 ])
    RailsErrorDashboard::RetentionCleanupJob.delete_old_occurrences(start + 59.minutes)
    run(start + 2.hours + 5.minutes, lookback_hours: 24)

    expect(share).to eq([ 60, 120, 0.5 ])
  end

  describe "a run that stops half way, or overlaps another" do
    let(:third) { create(:error_log, error_type: "ShareThird", occurred_at: start) }
    let(:command) { RailsErrorDashboard::Commands::UpsertCascadePattern }

    it "counts nothing twice when a run is killed after a chunk and run again (hardening-1-0-rc2/REQ-124)" do
      times = every(300, 3, from: start + 60)
      occur(parent, times)
      occur(child, times.map { |at| at + 10 })
      occur(third, times.map { |at| at + 20 })
      stub_const("#{command}::CHUNK_SIZE", 1)
      chunks = 0
      allow(command).to receive(:call).and_wrap_original do |original, *args, **options|
        raise "killed" if (chunks += 1) == 2

        original.call(*args, **options)
      end

      expect { run(start + 1.hour) }.to raise_error("killed")
      expect(patterns.count).to eq(1)
      run(start + 1.hour + 3)

      pairs = [ [ parent, child ], [ parent, third ], [ child, third ] ]
      expect(pairs.map { |pair| share(*pair) }).to eq([ [ 3, 3, 1.0 ] ] * 3)
    end

    # Yields between what a run reads and what it stores.
    def before_storing
      allow(command).to receive(:call).and_wrap_original do |original, *args, **options|
        unless @interrupted
          @interrupted = true
          yield
        end
        original.call(*args, **options)
      end
    end

    it "leaves a pattern that another run counted meanwhile to the next run (hardening-1-0-rc2/REQ-124)" do
      times = every(60, 120)
      occur(parent, times)
      occur(child, times.map { |at| at + 10 })
      run(start + 1.hour, lookback_hours: 24)
      expect(share).to eq([ 55, 55, 1.0 ])

      before_storing { detect(start + 90.minutes) }
      run(start + 2.hours, lookback_hours: 24)
      expect(share).to eq([ 85, 85, 1.0 ])

      run(start + 2.hours + 5.minutes, lookback_hours: 24)
      expect(share).to eq([ 120, 120, 1.0 ])
    end

    it "stores a new pair once when another run found it meanwhile (hardening-1-0-rc2/REQ-124)" do
      times = every(300, 6, from: start + 60)
      occur(parent, times)
      occur(child, times.map { |at| at + 10 })

      before_storing { detect(start + 1.hour - 1) }

      expect(run(start + 1.hour, lookback_hours: 24)).to include(detected: 0, updated: 0)
      expect(share).to eq([ 6, 6, 1.0 ])
    end

    # What a run counted of a known pattern is only what came after its last
    # run: stored as a new pattern, it would be a share of nothing.
    it "stores nothing for a pattern deleted meanwhile, and starts it again next time (hardening-1-0-rc2/REQ-124)" do
      times = every(300, 24, from: start + 60)
      occur(parent, times)
      occur(child, times.first(23).map { |at| at + 10 })
      run(start + 1.hour + 5.minutes, lookback_hours: 24)
      expect(share).to eq([ 12, 12, 1.0 ])

      before_storing { patterns.delete_all }
      run(start + 2.hours + 5.minutes, lookback_hours: 24)
      expect(patterns.count).to eq(0)

      run(start + 2.hours + 6.minutes, lookback_hours: 24)
      expect(share).to eq([ 23, 24, 0.9583 ])
    end

    it "changes nothing when it runs again at once (hardening-1-0-rc2/REQ-124)" do
      times = every(300, 10, from: start + 60)
      occur(parent, times)
      occur(child, times.map { |at| at + 10 })
      at = start + 1.hour + 5.minutes
      expect(run(at, lookback_hours: 24)).to eq(detected: 1, updated: 0)
      stored = patterns.sole.attributes

      expect(run(at, lookback_hours: 24)).to eq(detected: 0, updated: 0)
      expect(patterns.sole.attributes).to eq(stored)
    end
  end

  describe "a pattern rc.2 wrote" do
    before do
      RailsErrorDashboard.configuration.enable_error_cascades = true
      create(:cascade_pattern, parent_error: parent, child_error: child, frequency: 34, cascade_probability: 2.0,
                               avg_delay_seconds: 40.0, counted_until: nil, parent_occurrences: 0, last_detected_at: start - 1.day)
    end

    after { RailsErrorDashboard.reset_configuration! }

    it "is not shown, and is started again once detection finds the pair (hardening-1-0-rc2/REQ-124)" do
      expect(parent.error_cascades).to eq(parents: [], children: [])
      expect(child.error_cascades).to eq(parents: [], children: [])

      times = every(300, 3, from: start + 60)
      occur(parent, times)
      occur(child, times.map { |at| at + 10 })
      expect(run(start + 1.hour)).to eq(detected: 1, updated: 0)

      expect(share).to eq([ 3, 3, 1.0 ])
      expect(parent.error_cascades[:children]).to match([ include(error: child, frequency: 3, parent_occurrences: 3,
                                                                  probability: 1.0, avg_delay_seconds: 10.0) ])
      expect(child.error_cascades[:parents]).to match([ include(error: parent, frequency: 3, parent_occurrences: 3) ])
    end

    it "is deleted once it hasn't been found for 30 days (hardening-1-0-rc2/REQ-114)" do
      run(start + 29.days - 1)
      expect(patterns.count).to eq(1)

      run(start + 29.days + 1)
      expect(patterns.count).to eq(0)
    end

    it "is left as it is while the pair isn't found (hardening-1-0-rc2/REQ-124)" do
      occur(parent, every(300, 3, from: start + 60))

      run(start + 1.hour)

      expect(share).to eq([ 34, 0, 2.0 ])
      expect(patterns.sole.counted_until).to be_nil
    end
  end

  describe "before the migration has run" do
    before { RailsErrorDashboard.configuration.enable_error_cascades = true }
    after { RailsErrorDashboard.reset_configuration! }

    # As a process that boots on the old table: SQLite and PostgreSQL only,
    # where taking the columns away can be rolled back.
    def without_the_columns
      with_rolled_back_ddl do |connection|
        connection.remove_column(patterns.table_name, :counted_until)
        connection.remove_column(patterns.table_name, :parent_occurrences)
        connection.schema_cache.clear!
        patterns.reset_column_information
        yield
      end
    end

    def stored_pair
      times = every(300, 3, from: start + 60)
      occur(parent, times)
      occur(child, times.map { |at| at + 10 })
    end

    it "detects nothing, logs one line and hides the card's patterns (hardening-1-0-rc2/REQ-124)" do
      create(:cascade_pattern, parent_error: parent, child_error: child, cascade_probability: 0.9)
      stored_pair
      errors = []
      infos = []
      allow(Rails.logger).to receive(:error) { |line| errors << line }
      allow(Rails.logger).to receive(:info) { |line| infos << line }

      without_the_columns do
        before = patterns.pluck(:frequency, :cascade_probability, :last_detected_at)
        occurrences.insert_all(arriving.map { |id, at, _| { error_log_id: id, occurred_at: at, created_at: at, updated_at: at } })
        result = travel_to(start + 1.hour) { RailsErrorDashboard::CascadeDetectionJob.perform_now }

        expect(result).to include(detected: 0, updated: 0, skipped: /db:migrate/)
        expect(patterns.pluck(:frequency, :cascade_probability, :last_detected_at)).to eq(before)
        expect(parent.error_cascades).to eq(parents: [], children: [])
      end

      expect(errors.grep(/cascade/i)).to match([ /\A\[RailsErrorDashboard\] Cascade detection skipped: .*db:migrate/ ])
      expect(infos.grep(/cascade detection:/i)).to be_empty
    end

    it "touches neither table, on every database (hardening-1-0-rc2/REQ-124)" do
      create(:cascade_pattern, parent_error: parent, child_error: child, cascade_probability: 0.9)
      stub_column_names(patterns, without: %w[parent_occurrences counted_until])
      statements = []
      recorder = ->(*, payload) { statements << payload[:sql] if payload[:sql].match?(/cascade_patterns|error_occurrences/) && payload[:name] != "SCHEMA" }

      result = ActiveSupport::Notifications.subscribed(recorder, "sql.active_record") do
        [ detector.call(lookback_hours: 24), parent.error_cascades ]
      end

      expect(result).to match([ include(detected: 0, updated: 0), { parents: [], children: [] } ])
      expect(statements).to eq([])
    end
  end

  # hardening-1-0-rc2/REQ-131. An error that happens all the time follows
  # everything: 65,182 of the 65,791 pairs of one hour of unrelated errors were
  # followed at least half the time.
  describe "the pairs it stores" do
    it "stores the one real cascade among random errors (hardening-1-0-rc2/REQ-131)" do
      random = Random.new(131)
      groups = Array.new(20) { |index| create(:error_log, error_type: "RandomError#{index}", occurred_at: start) }
      4_000.times { occur(groups.sample(random: random), [ start + random.rand(4 * 3600.0).round(6) ]) }
      planted = every(360, 40, from: start + 7)
      occur(parent, planted)
      occur(child, planted.map { |at| at + 2 })

      hourly(4)

      expect(share).to eq([ 40, 40, 1.0 ])
      noise = patterns.where.not(id: patterns.find_by(parent_error_id: parent.id, child_error_id: child.id).id)
      # Without the rule, hundreds of the 420 pairs.
      expect(noise.count).to be <= 1
    end

    # e = N * q and q = 1 - exp(-B * 60 / 3600). With the child ten times in
    # the hour, a parent it followed every time needs five: 4 is under
    # 0.61 + 5 * 0.72 = 4.22, and 5 is over 0.77 + 5 * 0.81 = 4.80.
    { 4 => nil, 5 => [ 5, 5, 1.0 ] }.each do |followed, stored|
      it "#{stored ? 'stores' : 'leaves out'} a pair seen #{followed} times when its child happened ten times in the hour (hardening-1-0-rc2/REQ-131)" do
        times = every(300, followed, from: start + 60)
        occur(parent, times)
        occur(child, times.map { |at| at + 10 })
        # Alone, minutes away from any parent.
        occur(child, every(120, 10 - followed, from: start + 40.minutes))

        hourly(1)

        expect(share).to eq(stored)
      end
    end

    it "judges how often the child happens over the whole lookback (hardening-1-0-rc2/REQ-131)" do
      times = every(300, 4, from: start + 60)
      occur(parent, times)
      occur(child, times.map { |at| at + 10 })
      occur(child, every(120, 6, from: start + 40.minutes))

      # Ten times in 24 hours is rare, so four sightings are enough.
      hourly(1, lookback_hours: 24)

      expect(share).to eq([ 4, 4, 1.0 ])
    end

    it "keeps counting a known pattern that chance would now explain (hardening-1-0-rc2/REQ-131)" do
      create(:cascade_pattern, parent_error: parent, child_error: child, frequency: 6, parent_occurrences: 8,
                               cascade_probability: 0.75, counted_until: start)
      times = every(600, 2, from: start + 60)
      occur(parent, times)
      occur(child, [ times.first + 10, *every(20, 60, from: start + 30.minutes) ])

      hourly(1)

      expect(share).to eq([ 7, 10, 0.7 ])
    end
  end

  it "writes a chunk of patterns in one statement (hardening-1-0-rc2/REQ-124)" do
    children = Array.new(6) { |index| create(:error_log, error_type: "BulkChild#{index}", occurred_at: start) }
    times = every(300, 3, from: start + 60)
    occur(parent, times)
    children.each { |group| occur(group, times.map { |at| at + 5 }) }
    writes = 0
    counter = ->(*, payload) { writes += 1 if payload[:sql].match?(/\A\s*(INSERT|UPDATE).*cascade_patterns/mi) }

    result = ActiveSupport::Notifications.subscribed(counter, "sql.active_record") { run(start + 1.hour) }

    expect(result).to eq(detected: 6, updated: 0)
    expect(writes).to eq(1)
  end
end
