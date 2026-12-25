# frozen_string_literal: true

require "rails_helper"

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

  it "counts a catalog query the code under test runs, every time it runs it" do
    run = described_class.measure { 3.times { model.table_exists? } }

    expect(run.catalog_count).to eq(3)
    expect(run.count).to eq(3)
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
