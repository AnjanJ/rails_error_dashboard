# frozen_string_literal: true

require "rails_helper"

RSpec.describe RailsErrorDashboard::Queries::CoOccurringErrors do
  describe ".call" do
    let(:error_a) { create(:error_log, error_type: "NoMethodError") }
    let(:error_b) { create(:error_log, error_type: "ArgumentError") }
    let(:error_c) { create(:error_log, error_type: "RuntimeError") }
    let(:center_time) { Time.current }

    it "returns empty array if error not found" do
      result = described_class.call(error_log_id: 99999)
      expect(result).to eq([])
    end

    it "returns empty array if no occurrences exist" do
      result = described_class.call(error_log_id: error_a.id)
      expect(result).to eq([])
    end

    it "finds errors that occur together" do
      # Create 3 occurrences of error_a
      create(:error_occurrence, error_log: error_a, occurred_at: center_time)
      create(:error_occurrence, error_log: error_a, occurred_at: center_time + 1.hour)
      create(:error_occurrence, error_log: error_a, occurred_at: center_time + 2.hours)

      # Create error_b occurrences near error_a
      create(:error_occurrence, error_log: error_b, occurred_at: center_time + 2.minutes)
      create(:error_occurrence, error_log: error_b, occurred_at: center_time + 1.hour + 3.minutes)

      result = described_class.call(error_log_id: error_a.id, min_frequency: 2)

      expect(result.size).to eq(1)
      expect(result.first[:error]).to eq(error_b)
      expect(result.first[:frequency]).to eq(2)
    end

    it "respects window_minutes parameter" do
      create(:error_occurrence, error_log: error_a, occurred_at: center_time)

      # Within 5 minutes
      create(:error_occurrence, error_log: error_b, occurred_at: center_time + 3.minutes)

      # Beyond 5 minutes
      create(:error_occurrence, error_log: error_c, occurred_at: center_time + 8.minutes)

      result = described_class.call(error_log_id: error_a.id, window_minutes: 5, min_frequency: 1)

      error_ids = result.map { |r| r[:error].id }
      expect(error_ids).to include(error_b.id)
      expect(error_ids).not_to include(error_c.id)
    end

    it "respects min_frequency parameter" do
      # Create 2 occurrences of error_a
      create(:error_occurrence, error_log: error_a, occurred_at: center_time)
      create(:error_occurrence, error_log: error_a, occurred_at: center_time + 1.hour)

      # error_b occurs twice with error_a
      create(:error_occurrence, error_log: error_b, occurred_at: center_time + 1.minute)
      create(:error_occurrence, error_log: error_b, occurred_at: center_time + 1.hour + 1.minute)

      # error_c occurs only once
      create(:error_occurrence, error_log: error_c, occurred_at: center_time + 2.minutes)

      result = described_class.call(error_log_id: error_a.id, min_frequency: 2)

      error_ids = result.map { |r| r[:error].id }
      expect(error_ids).to include(error_b.id)
      expect(error_ids).not_to include(error_c.id)
    end

    it "sorts results by frequency descending" do
      create(:error_occurrence, error_log: error_a, occurred_at: center_time)
      create(:error_occurrence, error_log: error_a, occurred_at: center_time + 1.hour)
      create(:error_occurrence, error_log: error_a, occurred_at: center_time + 2.hours)

      # error_b occurs 3 times
      create(:error_occurrence, error_log: error_b, occurred_at: center_time + 1.minute)
      create(:error_occurrence, error_log: error_b, occurred_at: center_time + 1.hour + 1.minute)
      create(:error_occurrence, error_log: error_b, occurred_at: center_time + 2.hours + 1.minute)

      # error_c occurs 2 times
      create(:error_occurrence, error_log: error_c, occurred_at: center_time + 2.minutes)
      create(:error_occurrence, error_log: error_c, occurred_at: center_time + 1.hour + 2.minutes)

      result = described_class.call(error_log_id: error_a.id, min_frequency: 1)

      expect(result.first[:error]).to eq(error_b)
      expect(result.first[:frequency]).to eq(3)
      expect(result.second[:error]).to eq(error_c)
      expect(result.second[:frequency]).to eq(2)
    end

    it "calculates average delay correctly" do
      create(:error_occurrence, error_log: error_a, occurred_at: center_time)
      create(:error_occurrence, error_log: error_a, occurred_at: center_time + 1.hour)

      # error_b occurs 2 minutes after first, 3 minutes after second
      create(:error_occurrence, error_log: error_b, occurred_at: center_time + 2.minutes)
      create(:error_occurrence, error_log: error_b, occurred_at: center_time + 1.hour + 3.minutes)

      result = described_class.call(error_log_id: error_a.id, min_frequency: 2)

      # Average delay should be (120 + 180) / 2 = 150 seconds
      expect(result.first[:avg_delay_seconds]).to be_within(1).of(150)
    end

    it "respects limit parameter" do
      create(:error_occurrence, error_log: error_a, occurred_at: center_time)

      # Create 5 different co-occurring errors
      errors = 5.times.map { create(:error_log) }
      errors.each do |error|
        create(:error_occurrence, error_log: error, occurred_at: center_time + 1.minute)
      end

      result = described_class.call(error_log_id: error_a.id, limit: 3, min_frequency: 1)

      expect(result.size).to eq(3)
    end

    # hardening-1-0-rc2/REQ-111: every frequent neighbour was loaded in full,
    # backtrace included, to show a handful (3,341 rows, +68 MB).
    describe "which neighbours it loads (hardening-1-0-rc2/REQ-111)" do
      # Neighbours of one occurrence of error_a, `frequencies[i]` occurrences
      # each. Neighbour 0 has the newest occurrence, then 1, and so on: the
      # order the query meets them in, which is what it ranks from.
      def neighbours_of_error_a(frequencies)
        create(:error_occurrence, error_log: error_a, occurred_at: center_time)
        frequencies.each_with_index.map do |frequency, i|
          error = create(:error_log, error_type: "Neighbour#{i}")
          rows = Array.new(frequency) do |n|
            { error_log_id: error.id, occurred_at: center_time + 100.seconds - i.seconds - (n * 60).seconds,
              created_at: center_time, updated_at: center_time }
          end
          RailsErrorDashboard::ErrorOccurrence.insert_all(rows)
          error
        end
      end

      # ErrorLog records built on this thread while the block runs.
      def error_logs_built
        built = 0
        measuring = Thread.current
        counter = lambda do |_name, _start, _finish, _id, payload|
          next unless Thread.current.equal?(measuring) && payload[:class_name] == "RailsErrorDashboard::ErrorLog"

          built += payload[:record_count]
        end
        ActiveSupport::Notifications.subscribed(counter, "instantiation.active_record") { yield }
        built
      end

      it "returns the same neighbours in the same order, ties included, with more of them than it shows" do
        # 30 neighbours seen 1 to 4 times: ties at every frequency, and at the cut.
        frequencies = Array.new(30) { |i| 1 + ((i * 7) % 4) }
        neighbours = neighbours_of_error_a(frequencies)
        ranked = neighbours.zip(frequencies).select { |_error, frequency| frequency >= 2 }.sort_by { |_error, frequency| -frequency }

        [ 5, 10, 100 ].each do |limit|
          result = described_class.call(error_log_id: error_a.id, limit: limit)

          expect(result.map { |r| [ r[:error], r[:frequency] ] }).to eq(ranked.first(limit))
        end
        shown = described_class.call(error_log_id: error_a.id, limit: 1).first
        first = neighbours.index(shown[:error])
        # Its occurrences are a minute apart, the newest 100 - first seconds after error_a's.
        expect(shown[:avg_delay_seconds]).to eq(100.0 - first - 90)
        expect(shown[:error].backtrace).to eq(neighbours[first].backtrace)
      end

      it "loads the errors it returns and no others, however many are frequent" do
        neighbours_of_error_a([ 2 ] * 12)
        expect(error_logs_built { expect(described_class.call(error_log_id: error_a.id, limit: 5).size).to eq(5) }).to eq(5)

        neighbours_of_error_a([ 2 ] * 30)
        expect(error_logs_built { expect(described_class.call(error_log_id: error_a.id, limit: 5).size).to eq(5) }).to eq(5)
      end
    end

    # audit-fixes-0-16-0/REQ-2: this renders on every error page while the
    # feature is on. It ran one window query per lifetime occurrence, so an
    # error with 50k occurrences meant 50k queries on a host request thread.
    describe "query count" do
      def occurrences_for(error, count, from:)
        rows = Array.new(count) do |i|
          { error_log_id: error.id, occurred_at: from + (i * 10).minutes, created_at: Time.current, updated_at: Time.current }
        end
        RailsErrorDashboard::ErrorOccurrence.insert_all(rows)
      end

      def queries_during
        count = 0
        counter = lambda do |_name, _start, _finish, _id, payload|
          count += 1 unless payload[:name] == "SCHEMA" || payload[:sql].match?(/\A\s*(BEGIN|COMMIT|ROLLBACK|SAVEPOINT|RELEASE)/i)
        end
        ActiveSupport::Notifications.subscribed(counter, "sql.active_record") { yield }
        count
      end

      it "does not grow with the number of occurrences" do
        occurrences_for(error_a, 20, from: center_time - 1.day)
        occurrences_for(error_b, 20, from: center_time - 1.day + 1.minute)
        few = queries_during { described_class.call(error_log_id: error_a.id, min_frequency: 1) }

        occurrences_for(error_a, 580, from: center_time - 10.days)
        many = queries_during { described_class.call(error_log_id: error_a.id, min_frequency: 1) }

        expect(many).to eq(few)
      end

      it "still finds a recent co-occurrence when the error has more than 500 occurrences" do
        occurrences_for(error_a, 600, from: center_time - 10.days)
        create(:error_occurrence, error_log: error_a, occurred_at: center_time)
        create(:error_occurrence, error_log: error_b, occurred_at: center_time + 1.minute)

        result = described_class.call(error_log_id: error_a.id, min_frequency: 1)

        expect(result.map { |r| r[:error].id }).to include(error_b.id)
      end
    end
  end
end
