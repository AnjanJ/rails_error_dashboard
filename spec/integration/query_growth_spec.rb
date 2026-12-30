# frozen_string_literal: true

require "rails_helper"
# Loaded on first use by the helper; one example here names it before that.
require "prosopite"

# The helper the query-growth specs measure with (hardening-1-0-rc2/REQ-95,
# REQ-96). Its own examples, because a measurement that depends on what ran
# before it makes every spec built on it pass in the suite and fail alone.
RSpec.describe QueryGrowth do
  let(:model) { RailsErrorDashboard::EventCount }

  # ActiveRecord has not looked at the table yet, as at the start of a process.
  def forget_the_table
    model.connection.schema_cache.clear_data_source_cache!(model.table_name)
    model.reset_column_information
  end

  it "measures the same statements whether or not ActiveRecord has seen the table before" do
    forget_the_table
    cold = described_class.measure { model.where(count: 1).to_a }
    warm = described_class.measure { model.where(count: 1).to_a }

    expect(described_class.difference(cold, warm)).to eq([])
    expect(cold.count).to eq(1)
  end

  it "measures the same statements whether or not the process has built a record of the model before" do
    group = create(:error_log)
    build = lambda do |minute|
      described_class.measure { model.create!(error_log_id: group.id, bucket_at: Time.utc(2026, 1, 1, 0, minute), count: 1) }
    end
    forget_the_table
    model.undefine_attribute_methods

    first = build.call(0)
    second = build.call(15)

    expect(described_class.difference(first, second)).to eq([])
    expect(first.count).to eq(1)
  end

  # What Rails keeps on the connection rather than in the schema cache. A pool
  # can hand an example a connection that no example has grouped on yet, with
  # every table already looked at.
  it "measures the same statements whether or not the connection has named a column alias before (hardening-1-0-rc2/REQ-106)" do
    grouped = -> { described_class.measure { model.group(:error_log_id).count } }
    grouped.call
    model.connection.instance_variable_set(:@max_identifier_length, nil)

    fresh = grouped.call
    used = grouped.call

    expect(described_class.difference(fresh, used)).to eq([])
    expect(fresh.count).to eq(1)
  end

  it "counts a catalog query the code under test runs, every time it runs it" do
    run = described_class.measure { 3.times { model.table_exists? } }

    expect(run.catalog_count).to eq(3)
    expect(run.count).to eq(3)
  end

  it "tells what a block asks from what it writes, and counts a lookup every time it runs" do
    group = create(:error_log)

    run = described_class.measure do
      2.times { model.table_exists? }
      3.times { |index| model.where(count: index).to_a }
      model.create!(error_log_id: group.id, bucket_at: model.bucket_for(Time.current), count: 1)
      model.where(error_log_id: group.id).update_all(count: 2)
    end

    expect(run.count).to eq(7), run.statements.map { |sql| sql.truncate(140) }.join("\n")
    expect(run.lookups.size).to eq(5)
    expect(run.catalog_count).to eq(2)
    expect(run.lookups_by_shape.values.sort).to eq([ 2, 3 ])
  end

  it "compares the lookups of two measurements and leaves their writes out" do
    group = create(:error_log)
    work = lambda do |rows, day|
      described_class.measure do
        model.where(error_log_id: group.id).to_a
        rows.times { |index| model.create!(error_log_id: group.id, bucket_at: Time.utc(2026, 1, day) + (index * 900), count: 1) }
      end
    end
    probing = ->(rows) { described_class.measure { rows.times { model.table_exists? } } }

    expect(described_class.lookup_difference(work.call(1, 1), work.call(4, 2))).to eq([])
    expect(described_class.lookup_difference(probing.call(1), probing.call(4)).size).to eq(1)
  end

  # Prosopite inspects the models the first time in a process it has an N+1 to
  # describe, which asks the catalog. Simulated here by a query of our own at
  # the point where it builds each report.
  it "records the block's statements, not what Prosopite asks while it builds its report" do
    allow(Prosopite).to receive(:fixes).and_wrap_original do |original, *arguments|
      model.table_exists?
      original.call(*arguments)
    end

    run = described_class.measure { [ 1, 2, 3 ].each { |count| model.where(count: count).to_a } }

    expect(described_class.n_plus_one_report(run).size).to eq(1)
    expect(Prosopite).to have_received(:fixes).at_least(:once)
    expect(run.count).to eq(3)
    expect(run.catalog_count).to eq(0)
  end

  it "leaves query-cache hits and transaction control out" do
    run = described_class.measure do
      model.transaction(requires_new: true) do
        model.cache { 2.times { model.where(count: 1).to_a } }
      end
    end

    expect(run.count).to eq(1)
  end

  it "reports a statement repeated from one call site with only its value changed, and nothing for one statement" do
    repeated = described_class.measure { [ 1, 2, 3 ].each { |count| model.where(count: count).to_a } }
    once = described_class.measure { model.where(count: [ 1, 2, 3 ]).to_a }

    expect(described_class.n_plus_one_report(repeated).size).to eq(1)
    expect(described_class.n_plus_one_report(repeated).first).to start_with("3x SELECT")
    expect(described_class.n_plus_one_report(once)).to eq([])
  end

  it "gives one shape to a statement whatever its values and however long its list" do
    short = described_class.shape(%(SELECT "t".* FROM "t" WHERE "t"."id" IN (1, 2) AND "t"."name" = 'a' LIMIT 5))
    long = described_class.shape(%(SELECT "t".* FROM "t" WHERE "t"."id" IN (7, 8, 9, 10) AND "t"."name" = 'it''s' LIMIT 25))

    expect(short).to eq(long)
    # ActiveRecord writes a list of one value as an equality.
    expect(described_class.shape(%(SELECT "t".* FROM "t" WHERE "t"."id" = 1 AND "t"."name" = 'a' LIMIT 5))).to eq(short)
    expect(described_class.shape(%(SELECT 1 FROM "t" WHERE "t"."id" NOT IN (1, 2))))
      .to eq(described_class.shape(%(SELECT 1 FROM "t" WHERE "t"."id" != 1)))
    expect(described_class.shape(%(SELECT 1 FROM "t" WHERE "t"."id" NOT IN (1, 2))))
      .not_to eq(described_class.shape(%(SELECT 1 FROM "t" WHERE "t"."id" IN (1, 2))))
    expect(described_class.shape("SELECT x FROM t WHERE id = $1")).to eq(described_class.shape("SELECT x FROM t WHERE id = 42"))
  end
end
