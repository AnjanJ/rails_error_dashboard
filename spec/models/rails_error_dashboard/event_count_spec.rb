# frozen_string_literal: true

require "rails_helper"

# Storm-shed events raise occurrence_count and write no ErrorOccurrence row,
# so they have a total but no timestamp. These buckets are the timestamp: one
# row per (group, 15-minute bucket), which is what lets a window query place
# shed volume -- and, because that width divides every UTC offset in use,
# place it on the right side of a local midnight.
RSpec.describe RailsErrorDashboard::EventCount do
  let(:logs) { RailsErrorDashboard::ErrorLog }
  let(:flush) { RailsErrorDashboard::Commands::FlushStormCounts }

  before do
    RailsErrorDashboard.reset_configuration!
    RailsErrorDashboard.configuration.async_logging = false
    allow(RailsErrorDashboard::Services::ErrorBroadcaster).to receive(:available?).and_return(false)
  end

  after { RailsErrorDashboard.reset_configuration! }

  let(:group) do
    logs.create!(
      application_id: RailsErrorDashboard::Application.find_or_create_by_name("buckets").id,
      error_type: "StandardError", message: "bucketed", error_hash: SecureRandom.hex(8),
      occurrence_count: 0, occurred_at: Time.current, resolved: false
    )
  end

  describe ".bucket_for" do
    # 15 minutes, not the hour: the bucket width is shared with the PRODUCER
    # (CountBuffer), so a local midnight falls on a bucket edge in every offset
    # in use -- including +05:30 and +05:45. Rounding to the hour here undid
    # that and merged two storm events either side of midnight in Kolkata.
    # See spec/models/rails_error_dashboard/event_count_bucket_parity_spec.rb.
    it "truncates to the shared 15-minute bucket, so writer and reader agree" do
      expect(described_class.bucket_for(Time.utc(2026, 9, 19, 13, 47, 12)))
        .to eq(Time.utc(2026, 9, 19, 13, 45, 0))
    end
  end

  describe ".accumulate" do
    it "creates the bucket on first write and adds to it afterwards" do
      at = Time.utc(2026, 9, 19, 13, 30)

      described_class.accumulate(error_log_id: group.id, bucket_at: at, count: 5)
      described_class.accumulate(error_log_id: group.id, bucket_at: at + 5.minutes, count: 3)

      bucket = described_class.sole
      expect(bucket.bucket_at.utc).to eq(Time.utc(2026, 9, 19, 13, 30))
      expect(bucket.count).to eq(8)
    end

    it "keeps separate buckets for separate quarter hours" do
      described_class.accumulate(error_log_id: group.id, bucket_at: Time.utc(2026, 9, 19, 13, 5), count: 2)
      described_class.accumulate(error_log_id: group.id, bucket_at: Time.utc(2026, 9, 19, 13, 20), count: 4)

      expect(described_class.order(:bucket_at).pluck(:count)).to eq([ 2, 4 ])
    end

    it "ignores a non-positive count" do
      expect(described_class.accumulate(error_log_id: group.id, bucket_at: Time.current, count: 0)).to eq(:unavailable)
      expect(described_class.count).to eq(0)
    end

    # Transient and permanent failures are NOT the same, and treating them
    # alike is what erased time windows.
    #
    # This example previously asserted that accumulate never raises at all,
    # using StatementInvalid -- which is a RETRYABLE class. Swallowing it let
    # FlushStormCounts finalize its batch ledger with the bucket missing, so
    # the replay was suppressed as already-applied and those events vanished
    # from every window permanently while the lifetime count stayed correct.
    # Changed deliberately; see design.md F6.
    it "re-raises a transient failure so the caller can retry the batch" do
      allow(described_class).to receive(:where).and_raise(ActiveRecord::StatementInvalid, "gone")

      expect {
        described_class.accumulate(error_log_id: group.id, bucket_at: Time.current, count: 5)
      }.to raise_error(ActiveRecord::StatementInvalid)
    end

    # A permanent failure still degrades quietly: retrying cannot help, and
    # failing the flush would turn a lost time bucket into a lost COUNT.
    #
    # :unavailable rather than false, so the CALLER can tell this apart from a
    # transient failure. Collapsing both into false made FlushStormCounts abort
    # the transaction on a host that had simply never migrated the rollup
    # table, rolling back the authoritative lifetime count with it.
    it "returns :unavailable, without raising, on a permanent failure" do
      allow(described_class).to receive(:where).and_raise(ArgumentError, "malformed")

      expect {
        expect(described_class.accumulate(error_log_id: group.id, bucket_at: Time.current, count: 5))
          .to eq(:unavailable)
      }.not_to raise_error
    end

    # hardening-1-0-rc2/REQ-98. table_exists? goes to the database every
    # time, so a caller writing many buckets asks once and says so.
    describe "for a caller that has checked the table for its batch" do
      it "writes without asking the catalog again, where it asks once a write otherwise" do
        at = Time.utc(2026, 9, 19, 13, 0)

        asked = QueryGrowth.measure { described_class.accumulate(error_log_id: group.id, bucket_at: at, count: 2) }
        told = QueryGrowth.measure do
          expect(described_class.accumulate(error_log_id: group.id, bucket_at: at, count: 3, table_checked: true)).to eq(:written)
        end

        expect(asked.catalog_count).to eq(1)
        expect(told.catalog_count).to eq(0)
        expect(described_class.find_by(error_log_id: group.id).count).to eq(5)
      end

      it "still re-raises a transient failure and degrades on a permanent one" do
        allow(described_class).to receive(:where).and_raise(ActiveRecord::StatementInvalid, "gone")
        expect {
          described_class.accumulate(error_log_id: group.id, bucket_at: Time.current, count: 5, table_checked: true)
        }.to raise_error(ActiveRecord::StatementInvalid)

        allow(described_class).to receive(:where).and_raise(ArgumentError, "malformed")
        expect(described_class.accumulate(error_log_id: group.id, bucket_at: Time.current, count: 5, table_checked: true))
          .to eq(:unavailable)
      end

      it "still refuses a write with no group or no events" do
        expect(described_class.accumulate(error_log_id: nil, bucket_at: Time.current, count: 5, table_checked: true)).to eq(:unavailable)
        expect(described_class.accumulate(error_log_id: group.id, bucket_at: Time.current, count: 0, table_checked: true)).to eq(:unavailable)
      end
    end
  end

  # hardening-1-0-rc2/REQ-119. Many events, one statement.
  describe ".accumulate_all" do
    let(:other) { create(:error_log) }
    let(:edge) { Time.utc(2026, 9, 19, 13, 0) }

    def stored
      described_class.order(:error_log_id, :bucket_at).pluck(:error_log_id, :bucket_at, :count)
    end

    it "tallies events by group and bucket, and adds to the counts already stored, in one statement (hardening-1-0-rc2/REQ-119)" do
      described_class.accumulate(error_log_id: group.id, bucket_at: edge, count: 5)
      events = [ [ group.id, edge ], [ other.id, edge + 60 ], [ group.id, edge + 899 ], [ group.id, edge + 900 ] ]

      run = QueryGrowth.measure { expect(described_class.accumulate_all(events)).to eq(:written) }

      expect(run.count).to eq(1)
      expect(stored).to match_array([ [ group.id, edge, 7 ], [ group.id, edge + 900, 1 ], [ other.id, edge, 1 ] ])
    end

    it "adds again on every call (hardening-1-0-rc2/REQ-119)" do
      3.times { described_class.accumulate_all([ [ group.id, edge ], [ group.id, edge + 1 ] ]) }

      expect(stored).to eq([ [ group.id, edge, 6 ] ])
    end

    it "keeps the row's created_at and moves its updated_at (hardening-1-0-rc2/REQ-119)" do
      travel_to(edge) { described_class.accumulate_all([ [ group.id, edge ] ]) }
      travel_to(edge + 1.day) { described_class.accumulate_all([ [ group.id, edge ] ]) }

      expect(described_class.pluck(:created_at, :updated_at)).to eq([ [ edge, edge + 1.day ] ])
    end

    it "re-raises a transient failure and degrades on a permanent one, as accumulate does (hardening-1-0-rc2/REQ-119)" do
      allow(described_class).to receive(:write_rows).and_raise(ActiveRecord::Deadlocked, "gone")
      expect { described_class.accumulate_all([ [ group.id, edge ] ]) }.to raise_error(ActiveRecord::Deadlocked)

      allow(described_class).to receive(:write_rows).and_raise(ArgumentError, "malformed")
      expect(described_class.accumulate_all([ [ group.id, edge ] ])).to eq(:unavailable)
    end

    # The two forms MySQL-family servers get. MySQL 8.0.19 brought the row
    # alias that replaces VALUES(), which it deprecates; MariaDB has no alias.
    describe "on MySQL" do
      let!(:events) { [ [ group.id, edge ], [ group.id, edge + 1 ], [ other.id, edge ] ] }

      before do
        skip "MySQL and MariaDB only" unless described_class.connection.adapter_name.match?(/mysql|trilogy/i)
        described_class.accumulate(error_log_id: group.id, bucket_at: edge, count: 5)
      end

      def statement_for(events)
        run = QueryGrowth.measure { expect(described_class.accumulate_all(events)).to eq(:written) }
        expect(run.statements.size).to eq(1)
        run.statements.first
      end

      it "names the new row by an alias, never by VALUES(), from 8.0.19 on (hardening-1-0-rc2/REQ-119)" do
        connection = described_class.connection
        skip "needs MySQL 8.0.19 or later" if connection.mariadb? || connection.database_version < "8.0.19"

        expect(statement_for(events)).not_to include("VALUES(")
        expect(stored).to match_array([ [ group.id, edge, 7 ], [ other.id, edge, 1 ] ])
      end

      it "uses VALUES() where there is no row alias (hardening-1-0-rc2/REQ-119)" do
        allow(described_class.connection).to receive(:mariadb?).and_return(true)

        expect(statement_for(events)).to include("VALUES(`count`)")
        expect(stored).to match_array([ [ group.id, edge, 7 ], [ other.id, edge, 1 ] ])
      end
    end

    it "refuses events with no group, and an empty list (hardening-1-0-rc2/REQ-119)" do
      expect(described_class.accumulate_all([ [ group.id, edge ], [ nil, edge ] ])).to eq(:unavailable)
      expect(described_class.accumulate_all([])).to eq(:unavailable)
      expect(stored).to eq([])
    end
  end

  # hardening-1-0-rc2/REQ-98. Why the callers above check for themselves: this
  # answer is never taken from ActiveRecord's schema cache.
  describe ".table_exists?" do
    it "asks the database every time" do
      run = QueryGrowth.measure { 3.times { expect(described_class.table_exists?).to be(true) } }

      expect(run.catalog_count).to eq(3)
    end

    it "raises on a transient failure, so a caller retries instead of reading it as no table" do
      allow(described_class.connection).to receive(:table_exists?).and_raise(ActiveRecord::ConnectionNotEstablished, "gone")

      expect { described_class.table_exists? }.to raise_error(ActiveRecord::ConnectionNotEstablished)
    end

    it "answers false when the question fails for good" do
      allow(described_class.connection).to receive(:table_exists?).and_raise(ArgumentError, "malformed")

      expect(described_class.table_exists?).to be(false)
    end
  end

  describe "a storm flush" do
    def entry(count:, at:)
      {
        "error_class" => "StandardError",
        "message" => "shed boom",
        "first_app_frame" => "#{Rails.root}/app/models/widget.rb",
        "count" => count,
        "first_seen_at" => at.iso8601,
        "last_seen_at" => at.iso8601
      }
    end

    it "buckets the shed events it reconciles onto a new group" do
      at = Time.current.change(min: 5)

      flush.call(entries: [ entry(count: 7, at: at) ])

      row = logs.find_by(message: "shed boom")
      bucket = described_class.sole
      expect(bucket.error_log_id).to eq(row.id)
      expect(bucket.count).to eq(7)
      expect(bucket.bucket_at.utc).to eq(described_class.bucket_for(at))
    end

    it "buckets shed events added to an existing group" do
      at = Time.current.change(min: 5)
      flush.call(entries: [ entry(count: 7, at: at) ], batch_id: "b1")
      flush.call(entries: [ entry(count: 3, at: at) ], batch_id: "b2")

      expect(described_class.sum(:count)).to eq(10)
      expect(logs.find_by(message: "shed boom").occurrence_count).to eq(10)
    end
  end
end
