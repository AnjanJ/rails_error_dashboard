# frozen_string_literal: true

require "rails_helper"

RSpec.describe RailsErrorDashboard::Queries::ErrorsList do
  describe ".call" do
    let!(:error1) { create(:error_log, error_type: "NoMethodError", platform: "iOS", occurred_at: 1.hour.ago) }
    let!(:error2) { create(:error_log, error_type: "ArgumentError", platform: "Android", occurred_at: 2.hours.ago) }
    let!(:error3) { create(:error_log, error_type: "NoMethodError", platform: "API", occurred_at: 3.hours.ago) }
    let!(:resolved_error) { create(:error_log, :resolved, occurred_at: 4.hours.ago) }

    context "with no filters" do
      it "returns only unresolved errors by default" do
        result = described_class.call

        expect(result.count).to eq(3)
        expect(result).not_to include(resolved_error)
      end

      it "orders by occurred_at descending" do
        result = described_class.call

        expect(result.first).to eq(error1)
        expect(result.last).to eq(error3)
      end

      it "returns ActiveRecord relation" do
        result = described_class.call

        expect(result).to be_a(ActiveRecord::Relation)
      end
    end

    describe "filtering by severity" do
      let!(:builtin_critical) { create(:error_log, error_type: "SecurityError") }
      let!(:custom_critical)  { create(:error_log, error_type: "CustomPaymentError") }
      let!(:demoted)          { create(:error_log, error_type: "NoMethodError") }
      let!(:plain_low)        { create(:error_log, error_type: "SomethingElseError") }

      before do
        RailsErrorDashboard.configuration.custom_severity_rules = {
          "CustomPaymentError" => :critical,
          "NoMethodError" => "low"
        }
      end

      after { RailsErrorDashboard.reset_configuration! }

      # The filter used the bare built-in constants: a type a custom rule made
      # critical showed under "low", and a demoted built-in type under "high".
      it "honours custom_severity_rules for a level" do
        critical = described_class.call(severity: "critical")
        expect(critical).to include(builtin_critical, custom_critical)
        expect(critical).not_to include(demoted, plain_low)
        expect(described_class.call(severity: "high")).not_to include(demoted)
      end

      it "treats low as everything the classifier calls low, custom rules included" do
        low = described_class.call(severity: "low")
        expect(low).to include(demoted, plain_low)
        expect(low).not_to include(builtin_critical, custom_critical)
      end

      it "agrees with the classifier for every row" do
        %w[critical high medium low].each do |level|
          described_class.call(severity: level).each do |row|
            expect(RailsErrorDashboard::Services::SeverityClassifier.classify(row.error_type)).to eq(level.to_sym)
          end
        end
      end
    end

    describe "filtering by error_type" do
      it "filters by NoMethodError" do
        result = described_class.call(error_type: "NoMethodError")

        expect(result.count).to eq(2)
        expect(result).to include(error1, error3)
      end

      it "filters by ArgumentError" do
        result = described_class.call(error_type: "ArgumentError")

        expect(result.count).to eq(1)
        expect(result).to include(error2)
      end

      it "returns empty when no matches" do
        result = described_class.call(error_type: "TypeError")

        expect(result.count).to eq(0)
      end
    end

    describe "filtering by resolved status" do
      it "filters unresolved errors with string 'true'" do
        result = described_class.call(unresolved: "true")

        expect(result.count).to eq(3)
        expect(result).not_to include(resolved_error)
      end

      it "filters unresolved errors with boolean true" do
        result = described_class.call(unresolved: true)

        expect(result.count).to eq(3)
        expect(result).not_to include(resolved_error)
      end

      it "filters unresolved errors with string '1'" do
        result = described_class.call(unresolved: "1")

        expect(result.count).to eq(3)
        expect(result).not_to include(resolved_error)
      end

      it "shows all errors when unresolved is false" do
        result = described_class.call(unresolved: false)

        expect(result.count).to eq(4)
      end

      it "shows all errors when unresolved is string 'false'" do
        result = described_class.call(unresolved: "false")

        expect(result.count).to eq(4)
      end

      it "shows all errors when unresolved is string '0'" do
        result = described_class.call(unresolved: "0")

        expect(result.count).to eq(4)
      end

      it "shows only unresolved errors when unresolved is not provided (default)" do
        result = described_class.call

        expect(result.count).to eq(3)
        expect(result).not_to include(resolved_error)
      end

      it "shows only unresolved errors when unresolved is nil" do
        result = described_class.call(unresolved: nil)

        expect(result.count).to eq(3)
        expect(result).not_to include(resolved_error)
      end

      it "shows only unresolved errors when unresolved is empty string" do
        result = described_class.call(unresolved: "")

        expect(result.count).to eq(3)
        expect(result).not_to include(resolved_error)
      end
    end

    describe "filtering by platform" do
      it "filters by iOS platform" do
        result = described_class.call(platform: "iOS")

        expect(result.count).to eq(1)
        expect(result).to include(error1)
      end

      it "filters by Android platform" do
        result = described_class.call(platform: "Android")

        expect(result.count).to eq(1)
        expect(result).to include(error2)
      end

      it "filters by API platform" do
        result = described_class.call(platform: "API")

        expect(result.count).to eq(1)
        expect(result).to include(error3)
      end
    end

    describe ".search_count", :search_matches do
      let(:application) { create(:application) }

      # A COUNT over every match recomputes to_tsvector (or LIKE) for the whole
      # table. The order goes too: sorting first would read every match.
      it "counts in one statement that stops at 1,001 rows (hardening-1-0-rc2/REQ-117)" do
        create_search_matches(3, application: application)
        query = described_class.call(search: "needle", sort_by: "occurrence_count")

        result = nil
        counts = group_counts { result = described_class.search_count(query) }

        expect(result).to eq(3)
        expect(counts.map { |count| count[:limit] }).to eq([ 1_001 ])
        expect(counts.first[:sql]).not_to match(/ORDER BY/i)
      end

      it "answers one more than the cap for any number of matches above it (hardening-1-0-rc2/REQ-117)" do
        stub_const("#{described_class}::SEARCH_COUNT_CAP", 5)
        create_search_matches(9, application: application)

        expect(described_class.search_count(described_class.call(search: "needle"))).to eq(6)
      end
    end

    describe "filtering by search" do
      let!(:searchable_error) { create(:error_log, message: "User not found in database", occurred_at: 30.minutes.ago) }

      it "searches in error message" do
        result = described_class.call(search: "not found")

        expect(result).to include(searchable_error)
      end

      it "is case insensitive" do
        result = described_class.call(search: "USER NOT FOUND")

        expect(result).to include(searchable_error)
      end

      it "performs partial matching" do
        result = described_class.call(search: "database")

        expect(result).to include(searchable_error)
      end

      it "returns empty when no matches" do
        result = described_class.call(search: "xyz123nonexistent")

        expect(result.count).to eq(0)
      end

      # With a separate error database, the main database can use another
      # adapter. The search has to follow RED's own connection, or it sends
      # PostgreSQL full-text SQL to SQLite/MySQL (or skips PostgreSQL's index).
      it "chooses its SQL from RED's connection, not the main database's" do
        red_connection = RailsErrorDashboard::ErrorLogsRecord.connection
        other = red_connection.adapter_name.downcase == "postgresql" ? "SQLite" : "PostgreSQL"
        main_connection = SimpleDelegator.new(red_connection)
        main_connection.define_singleton_method(:adapter_name) { other }
        allow(RailsErrorDashboard::ErrorLogsRecord).to receive(:connection).and_return(red_connection)
        allow(ActiveRecord::Base).to receive(:connection).and_return(main_connection)

        expect(described_class.call(search: "not found").to_a).to include(searchable_error)
      end

      # LIKE treats % and _ as wildcards. A search for them has to find the
      # literal character, not everything. (The PostgreSQL branch uses full-text
      # search and has no wildcards to escape.)
      context "with LIKE wildcards in the search term", unless: ActiveRecord::Base.connection.adapter_name.downcase == "postgresql" do
        let!(:snake) { create(:error_log, message: "undefined snake_case", error_type: "AlphaError", backtrace: "a.rb:1") }
        let!(:snakex) { create(:error_log, message: "undefined snakeXcase", error_type: "BetaError", backtrace: "b.rb:1") }
        let!(:percent) { create(:error_log, message: "100% done", error_type: "GammaError", backtrace: "c.rb:1") }
        let!(:plain) { create(:error_log, message: "plain", error_type: "DeltaError", backtrace: "d.rb:1") }
        let!(:bang) { create(:error_log, message: "save! failed", error_type: "EpsilonError", backtrace: "e.rb:1") }

        def found(term)
          described_class.call(search: term).where(id: [ snake, snakex, percent, plain, bang ].map(&:id)).to_a
        end

        it "matches an underscore literally" do
          expect(found("snake_case")).to contain_exactly(snake)
        end

        it "finds only rows containing a literal percent sign" do
          expect(found("%")).to contain_exactly(percent)
        end

        it "finds only rows containing a literal underscore" do
          expect(found("_")).to contain_exactly(snake)
        end

        it "finds the escape character itself literally" do
          expect(found("save!")).to contain_exactly(bang)
          expect(found("!")).to contain_exactly(bang)
        end

        it "does not raise for a backslash, a quote or a trailing escape character" do
          [ "\\", "a\\", "'", "100%!", "!%_" ].each do |term|
            expect { found(term) }.not_to raise_error
          end
        end

        it "is still case-insensitive and still searches type and backtrace" do
          expect(found("SNAKE_CASE")).to contain_exactly(snake)
          expect(found("gammaerror")).to contain_exactly(percent)
          expect(found("d.rb")).to contain_exactly(plain)
        end
      end
    end

    describe "combining multiple filters" do
      it "combines error_type and platform" do
        result = described_class.call(
          error_type: "NoMethodError",
          platform: "iOS"
        )

        expect(result.count).to eq(1)
        expect(result).to include(error1)
      end

      it "combines platform and unresolved" do
        result = described_class.call(
          platform: "iOS",
          unresolved: true
        )

        expect(result.count).to eq(1)
        expect(result).to include(error1)
      end

      it "combines all filters" do
        result = described_class.call(
          error_type: "NoMethodError",
          platform: "iOS",
          unresolved: true
        )

        expect(result.count).to eq(1)
        expect(result).to include(error1)
      end

      it "returns empty when filters don't match" do
        result = described_class.call(
          error_type: "ArgumentError",
          platform: "iOS"
        )

        expect(result.count).to eq(0)
      end
    end

    describe "filtering by muted status" do
      let!(:muted_error) { create(:error_log, occurred_at: 30.minutes.ago).tap { |e| e.update!(muted: true, muted_at: Time.current) } }

      it "includes muted errors by default" do
        result = described_class.call

        expect(result).to include(muted_error)
      end

      it "excludes muted errors with hide_muted string '1'" do
        result = described_class.call(hide_muted: "1")

        expect(result).not_to include(muted_error)
        expect(result).to include(error1, error2, error3)
      end

      it "excludes muted errors with hide_muted boolean true" do
        result = described_class.call(hide_muted: true)

        expect(result).not_to include(muted_error)
      end

      it "includes muted errors when hide_muted is '0'" do
        result = described_class.call(hide_muted: "0")

        expect(result).to include(muted_error)
      end

      it "combines hide_muted with other filters" do
        result = described_class.call(hide_muted: "1", error_type: "NoMethodError")

        expect(result).not_to include(muted_error)
        expect(result).to include(error1, error3)
      end
    end

    describe "with empty filters hash" do
      it "returns only unresolved errors by default" do
        result = described_class.call({})

        expect(result.count).to eq(3)
        expect(result).not_to include(resolved_error)
      end
    end

    describe "chainable result" do
      it "can be chained with additional scopes" do
        result = described_class.call(error_type: "NoMethodError")
                                .limit(1)

        expect(result.count).to eq(1)
      end

      it "can be paginated" do
        result = described_class.call.offset(1).limit(2)

        expect(result.count).to eq(2)
      end
    end
  end

  describe "environment filter" do
    let!(:staging) { create(:error_log, environment: "staging") }
    let!(:production) { create(:error_log, environment: "production") }

    it "filters to the given environment" do
      result = described_class.call(environment: "staging")
      expect(result).to include(staging)
      expect(result).not_to include(production)
    end

    it "ignores a blank environment" do
      expect(described_class.call(environment: "")).to include(staging, production)
    end

    it "ignores the filter when the column is not migrated yet" do
      stub_column_names(RailsErrorDashboard::ErrorLog, without: %w[environment])

      expect(described_class.call(environment: "staging")).to include(staging, production)
    end
  end

  # hardening-1-0-rc2/REQ-96. The list reads each row's application only while
  # it has an Application column, and never reads a row's user.
  describe "what it preloads" do
    it "is nothing: the caller preloads what it reads" do
      expect(described_class.call({}).includes_values).to eq([])
      expect(described_class.call(search: "boom").includes_values).to eq([])
    end
  end
end
